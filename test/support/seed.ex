defmodule MyApp.Seed do
  @moduledoc false
  # Creates the fixture tables and seeds the read-only dataset the semantic tests query. Called once
  # from `Mutare.Ecto.SemanticHarness.start_repo!/1` (the semantic suite's `setup_all`) after the Repo
  # starts. The rows are hand-picked so that *every* SQL
  # mutant family the catalog emits flips at least one row relative to the baseline — that boundary
  # is what lets a semantic test prove the injected `dynamic` actually ran:
  #
  #   * Comparison `>`↔`>=`           — ages 18 sit *on* the `> 18` boundary (kept by `>=`, dropped by `>`).
  #   * FragmentLiteral `18`→`19`/`17` — age 19 distinguishes `> 19`; age 17 distinguishes `> 17`.
  #   * Comparison `==`↔`!=` (role)    — admins vs the rest.
  #   * NullPredicate is_nil(score)    — Bob/Dave have NULL score; others don't.
  #   * Connective and↔or              — `active and age > 18` vs `or` admit different rows.
  #   * Membership in↔not in (role)    — role ∈ {admin, mod} vs its complement.
  #   * Arithmetic +↔- / *↔/ (age, score) — Alice's score (100) lifts `age + score` over 100 where
  #                                      the difference falls short; `age * 2 > 40` keeps Bob/Eve
  #                                      where the (integer-)division mutant keeps nobody.
  #   * Coalesce drop (score)          — Bob/Dave's NULL scores take the default the drop removes.
  #   * Coalesce drop under is_nil     — `is_nil(coalesce(score, rating))`: Dave has neither, Bob a
  #     (score, rating)                  NULL score but a rating — the row the drop admits.
  #   * FloatLiteral (rating)          — `rating > 2.5`→`> 3.5` drops Bob (3.0), the boundary row;
  #                                      a float column, since Ecto rejects a float literal on the
  #                                      integer `score`/`age` columns.
  #   * AtomLiteral (status)           — `status == :active`→`== :mutare` (the sentinel): an
  #                                      `Ecto.Enum` column, the one place a bare atom literal is
  #                                      valid Ecto. `:mutare` is not a member, so the mutant raises
  #                                      (proven live via the raise, as the atom can't flip a row set).
  #                                      Active: Alice, Bob, Eve, Frank.
  #   * Temporal ago↔from_now (joined_at) — Frank joined *now* (between the two instants); everyone
  #                                      else ten days back (outside the window either way). Seeded
  #                                      at runtime in `populate!/1`, since the helpers are
  #                                      now-anchored.
  #   * Ordering asc↔desc (age)        — youngest vs oldest sorts to the top.
  #   * Bound limit/offset             — a `limit: 2` window shifts when dropped/bumped.
  #   * JoinType inner↔left            — post P3's `user_id` matches no user (orphan).
  #   * Aggregate sum↔avg (age)        — the two reduce the same column to different numbers (in a
  #                                      `select`, and grouped by `role` in a `having: _ > 25`, where
  #                                      sum keeps admin+user but avg keeps only admin).
  #   * binding_reorder                — a posts self-join on `views` is asymmetric under the swap.
  #   * Anonymous join slots           — `comments` and `audit` carry the *same* columns
  #     (comments, audit)                (`post_id`, `score`), so a hosted condition resolved against
  #                                      the wrong one of them is still valid SQL. The rows make it
  #                                      return different rows instead: one comment per post, only
  #                                      P1's over the `score > 10` bound (P2's sits *on* it, for
  #                                      the `>=` mutant), against a lone audit row whose score
  #                                      clears the bound for every row it is joined to.
  #   * Typed keyword-filter values    — `labels` holds a column of each kind the pair routing
  #     (labels)                         tells apart (`MyApp.Label`); the rows are explained at
  #                                      `@labels`.
  #
  # The read-only dataset above serves the query families. The one **write-path** family —
  # `:on_conflict` — needs a separate, mutable `accounts` table (UNIQUE `email`), reset to a single
  # baseline row by `reset_accounts!/1` before each upsert so its conflicting writes never touch the
  # query fixtures.

  @users [
    %{
      id: 1,
      name: "Alice",
      age: 18,
      active: true,
      role: "admin",
      score: 100,
      rating: 4.5,
      status: :active
    },
    %{
      id: 2,
      name: "Bob",
      age: 25,
      active: true,
      role: "user",
      score: nil,
      rating: 3.0,
      status: :active
    },
    %{
      id: 3,
      name: "Carol",
      age: 17,
      active: false,
      role: "mod",
      score: 50,
      rating: 2.5,
      status: :inactive
    },
    %{
      id: 4,
      name: "Dave",
      age: 18,
      active: false,
      role: "user",
      score: nil,
      rating: nil,
      status: :inactive
    },
    %{
      id: 5,
      name: "Eve",
      age: 40,
      active: true,
      role: "admin",
      score: 0,
      rating: 5.0,
      status: :active
    },
    %{
      id: 6,
      name: "Frank",
      age: 19,
      active: true,
      role: "user",
      score: 70,
      rating: 1.5,
      status: :active
    }
  ]

  @posts [
    %{id: 1, title: "P1", views: 10, published: true, user_id: 1},
    %{id: 2, title: "P2", views: 20, published: false, user_id: 2},
    # Orphan: no user has id 99, so an INNER join drops this row and a LEFT join keeps it.
    %{id: 3, title: "P3", views: 5, published: true, user_id: 99}
  ]

  # Schemaless (queried as `"comments"` / `"audit"`), and identical in shape on purpose — see
  # "Anonymous join slots" above. Read through `comments`, `score > 10` keeps comment 1 alone;
  # read through `audit`, it keeps every row the audit row is joined to.
  @comments [
    %{id: 1, post_id: 1, score: 20},
    %{id: 2, post_id: 2, score: 10},
    %{id: 3, post_id: 3, score: 5}
  ]

  @audit [%{id: 1, post_id: 2, score: 50}]

  # `folded` is a `MyApp.FoldedString`, whose `cast/1` downcases what its `dump/1` keeps: a
  # written `"Hello"` is dumped only and finds label 2, an interpolated one is cast first and
  # finds label 1. The two rows swap the cases between `plain` and `folded`, so a delivery that
  # pins a literal the source wrote changes which row a filter on `folded` returns at baseline.
  @labels [
    %{
      id: 1,
      plain: "Hello",
      folded: "hello",
      status: :active,
      uid: "3f2b1c9e-8d7a-4e6f-9a1b-2c3d4e5f6a7b"
    },
    %{
      id: 2,
      plain: "hello",
      folded: "Hello",
      status: :active,
      uid: "7c1d2e3f-4a5b-4c6d-8e9f-0a1b2c3d4e5f"
    },
    %{
      id: 3,
      plain: "zebra",
      folded: "zebra",
      status: :archived,
      uid: "0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d"
    }
  ]

  # The baseline row the on_conflict write tests reset `accounts` to before each activation: a single
  # row on email "a@x" whose `name` the swap is observed through (`:replace_all` rewrites it to the
  # upserted value, `:nothing` leaves it "Original"). Kept off the read-only query dataset entirely.
  @account_baseline %{email: "a@x", name: "Original"}

  @doc "(Re)create the fixture tables — dropping any existing ones first — and insert the seed rows."
  def populate!(repo) do
    create_tables!(repo)
    repo.insert_all(MyApp.User, Enum.map(@users, &put_joined_at/1))
    repo.insert_all(MyApp.Post, @posts)
    repo.insert_all("comments", @comments)
    repo.insert_all("audit", @audit)
    repo.insert_all(MyApp.Label, @labels)
    :ok
  end

  # `joined_at` is computed per run because `ago`/`from_now` are anchored to *now*: Frank (id 6)
  # joined a minute ago — inside any day-scale window around now — while everyone else joined ten
  # days back, on the historical side of both instants.
  defp put_joined_at(%{id: id} = user) do
    now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
    offset = if id == 6, do: -60, else: -10 * 24 * 60 * 60
    Map.put(user, :joined_at, NaiveDateTime.add(now, offset, :second))
  end

  @doc """
  Reset the write-path `accounts` table to its single baseline row (email "a@x" → name "Original").

  The on_conflict semantic tests call this before each activation, so a conflicting upsert under one
  mutant id can't leak into the next run — the `accounts` table is theirs alone, never read by the
  query fixtures.
  """
  def reset_accounts!(repo) do
    repo.delete_all(MyApp.Account)
    repo.insert_all(MyApp.Account, [@account_baseline])
    :ok
  end

  # The DDL is portable across the two supported engines (SQLite by default, Postgres under
  # `MUTARE_TEST_DB=postgres`) with three per-adapter column-type differences that a shared string
  # can't paper over:
  #
  #   * booleans (`active`, `published`) — Postgres needs a real `BOOLEAN`; SQLite has no boolean
  #     affinity and stores 0/1 in an `INTEGER` (the adapter dumps `true`/`false` to those).
  #   * `joined_at` (`:naive_datetime`) — Postgres needs a `TIMESTAMP`; SQLite keeps the ISO8601
  #     text the adapter dumps, so `TEXT`.
  #   * `labels.uid` (`:binary_id`) — Postgres needs a `UUID`; SQLite keeps the string form the
  #     adapter dumps by default, so `TEXT`.
  #
  # `users`/`posts` ids are supplied explicitly by `insert_all`, so a plain `INTEGER PRIMARY KEY`
  # column serves both engines. `accounts` is the exception: `reset_accounts!/1` and the upserted
  # `%Account{}` carry no id, so the column must **auto-generate** — `SERIAL` on Postgres,
  # SQLite's rowid-backed `INTEGER PRIMARY KEY` otherwise.
  defp create_tables!(repo) do
    bool = column_type(repo, :boolean)
    datetime = column_type(repo, :naive_datetime)
    serial_pk = column_type(repo, :serial_pk)

    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS users", [])
    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS posts", [])
    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS accounts", [])
    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS comments", [])
    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS audit", [])
    Ecto.Adapters.SQL.query!(repo, "DROP TABLE IF EXISTS labels", [])

    Ecto.Adapters.SQL.query!(
      repo,
      """
      CREATE TABLE users (
        id INTEGER PRIMARY KEY,
        name TEXT,
        age INTEGER,
        active #{bool},
        role TEXT,
        score INTEGER,
        rating REAL,
        joined_at #{datetime},
        status TEXT
      )
      """,
      []
    )

    Ecto.Adapters.SQL.query!(
      repo,
      """
      CREATE TABLE posts (
        id INTEGER PRIMARY KEY,
        title TEXT,
        views INTEGER,
        published #{bool},
        user_id INTEGER
      )
      """,
      []
    )

    # One DDL for both: the shared column names are the point (see "Anonymous join slots").
    for table <- ["comments", "audit"] do
      Ecto.Adapters.SQL.query!(
        repo,
        "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, post_id INTEGER, score INTEGER)",
        []
      )
    end

    Ecto.Adapters.SQL.query!(
      repo,
      """
      CREATE TABLE labels (
        id INTEGER PRIMARY KEY,
        plain TEXT,
        folded TEXT,
        status TEXT,
        uid #{column_type(repo, :binary_id)}
      )
      """,
      []
    )

    # The write-path `accounts` table. The UNIQUE index on `email` is what makes a second insert of
    # the same email a *conflict* the `on_conflict:` option resolves — without it, `conflict_target:
    # :email` has nothing to key off and the upsert just inserts a duplicate.
    Ecto.Adapters.SQL.query!(
      repo,
      """
      CREATE TABLE accounts (
        id #{serial_pk},
        email TEXT,
        name TEXT
      )
      """,
      []
    )

    Ecto.Adapters.SQL.query!(
      repo,
      "CREATE UNIQUE INDEX accounts_email_index ON accounts (email)",
      []
    )
  end

  # The per-adapter SQL column type for a logical column role. Keyed on `repo.__adapter__()` so the
  # DDL follows whichever engine `MUTARE_TEST_DB` selected — see `create_tables!/1` for the why.
  defp column_type(repo, role) do
    case {repo.__adapter__(), role} do
      {Ecto.Adapters.Postgres, :boolean} -> "BOOLEAN"
      {Ecto.Adapters.Postgres, :naive_datetime} -> "TIMESTAMP"
      {Ecto.Adapters.Postgres, :serial_pk} -> "SERIAL PRIMARY KEY"
      {Ecto.Adapters.Postgres, :binary_id} -> "UUID"
      {_sqlite, :boolean} -> "INTEGER"
      {_sqlite, :naive_datetime} -> "TEXT"
      {_sqlite, :serial_pk} -> "INTEGER PRIMARY KEY"
      {_sqlite, :binary_id} -> "TEXT"
    end
  end
end
