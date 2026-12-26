defmodule Mutare.Ecto.SemanticHarness do
  @moduledoc false
  # The semantic-layer test harness — *does the mutant run?* Where the unit tests assert *what*
  # the transform records (Sites, rendered scaffolding),
  # this proves the recorded mutant is **live**: it takes a real metamutant, compiles it, flips the
  # `:persistent_term` active-id switch the metamutant reads, and runs the resulting query against
  # a real Repo — confirming the injected `^`/`dynamic` fragment actually changed the SQL the engine
  # ran, not just the source on disk.
  #
  # Every DB-touching helper takes the **Repo module** as its first argument, because the semantic
  # suite runs the same fixtures against one or two engines: always `MyApp.Repo` (SQLite), and —
  # when `postgres_enabled?/0` — also `MyApp.PgRepo` (Postgres), as a second generated test module.
  # The engine follows the repo (`repo.__adapter__()`); nothing here reads a global "which DB" flag
  # beyond `postgres_enabled?/0`, which only gates *whether* the Postgres module is defined.
  #
  # Core's test helpers compile the metamutant and select on a key private to the test module:
  #
  #   1. `compile/2` transforms and compiles the source, returning the fixture module and Sites.
  #   2. `under/3` selects a mutant on that same key, then builds and runs the query.
  #
  # Baseline is id `0` (the selector's default), so `under(repo, 0, …)` runs the *original* query and
  # `under(repo, id, …)` the mutant; a semantic test asserts the two result sets differ in the
  # SQL-meaningful way the mutation predicts.

  require Ecto.Query

  alias Mutare.Ecto.TestSupport
  alias Mutare.{Site, Test}

  @doc """
  Compare baseline and selected delivery with independently compiled native sources.

  The mutant is the Site whose codes contain `before` and `after_code`, unless `site` names it
  as a `Mutare.Test.site_id/2` pair — needed where the recorded codes are not the rewrite's (a
  deletion records the dropped value and an empty replacement).
  """
  def assert_delivery(repo, source, {before, after_code}, families, site \\ nil) do
    import ExUnit.Assertions
    native = TestSupport.compile_native(source)
    expected = TestSupport.compile_native(String.replace(source, before, after_code))

    {instrumented, sites} =
      compile(source,
        mutators: [{Mutare.Ecto, repo: repo, families: families}]
      )

    id =
      Test.site_id(
        sites,
        site ||
          {Regex.compile!(Regex.escape(before)), Regex.compile!(Regex.escape(after_code))}
      )

    assert {:runs, _, _} = native_outcome = outcome(repo, 0, &native.q/0)
    assert outcome(repo, 0, &instrumented.q/0) == native_outcome
    assert {:runs, _, _} = expected_outcome = outcome(repo, 0, &expected.q/0)
    assert outcome(repo, id, &instrumented.q/0) == expected_outcome

    baseline = repo.all(native.q())
    mutated = repo.all(expected.q())
    assert activate(0, fn -> repo.all(instrumented.q()) end) == baseline
    assert activate(id, fn -> repo.all(instrumented.q()) end) == mutated
    {baseline, mutated}
  end

  @doc """
  Whether the Postgres engine is enabled for this run (`MUTARE_TEST_POSTGRES` truthy).

  Read at the semantic test's compile time to decide whether to generate the second (Postgres) test
  module. Test `.exs` files recompile on every `mix test`, so flipping the var takes effect
  immediately — no forced rebuild. Off by default: the suite runs SQLite-only unless asked.
  """
  @spec postgres_enabled?() :: boolean()
  def postgres_enabled?, do: flag?("MUTARE_TEST_POSTGRES")

  @doc """
  Whether the environment switch `name` is on: set to `1`, `true`, `yes` or `on`, in any case.

  Every opt-in switch of the suite and the probe reads through here, so `PROBE_PG=0` is off as
  `MUTARE_TEST_POSTGRES=0` is.
  """
  @spec flag?(String.t()) :: boolean()
  def flag?(name), do: String.downcase(System.get_env(name, "")) in ["1", "true", "yes", "on"]

  @doc """
  Bring up `repo` for the semantic suite and seed the read-only fixtures.

  Call once from a semantic test module's `setup_all` (not `test_helper.exs`): the DB is only needed
  by the semantic modules, so booting it here keeps every other test run — and the driver NIF's
  runtime cost — out of it. `start_supervised!/1` ties the Repo to ExUnit's supervisor, so it lives
  exactly as long as the module's tests and stops cleanly afterward; `on_exit/1` then restores the
  `Application` env this set (and, on SQLite, removes the temp files), leaving no VM state behind.
  `under/3` runs every activation through `Mutare.Test.with_active_mutant/2`, which restores the
  prior active id in an `after` block.

  The **engine follows `repo.__adapter__()`**: a SQLite repo stands up a fresh temp file, a Postgres
  repo connects to a running server. Either way seeding is `MyApp.Seed.populate!/1`, which reads the
  same adapter to emit portable DDL.
  """
  @spec start_repo!(module()) :: :ok
  def start_repo!(repo) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres -> start_postgres!(repo)
      _sqlite -> start_sqlite!(repo)
    end
  end

  # SQLite: a fresh temp file *carrying the OS pid*, so two concurrent `mix test` runs on one host
  # get independent files instead of clobbering a shared one (`pool_size: 1` + `async: false` means a
  # single connection owns the seeded rows within a run). Stale files from a crashed prior run with
  # the same pid are removed on the way in and on the way out.
  @spec start_sqlite!(module()) :: :ok
  defp start_sqlite!(repo) do
    db_path = Path.join(System.tmp_dir!(), "mutare_ecto_semantic_#{System.pid()}.db")
    db_files = [db_path, db_path <> "-wal", db_path <> "-shm"]
    Enum.each(db_files, &File.rm/1)

    boot!(
      repo,
      [
        database: db_path,
        pool_size: 1,
        journal_mode: :wal,
        log: false,
        stacktrace: true
      ],
      fn _repo -> :ok end,
      fn -> Enum.each(db_files, &File.rm/1) end
    )
  end

  # Postgres: connect to a running server, configured from the standard `PG*` env vars (with local
  # defaults). Unlike SQLite there is no per-run file to isolate; the seeded rows are committed and
  # visible to every connection, so the pool size is a robustness knob, not a correctness one. Under
  # a full `mix test` the semantic module boots *while* dozens of CPU-heavy async tests run, and a
  # single Postgres connection's TCP+auth handshake can lose the scheduler long enough to blow the
  # default checkout timeout (SQLite has no handshake, so it never hits this). A small pool plus
  # generous queue/checkout timeouts absorb that startup contention. `storage_up/1` is best-effort so
  # a locally-missing database is created on the fly, while in CI the service has already provisioned
  # it (an `:already_up` is expected and ignored). Table (re)creation is `MyApp.Seed.populate!/1`'s job.
  #
  # `PGDATABASE` is a variable a developer may have exported for other work, and the seed drops
  # and recreates tables named `users` and `posts`. So the fixtures live in a schema of the
  # harness's own: every connection's `search_path` is that schema alone, which is where an
  # unqualified `DROP TABLE` or `CREATE TABLE` then resolves, and `claim_schema!/1` checks that
  # before the seed runs. The seed can replace only what an earlier run of this harness left there.
  @postgres_schema "mutare_ecto_fixtures"

  @spec start_postgres!(module()) :: :ok
  defp start_postgres!(repo) do
    config = [
      username: System.get_env("PGUSER", "postgres"),
      password: System.get_env("PGPASSWORD", "postgres"),
      hostname: System.get_env("PGHOST", "localhost"),
      port: String.to_integer(System.get_env("PGPORT", "5432")),
      database: System.get_env("PGDATABASE", "mutare_ecto_test"),
      parameters: [search_path: @postgres_schema],
      pool_size: 2,
      queue_target: 1_000,
      queue_interval: 5_000,
      timeout: 15_000,
      log: false,
      stacktrace: true
    ]

    _ = repo.__adapter__().storage_up(config)
    boot!(repo, config, &claim_schema!/1, fn -> :ok end)
  end

  # Creates the fixture schema and crashes unless it is the one unqualified names resolve in
  # (`current_schema()` is the first schema of the search path that exists).
  defp claim_schema!(repo) do
    Ecto.Adapters.SQL.query!(repo, "CREATE SCHEMA IF NOT EXISTS #{@postgres_schema}", [])

    %{rows: [[@postgres_schema]]} =
      Ecto.Adapters.SQL.query!(repo, "SELECT current_schema()::text", [])

    :ok
  end

  # Shared boot: install `config`, start `repo`, run `prepare` on it (what the engine needs before
  # any fixture DDL), seed it, and register teardown that restores the prior `Application` env
  # exactly (capturing it *before* the `put_env` mutates process-global state) and runs `cleanup`
  # (engine-specific file removal, or a no-op).
  @spec boot!(module(), keyword(), (module() -> any()), (-> any())) :: :ok
  defp boot!(repo, config, prepare, cleanup) do
    prior_env = Application.fetch_env(:mutare_ecto, repo)
    Application.put_env(:mutare_ecto, repo, config)

    ExUnit.Callbacks.start_supervised!(repo)
    prepare.(repo)
    MyApp.Seed.populate!(repo)

    ExUnit.Callbacks.on_exit(fn ->
      case prior_env do
        {:ok, value} -> Application.put_env(:mutare_ecto, repo, value)
        :error -> Application.delete_env(:mutare_ecto, repo)
      end

      cleanup.()
    end)

    :ok
  end

  @doc """
  Whether `repo`'s engine is Postgres — for gating the dialect-only liveness fixtures.

  The `like`↔`ilike`, RIGHT-join, and `intersect_all`↔`except_all` arms are non-portable (Postgres
  runs all three; SQLite runs none), so their liveness fixtures compile a `dialects: [:postgres]`
  mutator and only build/run under this guard. Runtime-guarded (not tag-skipped) because the engine
  is a property of the running module's `@repo`, not of the mutation being delivered.
  """
  @spec postgres?(module()) :: boolean()
  def postgres?(repo), do: repo.__adapter__() == Ecto.Adapters.Postgres

  @doc """
  The engine's default NULL placement for each bare `order_by` direction, as
  `{bare, equivalent, distinct}` triples — the per-engine fact behind `Mutare.Ecto.Ordering`'s
  rule that a bare direction is never nulls-qualified.

  Postgres sorts NULL as if *larger* than any non-null value (its `ORDER BY` docs: NULLS FIRST is
  the default for DESC, NULLS LAST otherwise); SQLite as *smaller* — the mirror image. Runtime-
  dispatched on `repo.__adapter__()` (a per-engine `case` inside the `use`d template would leave
  the other engine's clause provably unreachable in each instantiation), with no fallback arm: a
  new engine must declare its defaults here deliberately.
  """
  @spec default_null_placements(module()) :: [{atom(), atom(), atom()}]
  def default_null_placements(repo) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres ->
        [
          {:asc, :asc_nulls_last, :asc_nulls_first},
          {:desc, :desc_nulls_first, :desc_nulls_last}
        ]

      Ecto.Adapters.SQLite3 ->
        [
          {:asc, :asc_nulls_first, :asc_nulls_last},
          {:desc, :desc_nulls_last, :desc_nulls_first}
        ]
    end
  end

  @doc """
  Whether `EXISTS` counts the rows a `DISTINCT` subquery leaves before its `OFFSET`. Postgres
  does; SQLite (checked on 3.51 and 3.53) drops the `DISTINCT` inside `EXISTS`, so there
  `EXISTS (SELECT DISTINCT 0 FROM posts OFFSET 1)` is true over three posts.
  """
  def exists_counts_distinct_rows?(repo), do: repo.__adapter__() == Ecto.Adapters.Postgres

  @doc """
  Whether `repo`'s engine can execute a `FULL JOIN` — for gating the full-join liveness fixture.

  Postgres always can; SQLite only at 3.39+. Runtime-guarded (not tag-skipped) because the engine
  version is a property of the running matrix entry, not of the mutation being delivered.
  """
  @spec full_join_supported?(module()) :: boolean()
  def full_join_supported?(repo) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres -> true
      _sqlite -> sqlite_version(repo) >= {3, 39}
    end
  end

  # The running SQLite's `{major, minor}` version tuple.
  @spec sqlite_version(module()) :: {integer(), integer()}
  defp sqlite_version(repo) do
    %{rows: [[version]]} = Ecto.Adapters.SQL.query!(repo, "select sqlite_version()", [])

    version
    |> String.split(".")
    |> Enum.take(2)
    |> Enum.map(&String.to_integer/1)
    |> List.to_tuple()
  end

  @doc """
  Render `source` to its metamutant, compile it, and return `{module, sites}`.

  A thin wrapper over `Mutare.Test.compile_metamutant/3`: it threads the plugin's mutators
  (`TestSupport.mutators/1`, defaulting the plugin's `repo:` to `opts[:repo]`) and unwraps the single
  fixture module. Core compiles the rendered metamutant — selector `case`s, woven `dynamic`s,
  coverage catch-all and all — inside a uniquely-named wrapper module (so two fixtures named
  `defmodule Q` never clash through the global `Code.compile_string`), and purges every compiled
  module on test exit. `sites` are the `Mutare.Site`s, used to look up a mutant's id by its logical
  diff (`site_id/2`). Pass `repo:` (and any `mutators:`) through `opts`.
  """
  @spec compile(String.t(), keyword()) :: {module(), [Site.t()]}
  def compile(source, opts \\ []) do
    {[module], sites} = Test.compile_metamutant(source, TestSupport.mutators(opts))
    {module, sites}
  end

  @doc """
  Run `fun` under active mutant `id` and return its result verbatim.

  Sets the selection switch via `Mutare.Test.with_active_mutant/2` — which routes through
  `Mutare.Selector` (so it never hardcodes the key) and restores the prior active id afterwards, so
  one test can't leak an active id into the next — for the duration of `fun`. This is the
  write-path runner: an `:on_conflict` mutant changes what `Repo.insert/2` *does* (overwrite vs skip
  vs raise) rather than which rows a query returns, so the fixture performs the effect (calling its
  own baked-in repo) and the test observes the table directly. `under/3` builds the query-path
  observation on top of it — hence this one takes no repo.
  """
  @spec activate(non_neg_integer(), (-> result)) :: result when result: term()
  def activate(id, fun) when is_integer(id) and id >= 0 do
    Test.with_active_mutant(id, fun)
  end

  @doc """
  Run `fun` under active mutant `id` and return `repo.all/1` of the query it builds.

  The query-path observation: `fun` builds and returns an `Ecto.Queryable` (typically
  `fn -> module.some_query() end`), which is run against the seeded `repo` under the chosen mutant
  id. Prefer `observe/4` when the test is the standard flip-and-compare pair; `under/3` remains for a
  mutant located by an ad-hoc `site_by/3` predicate (the drops) or observed more than once.
  """
  @spec under(module(), non_neg_integer(), (-> Ecto.Queryable.t())) :: [term()]
  def under(repo, id, fun) when is_integer(id) and id >= 0 do
    activate(id, fn -> repo.all(fun.()) end)
  end

  @typedoc """
  What a built query amounts to at the engine: the statement it runs as, or the stage at which it
  stops being a query — `:build` (constructing it raises: `with_ties` over a query with no
  `limit`), `:plan` (Ecto's planner rejects it: a binding, window or `select` it needs is gone),
  or `:run` (the engine rejects the planned statement: a table no CTE defines any more).
  """
  @type outcome ::
          {:runs, sql :: String.t(), params :: [term()]} | {:breaks, :build | :plan | :run}

  @doc """
  The `t:outcome/0` of the query `fun` builds under active mutant `id` (`0` for the baseline).

  The **statement** is the normal form the spelling suite compares by: it is what the engine is
  asked, so two mutants that reach the same statement are one logical mutation however each was
  written or delivered (a `from` keyword rewrite, a dropped pipe stage, a woven `dynamic`), and
  a fixture's two spellings are one query exactly when their baselines agree. A delivery that
  pins a value shows in the params, so an expected query restates the pin (`limit: ^3`).

  The **stage** tells a stage-drop mutant that weakens the query from one that breaks a
  dependency: the first still runs, as a different statement; the second raises wherever Ecto
  or the engine first notices what is missing. Only the stage is reported — the exception type
  for an engine-side failure is adapter detail.
  """
  @spec outcome(module(), non_neg_integer(), (-> Ecto.Queryable.t())) :: outcome()
  def outcome(repo, id, fun) when is_integer(id) and id >= 0 do
    case observation(repo, id, fun) do
      {:runs, sql, params, _result} -> {:runs, sql, params}
      {:breaks, stage, _message} -> {:breaks, stage}
    end
  end

  @typedoc """
  A `t:outcome/0` with what it leaves out: the result the statement returned, or the message of
  the exception that stopped the query.
  """
  @type observation ::
          {:runs, sql :: String.t(), params :: [term()], result :: term()}
          | {:breaks, :build | :plan | :run, message :: String.t()}

  @doc """
  The `t:observation/0` of the query `fun` builds under active mutant `id` (`0` for the
  baseline) — `outcome/3` before it is reduced to a normal form.

  The result is what tells two mutants apart where the statement cannot: a mutant of a preload
  changes a *second* query, and one of a pinned `select` map changes the shape the rows are
  returned in. The message is for a report to print, never to compare by (it is adapter detail).

  A query with an `update` is run by `update_all`, and observed as the count and returned rows
  together with the updated schema's table as the update left it, inside a transaction that is
  then rolled back — so one mutant's write is seen and never reaches the next observation.
  """
  @spec observation(module(), non_neg_integer(), (-> Ecto.Queryable.t())) :: observation()
  def observation(repo, id, fun) when is_integer(id) and id >= 0 do
    activate(id, fn ->
      with {:ok, query} <- attempt(:build, fun),
           {:ok, {sql, params}} <-
             attempt(:plan, fn -> Ecto.Adapters.SQL.to_sql(operation(query), repo, query) end),
           {:ok, result} <- attempt(:run, fn -> run(repo, operation(query), query) end) do
        {:runs, sql, params, result}
      end
    end)
  end

  defp operation(%Ecto.Query{updates: [_ | _]}), do: :update_all
  defp operation(_queryable), do: :all

  defp run(repo, :all, query), do: repo.all(query)

  defp run(repo, :update_all, query) do
    {:error, observed} =
      repo.transaction(fn ->
        {count, returned} = repo.update_all(query, [])
        repo.rollback({count, returned, table_after(repo, query)})
      end)

    observed
  end

  # A schemaless update names no fields to read its table back by, so only its count and
  # returned rows are observed.
  defp table_after(repo, %Ecto.Query{from: %{source: {_table, schema}}}) when not is_nil(schema),
    do: repo.all(Ecto.Query.order_by(schema, ^schema.__schema__(:primary_key)))

  defp table_after(_repo, _schemaless), do: :unread

  defp attempt(stage, fun) do
    {:ok, fun.()}
  rescue
    error -> {:breaks, stage, Exception.message(error)}
  end

  @doc """
  The family a Site belongs to, as the string its variant carries: the plugin's SQL family for an
  `:ecto` site (`Mutare.Ecto.Tag.to_mutations/2` leads the variant with it), core's mutator name
  for every other — a relayed island mutant included, which core records under the family that
  produced it.
  """
  @spec family(Mutare.MutationSite.t()) :: String.t()
  def family(%Mutare.MutationSite{mutator: :ecto, variant: [family | _labels]}), do: family
  def family(%Mutare.MutationSite{mutator: mutator}), do: Atom.to_string(mutator)

  @doc """
  The flip-and-compare pair for the query path: run `fun`'s query at baseline and under the one
  site matching `pattern`, returning `{baseline_rows, mutant_rows}`.

  Composes core's `Mutare.Test.observe_mutant/3` — which resolves the mutant id (`site_id/2`) and
  runs the baseline **first, pinned to core's baseline selection** (not the current one), so a
  leaked active id can't masquerade as baseline and a wrong first element indicts the fixture,
  not the mutant — with the harness's Repo observation (`repo.all/1` of the queryable `fun`
  builds). `sites` and `pattern` are as in `Mutare.Test.site_id/2`.
  """
  @spec observe(module(), [Site.t()], {pattern, pattern}, (-> Ecto.Queryable.t())) ::
          {[term()], [term()]}
        when pattern: String.t() | Regex.t()
  def observe(repo, sites, pattern, fun) do
    Test.observe_mutant(sites, pattern, fn -> repo.all(fun.()) end)
  end

  @doc """
  The `{original, mutated}` pattern pair (as `Mutare.Test.site_id/2` takes) of the drop of the
  pipe stage matching `stage`. A stage drop is diffed over the pipe up to the stage and
  collapses to the pipe upstream of it, so the stage's text is in the original and gone from
  the replacement.
  """
  @spec stage_drop(Regex.t()) :: {Regex.t(), Regex.t()}
  def stage_drop(%Regex{source: source} = stage), do: {stage, ~r/\A(?:(?!#{source}).)*\z/s}
end
