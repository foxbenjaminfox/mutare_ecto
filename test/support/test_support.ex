defmodule Mutare.Ecto.TestSupport do
  @moduledoc false
  # Shared helpers layered on `Mutare.Test` — core's public test surface for custom-mutator
  # projects. Each is a thin thread of the plugin's default configuration (the
  # `{Mutare.Ecto, repo: …}` mutator and the `:all` shorthand) into the core helper of the same
  # shape (`diffs`/`diffs_for`/`assert_metamutant_compiles`/`metamutant_source`) — except `sites`,
  # which has no core counterpart (the `diffs` projections drop the Site) and reads
  # `Mutare.transform_string/2`'s result directly. Every remaining option (`:extensions`,
  # `:call_routes`, `:file`, `expand_uses: false`, …) is forwarded to `Mutare.transform_string/2`
  # through the trailing `opts`.
  #
  # `expand_uses: true` is the transform default the source helpers inherit — the
  # `use Ecto.Schema` / `use MyAppWeb` expansion the schema/query routing needs.

  @repo MyApp.Repo

  @doc "Every recorded `{mutator, original_code, mutated_code}` for `source` (all families)."
  def diffs(source, opts \\ []),
    do: Mutare.Test.diffs(source, mutators(opts), transform_opts(opts))

  @doc "The `{original_code, mutated_code}` pairs the `:ecto` family records for `source`."
  def ecto_diffs(source, opts \\ []),
    do: Mutare.Test.diffs_for(source, mutators(opts), :ecto, transform_opts(opts))

  @doc """
  Every `Mutare.Site` recorded for `source` — the transform result itself.

  For assertions on a Site's own fields (`variant`, `note`, `line`, `mutator`, `ignored`, …) that
  the `diffs` projections drop; `# mutare:ignore` directives are resolved, as in a real run. `opts`
  are threaded as in `diffs/2`.
  """
  def sites(source, opts \\ []) do
    Mutare.Test.isolate_selector()

    %Mutare.Transform.Result{mutants: sites} =
      Mutare.transform_string(
        source,
        Keyword.put(transform_opts(opts), :mutators, mutators(opts))
      )

    sites
  end

  @doc "The original source with each replacement applied at its report range."
  def patched_sources(source, opts \\ []) do
    for site <- sites(source, opts), site.operation == :replace do
      {site, patched_source(source, site)}
    end
  end

  @doc "The original source with the replacement `site` records applied at its report range."
  def patched_source(source, %{operation: :replace} = site),
    do: Sourceror.patch_string(source, [%{range: site.range, change: site.mutated_code}])

  @doc """
  Assert the metamutant embedding every mutant of `source` compiles (the single-build net).

  Delegates straight to `Mutare.Test.assert_metamutant_compiles/3`, which compiles the metamutant
  inside a uniquely-named wrapper module — so two `async: true` tests that both define, say,
  `defmodule Posts` can't race the global compiler ("cannot compile module Posts"), with no source
  rewriting on our side.
  """
  def assert_compiles(source, opts \\ []),
    do: Mutare.Test.assert_metamutant_compiles(source, mutators(opts), transform_opts(opts))

  @doc """
  Assert the query `build` constructs **builds** — at baseline and under every mutant of
  `source` — and return the recorded Sites.

  A stronger net than `assert_compiles/2`, needed wherever a mutant is delivered through a
  `dynamic`: Ecto validates a dynamic when the query is built, not when the module compiles, so
  a weave Ecto rejects compiles cleanly and raises only once the function runs — at baseline
  too, since the original branch is woven like any mutant. `build` receives the compiled fixture
  module — the last one `source` defines, so a helper module (an author macro) may precede it —
  and returns the queryable (`& &1.q()` — a stage-drop mutant may hand back the bare source, so
  any `Ecto.Queryable` passes); no Repo is involved, so this stays DB-free.

  Uses core's test-module selector isolation; DB-free callers may run asynchronously.
  """
  def assert_builds(source, build, opts \\ []) when is_function(build, 1) do
    {modules, sites} =
      Mutare.Test.compile_metamutant(source, mutators(opts), transform_opts(opts))

    module = List.last(modules)

    for {id, label} <- [{0, "baseline"} | Enum.map(sites, &{&1.id, mutant_label(&1)})] do
      try do
        Mutare.Test.with_active_mutant(id, fn -> Ecto.Queryable.to_query(build.(module)) end)
      rescue
        error ->
          ExUnit.Assertions.flunk(
            "the query failed to build under #{label}: #{Exception.message(error)}"
          )
      end
    end

    sites
  end

  @doc "Compile an independent, uninstrumented fixture inside a unique namespace."
  def compile_native(source) do
    wrapper = Module.concat(__MODULE__, "Native#{System.unique_integer([:positive])}")

    {compiled, _warnings} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Code.compile_string("defmodule #{inspect(wrapper)} do\n#{source}\nend")
      end)

    ExUnit.Callbacks.on_exit(fn ->
      for {module, _binary} <- compiled do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    compiled |> Enum.reject(fn {module, _} -> module == wrapper end) |> List.last() |> elem(0)
  end

  defp mutant_label(site),
    do: "mutant #{site.id} (#{site.original_code} → #{site.mutated_code})"

  @doc "The rendered metamutant source for `source` — for `=~` checks on the woven scaffolding."
  def metamutant(source, opts \\ []),
    do: Mutare.Test.metamutant_source(source, mutators(opts), transform_opts(opts))

  @doc """
  The plugin's `%Mutare.Ecto.Context{}` for driving a sub-mutator's `mutations/2` (or the host
  catalog) directly — built through `Mutare.Ecto.Context.new/1` from the shape core's callback
  context takes, so a direct test exercises the same unpack the Dispatcher does. `opts`:
  `:mutators` (the run's specs, default `[]`), and any `Mutare.Ecto.Config` option (`:repo`
  defaults to `MyApp.Repo`, as `mutators/1` does).
  """
  def context(opts \\ []) do
    {specs, config_opts} = Keyword.pop(opts, :mutators, [])
    config = Mutare.Ecto.Config.parse!(Keyword.put_new(config_opts, :repo, @repo))
    Mutare.Ecto.Context.new(%{config: config, mutators: specs})
  end

  @doc """
  The `:mutators` list, expanding the `:all` shorthand and defaulting to the Ecto plugin alone.

  Defaulting to `[{Mutare.Ecto, repo: repo}]` — where `repo` is `opts[:repo]` or `MyApp.Repo` —
  keeps recorded mutations exactly the plugin's, with nothing from core's built-ins. The semantic
  suite passes `repo:` so a Postgres run points the plugin at `MyApp.PgRepo`; unit tests omit it and
  get the default.
  """
  def mutators(opts) do
    repo = Keyword.get(opts, :repo, @repo)

    opts
    |> Keyword.get(:mutators, [{Mutare.Ecto, repo: repo}])
    |> Enum.flat_map(fn
      :all -> Mutare.Mutators.all()
      other -> [other]
    end)
  end

  # Everything except `:mutators`/`:repo` (consumed by `mutators/1` above) rides through to
  # `Mutare.transform_string/2` via the core helpers' trailing `opts`.
  defp transform_opts(opts), do: Keyword.drop(opts, [:mutators, :repo])
end
