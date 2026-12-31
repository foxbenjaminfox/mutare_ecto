defmodule Mutare.Ecto.SpellingCases do
  @moduledoc false
  # The **spelling suite** — *does the same query get the same mutants however it is written?* —
  # and the pin under the README's "Coverage by spelling" tables: every row there is a `describe`
  # here, the gaps included. A gap is asserted as exactly what it is (the family reaches *no*
  # statement in that spelling), so closing one fails its test until the README row is rewritten
  # — a gap is declared, never discovered by respelling a query.
  #
  # A fixture is one query body; a family's **capability** on it is the set of statements its
  # mutants reach (`Mutare.Ecto.SemanticHarness.outcome/3`), which is independent of spelling and
  # of delivery by construction. Each test states that set as hand-written queries, so it reads as
  # "these are the mutated queries" rather than as rendered diffs — which differ between
  # spellings even where the mutants agree (`"p.active" → ""` vs. `q |> where(…) → q`).
  #
  # The same normal form carries the second distinction the suite holds: a **stage drop** that
  # weakens a query still runs, as another statement, while one that removes something a later
  # stage requires breaks — at build, plan, or run (`t:Mutare.Ecto.SemanticHarness.outcome/0`).
  #
  # A `use` template like `Mutare.Ecto.SemanticCases`, instantiated per engine by the same entry
  # file: the statements are engine-specific text, and every comparison is within one engine.
  defmacro __using__(opts) do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote location: :keep do
      @repo unquote(opts[:repo])

      import Ecto.Query

      alias Mutare.Ecto.SemanticHarness, as: H

      setup_all do: H.start_repo!(@repo)

      # The run's mutators for a fixture that needs core's families beside the plugin's — a
      # keyword-shorthand value, a pin's interior, and an upstream expression are all core's.
      @with_core [mutators: [:builtins, {Mutare.Ecto, repo: @repo}]]

      # Compile one spelling: a module whose `q/0` is `body`, with `helpers` (further defs the
      # body calls — a query another function builds) beside it. Every fixture is compiled under
      # the same module name; core wraps each compilation uniquely.
      defp fixture(body, opts \\ []) do
        {helpers, opts} = Keyword.pop(opts, :helpers, "")

        H.compile(
          """
          defmodule Q do
            import Ecto.Query
            #{helpers}
            def q do
              #{body}
            end
          end
          """,
          [repo: @repo] ++ opts
        )
      end

      # The statement a spelling runs as, unmutated.
      defp baseline({mod, _sites}), do: H.outcome(@repo, 0, &mod.q/0)

      # A family's capability on a fixture: the outcomes its mutants reach.
      defp reached({mod, sites}, family) do
        for site <- sites, H.family(site) == Atom.to_string(family), into: MapSet.new() do
          H.outcome(@repo, site.id, &mod.q/0)
        end
      end

      # The outcome of dropping the one pipe stage whose source matches `stage`.
      defp dropped({mod, sites}, stage) do
        id = Mutare.Test.site_id(sites, H.stage_drop(stage))
        H.outcome(@repo, id, &mod.q/0)
      end

      # The outcomes of hand-written queries — what a capability is stated as.
      defp statements(queries),
        do: MapSet.new(queries, fn query -> H.outcome(@repo, 0, fn -> query end) end)

      # Compile the spellings of one query, checking that they *are* one query: a pair whose
      # baselines differ would compare the mutants of two different queries.
      defp spellings(bodies, opts \\ []) do
        compiled = Map.new(bodies, fn {name, body} -> {name, fixture(body, opts)} end)
        [first | rest] = Enum.map(compiled, fn {_name, fixture} -> baseline(fixture) end)

        assert {:runs, _sql, _params} = first
        assert Enum.all?(rest, &(&1 == first)), "the spellings are not the same query"

        compiled
      end

      # Every spelling reaches exactly `queries` under `family`.
      defp assert_same(compiled, family, queries) do
        expected = statements(queries)

        for {name, fixture} <- compiled do
          assert reached(fixture, family) == expected,
                 "the #{name} spelling's #{family} mutants reach other statements"
        end
      end

      # ── one capability, both spellings ──────────────────────────────────────────────────────

      describe "Same in both spellings — a `where` condition, and its drop" do
        setup do
          %{
            compiled:
              spellings(
                from: ~S|from(p in "posts", where: p.views > 5, select: p.id)|,
                direct: ~S|select(where("posts", [p], p.views > 5), [p], p.id)|,
                pipe: ~S'"posts" |> where([p], p.views > 5) |> select([p], p.id)'
              )
          }
        end

        test "the operator swap", %{compiled: compiled} do
          assert_same(compiled, :comparison, [
            from(p in "posts", where: p.views >= 5, select: p.id)
          ])
        end

        test "the literal's off-by-one and zero", %{compiled: compiled} do
          assert_same(compiled, :integer_literal, [
            from(p in "posts", where: p.views > 6, select: p.id),
            from(p in "posts", where: p.views > 4, select: p.id),
            from(p in "posts", where: p.views > 0, select: p.id)
          ])
        end

        test "the filter drop", %{compiled: compiled} do
          assert_same(compiled, :filter_drop, [from(p in "posts", select: p.id)])
        end
      end

      describe "Same in both spellings — a `having` condition" do
        test "the aggregate and the operator inside it" do
          compiled =
            spellings(
              from:
                ~S|from(p in "posts", group_by: p.user_id, having: sum(p.views) > 5, select: p.user_id)|,
              pipe:
                ~S'"posts" |> group_by([p], p.user_id) |> having([p], sum(p.views) > 5) |> select([p], p.user_id)'
            )

          assert_same(compiled, :aggregate, [
            from(p in "posts",
              group_by: p.user_id,
              having: avg(p.views) > 5,
              select: p.user_id
            )
          ])

          assert_same(compiled, :comparison, [
            from(p in "posts",
              group_by: p.user_id,
              having: sum(p.views) >= 5,
              select: p.user_id
            )
          ])
        end
      end

      describe "Same in both spellings — a join's `on:` condition" do
        test "the operator swap" do
          compiled =
            spellings(
              from:
                ~S|from(p in "posts", join: c in "comments", on: c.post_id == p.id, select: {p.id, c.id})|,
              pipe:
                ~S'"posts" |> join(:inner, [p], c in "comments", on: c.post_id == p.id) |> select([p, c], {p.id, c.id})'
            )

          assert_same(compiled, :comparison, [
            from(p in "posts",
              join: c in "comments",
              on: c.post_id != p.id,
              select: {p.id, c.id}
            )
          ])
        end
      end

      describe "Same in both spellings — a keyword-shorthand value (core's families, pinned)" do
        test "the integer family's mutants, delivered through `^`" do
          compiled =
            spellings(
              [
                from: ~S|from(p in "posts", where: [views: 5], select: p.id)|,
                pipe: ~S'"posts" |> where(views: 5) |> select([p], p.id)'
              ],
              @with_core
            )

          assert_same(compiled, :integer, [
            from(p in "posts", where: [views: ^6], select: p.id),
            from(p in "posts", where: [views: ^4], select: p.id),
            from(p in "posts", where: [views: ^0], select: p.id)
          ])
        end
      end

      describe "Same in both spellings — a pinned value (core's families, in the written pin)" do
        # Two, without an integer literal of its own for core to mutate.
        @two "defp two, do: length([:a, :b])"

        test "a pinned bound's interior" do
          compiled =
            spellings(
              [
                from:
                  ~S|from(p in "posts", order_by: p.id, limit: ^(two() + 1), offset: ^(two() - 1), select: p.id)|,
                pipe:
                  ~S'"posts" |> order_by([p], p.id) |> limit(^(two() + 1)) |> offset(^(two() - 1)) |> select([p], p.id)'
              ],
              [helpers: @two] ++ @with_core
            )

          paged = fn limit, offset ->
            from(p in "posts", order_by: p.id, limit: ^limit, offset: ^offset, select: p.id)
          end

          assert_same(compiled, :arithmetic, [paged.(1, 1), paged.(3, 3)])

          # Each `1`, to `2` and to `0`.
          assert_same(compiled, :integer, [
            paged.(4, 1),
            paged.(2, 1),
            paged.(3, 0),
            paged.(3, 2)
          ])
        end

        test "a pinned keyword-shorthand value's interior, beside a written scalar" do
          compiled =
            spellings(
              [
                from:
                  ~S|from(p in "posts", where: [views: ^(two() + 3), published: true], select: p.id)|,
                direct:
                  ~S|select(where("posts", [p], views: ^(two() + 3), published: true), [p], p.id)|,
                pipe:
                  ~S'"posts" |> where(views: ^(two() + 3), published: true) |> select([p], p.id)'
              ],
              [helpers: @two] ++ @with_core
            )

          viewed = fn views ->
            from(p in "posts", where: [views: ^views, published: ^true], select: p.id)
          end

          assert_same(compiled, :arithmetic, [viewed.(-1)])
          assert_same(compiled, :integer, [viewed.(6), viewed.(4), viewed.(2)])
        end

        test "a pinned `on:` shorthand value's interior, as a `from` join and as a `join/5` stage" do
          compiled =
            spellings(
              [
                from:
                  ~S|from(p in "posts", join: c in "comments", on: [post_id: ^(two() + 1)], select: p.id)|,
                direct:
                  ~S|select(join("posts", :inner, [p], c in "comments", on: [post_id: ^(two() + 1)]), [p], p.id)|,
                pipe:
                  ~S'"posts" |> join(:inner, [p], c in "comments", on: [post_id: ^(two() + 1)]) |> select([p], p.id)'
              ],
              [helpers: @two] ++ @with_core
            )

          joined = fn post_id ->
            from(p in "posts", join: c in "comments", on: [post_id: ^post_id], select: p.id)
          end

          assert_same(compiled, :arithmetic, [joined.(1)])
          assert_same(compiled, :integer, [joined.(4), joined.(2)])
        end

        test "a pinned literal is core's, where the written one is the plugin's" do
          compiled =
            spellings(
              [
                from: ~S|from(p in "posts", order_by: p.id, limit: ^2, select: p.id)|,
                pipe: ~S'"posts" |> order_by([p], p.id) |> limit(^2) |> select([p], p.id)'
              ],
              @with_core
            )

          limited = fn limit ->
            from(p in "posts", order_by: p.id, limit: ^limit, select: p.id)
          end

          assert_same(compiled, :integer, [limited.(3), limited.(1), limited.(0)])
          # The plugin's own arm is the drop alone: no bump of a bound it did not write.
          assert_same(compiled, :bound, [from(p in "posts", order_by: p.id, select: p.id)])
        end
      end

      describe "Same in both spellings — a literal bound" do
        test "both bumps (pinned) and the drop" do
          compiled =
            spellings(
              from: ~S|from(p in "posts", order_by: p.id, limit: 2, select: p.id)|,
              pipe: ~S'"posts" |> order_by([p], p.id) |> limit(2) |> select([p], p.id)'
            )

          assert_same(compiled, :bound, [
            from(p in "posts", order_by: p.id, limit: ^3, select: p.id),
            from(p in "posts", order_by: p.id, limit: ^1, select: p.id),
            from(p in "posts", order_by: p.id, select: p.id)
          ])
        end
      end

      describe "Same in both spellings — an ordering" do
        test "the direction flip, of a written direction and of an implicit one" do
          for ordering <- ["[asc: p.views]", "p.views"] do
            compiled =
              spellings(
                from: ~s|from(p in "posts", order_by: #{ordering}, select: p.id)|,
                pipe: ~s'"posts" |> order_by([p], #{ordering}) |> select([p], p.id)'
              )

            assert_same(compiled, :ordering, [
              from(p in "posts", order_by: [desc: p.views], select: p.id)
            ])
          end
        end

        test "the nulls-placement flip" do
          compiled =
            spellings(
              from: ~S|from(p in "posts", order_by: [asc_nulls_first: p.views], select: p.id)|,
              pipe: ~S'"posts" |> order_by([p], asc_nulls_first: p.views) |> select([p], p.id)'
            )

          assert_same(compiled, :ordering_nulls, [
            from(p in "posts", order_by: [asc_nulls_last: p.views], select: p.id)
          ])
        end
      end

      describe "Same in both spellings — a computed `select` / `order_by` value" do
        test "the aggregate swap" do
          compiled =
            spellings(
              from: ~S|from(p in "posts", select: sum(p.views))|,
              pipe: ~S'"posts" |> select([p], sum(p.views))'
            )

          assert_same(compiled, :aggregate, [from(p in "posts", select: avg(p.views))])
        end

        test "the arithmetic swap, in a projection and in a sort key" do
          compiled =
            spellings(
              from: ~S|from(p in "posts", order_by: [desc: p.views * 2], select: p.views + p.id)|,
              pipe: ~S'"posts" |> order_by([p], desc: p.views * 2) |> select([p], p.views + p.id)'
            )

          assert_same(compiled, :arithmetic, [
            from(p in "posts", order_by: [desc: p.views / 2], select: p.views + p.id),
            from(p in "posts", order_by: [desc: p.views * 2], select: p.views - p.id)
          ])
        end

        test "the coalesce fallback drop" do
          compiled =
            spellings(
              from: ~S|from(p in "posts", select: coalesce(p.views, 0))|,
              pipe: ~S'"posts" |> select([p], coalesce(p.views, 0))'
            )

          assert_same(compiled, :coalesce, [from(p in "posts", select: p.views)])
        end
      end

      describe "Same in both spellings — a join's kind" do
        test "`left_join:` and `join(q, :left, …)` both narrow to the inner join" do
          compiled =
            spellings(
              from:
                ~S|from(p in "posts", left_join: c in "comments", on: c.post_id == p.id, select: {p.id, c.id})|,
              direct:
                ~S|select(join("posts", :left, [p], c in "comments", on: c.post_id == p.id), [p, c], {p.id, c.id})|,
              pipe:
                ~S'"posts" |> join(:left, [p], c in "comments", on: c.post_id == p.id) |> select([p, c], {p.id, c.id})'
            )

          assert_same(compiled, :join_type, [
            from(p in "posts",
              inner_join: c in "comments",
              on: c.post_id == p.id,
              select: {p.id, c.id}
            )
          ])
        end
      end

      describe "Same in both spellings — the drop of a clause nothing else in the query needs" do
        test "a grouping, a `distinct` and a `preload`" do
          compiled =
            spellings(
              [
                from: ~S|from(p in Post, group_by: p.id, distinct: true, preload: [:user])|,
                pipe: ~S'Post |> group_by([p], p.id) |> distinct(true) |> preload([:user])'
              ],
              helpers: "alias MyApp.Post"
            )

          assert_same(compiled, :clause_drop, [
            from(p in MyApp.Post, distinct: true, preload: [:user]),
            from(p in MyApp.Post, group_by: p.id, preload: [:user]),
            # A preload is a second query and changes no statement, so its drop lands on the
            # baseline's.
            from(p in MyApp.Post, group_by: p.id, distinct: true)
          ])
        end

        test "a `select_merge`, and a set operation" do
          for {from, pipe} <- [
                {~S|from(p in Post, select_merge: %{views: p.id})|,
                 ~S'Post |> select_merge([p], %{views: p.id})'},
                {~S|from(p in Post, union_all: ^published())|,
                 ~S'Post |> union_all(^published())'}
              ] do
            compiled =
              spellings([from: from, pipe: pipe],
                helpers: """
                alias MyApp.Post
                defp published, do: from(p in Post, where: p.published)
                """
              )

            assert_same(compiled, :clause_drop, [from(p in MyApp.Post)])
          end
        end
      end

      describe "Same in both spellings — a set operation" do
        test "`intersect` ↔ `except`" do
          compiled =
            spellings(
              [
                from: ~S|from(p in "posts", select: p.id, intersect: ^viewed())|,
                pipe: ~S'"posts" |> select([p], p.id) |> intersect(^viewed())'
              ],
              helpers: ~S|defp viewed, do: from(p in "posts", where: p.published, select: p.id)|
            )

          viewed = from(p in "posts", where: p.published, select: p.id)

          assert_same(compiled, :combination, [
            from(p in "posts", select: p.id, except: ^viewed)
          ])
        end
      end

      describe "Same in both spellings — a written binding list" do
        # One list each: the `from` form's is its *source* list, which every clause resolves
        # through, where a pipeline re-declares a list per stage and reorders each on its own.
        test "the transposition" do
          compiled =
            spellings(
              [
                from: ~S|from([p, c] in joined(), where: c.id > p.id)|,
                pipe: ~S'joined() |> where([p, c], c.id > p.id)'
              ],
              helpers: ~S"""
              defp joined do
                from(p in "posts", join: c in "comments", on: c.post_id == p.id, select: p.id)
              end
              """
            )

          assert_same(compiled, :binding_reorder, [
            from(p in "posts",
              join: c in "comments",
              on: c.post_id == p.id,
              where: p.id > c.id,
              select: p.id
            )
          ])
        end
      end

      # ── the gaps: one spelling only ─────────────────────────────────────────────────────────

      describe "Gap — a join, a `windows` and a `select` drop from a pipeline only" do
        # A `from` holds these back: its keyword list expands as a whole when the metamutant
        # compiles, and the rest of the list may need them (`Mutare.Ecto.Query`, "Clause drop").
        test "each drops as a stage, never as a `from` key" do
          %{from: from, pipe: pipe} =
            spellings(
              [
                from: ~S"""
                from(p in Post,
                  join: c in "comments",
                  on: c.post_id == p.id,
                  windows: [w: [partition_by: p.user_id]],
                  select: p.id
                )
                """,
                pipe: ~S"""
                Post
                |> join(:inner, [p], c in "comments", on: c.post_id == p.id)
                |> windows([p], w: [partition_by: p.user_id])
                |> select([p], p.id)
                """
              ],
              helpers: "alias MyApp.Post"
            )

          assert reached(from, :clause_drop) == MapSet.new()

          assert reached(pipe, :clause_drop) ==
                   statements([
                     from(p in MyApp.Post,
                       windows: [w: [partition_by: p.user_id]],
                       select: p.id
                     ),
                     from(p in MyApp.Post,
                       join: c in "comments",
                       on: c.post_id == p.id,
                       select: p.id
                     ),
                     from(p in MyApp.Post,
                       join: c in "comments",
                       on: c.post_id == p.id,
                       windows: [w: [partition_by: p.user_id]]
                     )
                   ])
        end
      end

      describe "Gap — a binding declaration keeps its queryable raw" do
        test "`from p in recent(2)` keeps the source raw; `where(recent(2), …)` hands it to core" do
          %{from: from, bare_from: bare_from, piped_from: piped_from, direct: direct, pipe: pipe} =
            spellings(
              [
                from: ~S|from(p in recent(2), where: p.published)|,
                bare_from: ~S|from(recent(2), as: :post, where: as(:post).published)|,
                piped_from: ~S'recent(2) |> from(as: :post, where: as(:post).published)',
                direct: ~S|where(recent(2), [p], p.published)|,
                pipe: ~S'recent(2) |> where([p], p.published)'
              ],
              [
                helpers:
                  ~S|defp recent(n), do: from(p in "posts", where: p.views > ^n, select: p.id)|
              ] ++ @with_core
            )

          recent = fn n ->
            from(p in "posts", where: p.views > ^n, where: p.published, select: p.id)
          end

          assert reached(from, :integer) == MapSet.new()

          for computed <- [bare_from, piped_from, direct, pipe] do
            assert reached(computed, :integer) == statements([recent.(3), recent.(1), recent.(0)])
          end
        end
      end

      describe "Parity — schema and table names stay unmutated in every spelling" do
        test "a schema alias is held back in direct and piped query stages" do
          %{from: from, piped_from: piped_from, direct: direct, pipe: pipe} =
            spellings(
              [
                from: ~S|from(p in Post, where: p.published)|,
                piped_from: ~S'Post |> from(as: :p, where: as(:p).published)',
                direct: ~S|where(Post, [p], p.published)|,
                pipe: ~S'Post |> where([p], p.published)'
              ],
              [helpers: "alias MyApp.Post"] ++ @with_core
            )

          for held_back <- [from, piped_from, direct, pipe],
              do: assert(reached(held_back, :alias) == MapSet.new())
        end

        test "likewise a table name, and core's string family" do
          %{direct: direct, pipe: pipe} =
            spellings(
              [
                direct: ~S|select(where("posts", [p], p.published), [p], p.id)|,
                pipe: ~S'"posts" |> where([p], p.published) |> select([p], p.id)'
              ],
              @with_core
            )

          assert reached(direct, :string) == MapSet.new()
          assert reached(pipe, :string) == MapSet.new()
        end
      end

      # ── one spelling, written in different places ───────────────────────────────────────────

      describe "Placement — inline subquery catalogs and upstream sources" do
        @outer ~S|from(p in "posts", where: p.id in subquery(INNER), select: p.id)|

        test "inline from and composed conditions mutate; binding sources remain raw" do
          inline_from =
            fixture(
              String.replace(
                @outer,
                "INNER",
                ~S|from(c in "comments", where: c.score > 3, select: c.post_id)|
              )
            )

          inline_pipe =
            fixture(
              String.replace(
                @outer,
                "INNER",
                ~S'"comments" |> where([c], c.score > 3) |> select([c], c.post_id)'
              )
            )

          final_stage =
            fixture(
              String.replace(
                @outer,
                "INNER",
                ~S'"comments" |> select([c], c.post_id) |> where([c], c.score > 3)'
              )
            )

          from_source =
            fixture(~S"""
            from(s in subquery(from(c in "comments", where: c.score > 3, select: %{id: c.post_id})),
              select: s.id
            )
            """)

          assert baseline(inline_from) == baseline(inline_pipe)
          assert baseline(inline_from) == baseline(final_stage)

          inner = from(c in "comments", where: c.score >= 3, select: c.post_id)

          expected =
            statements([from(p in "posts", where: p.id in subquery(inner), select: p.id)])

          assert reached(inline_from, :comparison) == expected
          assert reached(inline_pipe, :comparison) == expected
          assert reached(final_stage, :comparison) == reached(inline_from, :comparison)
          assert reached(from_source, :comparison) == MapSet.new()
        end

        test "a pinned bound's interior is core's, as an inline `from` key and as a stage" do
          placed = fn inner ->
            fixture(
              String.replace(@outer, "INNER", inner),
              [helpers: "defp two, do: length([:a, :b])"] ++ @with_core
            )
          end

          inline_from =
            placed.(
              ~S|from(c in "comments", order_by: c.id, limit: ^(two() + 1), offset: ^(two() - 1), select: c.post_id)|
            )

          inline_pipe =
            placed.(
              ~S'"comments" |> order_by([c], c.id) |> limit(^(two() + 1)) |> offset(^(two() - 1)) |> select([c], c.post_id)'
            )

          paged = fn limit, offset ->
            inner =
              from(c in "comments",
                order_by: c.id,
                limit: ^limit,
                offset: ^offset,
                select: c.post_id
              )

            from(p in "posts", where: p.id in subquery(inner), select: p.id)
          end

          assert baseline(inline_from) == baseline(inline_pipe)

          for inline <- [inline_from, inline_pipe] do
            assert reached(inline, :arithmetic) == statements([paged.(1, 1), paged.(3, 3)])

            assert reached(inline, :integer) ==
                     statements([paged.(4, 1), paged.(2, 1), paged.(3, 0), paged.(3, 2)])
          end
        end

        test "built first, the same subquery is an ordinary query and gets every family" do
          built_first =
            fixture(~S"""
            inner = from(c in "comments", where: c.score > 3, select: c.post_id)
            from(p in "posts", where: p.id in subquery(inner), select: p.id)
            """)

          inner = from(c in "comments", where: c.score >= 3, select: c.post_id)

          assert reached(built_first, :comparison) ==
                   statements([from(p in "posts", where: p.id in subquery(inner), select: p.id)])
        end
      end

      describe "Placement — a `^` pin's interior is core's where the pin is a parameter" do
        # Two, without an integer literal of its own for core to mutate.
        @sized "defp size, do: length([:a, :b])"

        test "`where: … > ^(size() + 1)` and `limit: ^(size() + 1)` mutate as the extracted variable does" do
          condition =
            fixture(
              ~S|from(p in "posts", where: p.views > ^(size() + 1), select: p.id)|,
              [helpers: @sized] ++ @with_core
            )

          bound =
            fixture(
              ~S|from(p in "posts", limit: ^(size() + 1), select: p.id)|,
              [helpers: @sized] ++ @with_core
            )

          extracted =
            fixture(
              ~S"""
              page = size() + 1
              from(p in "posts", limit: ^page, select: p.id)
              """,
              [helpers: @sized] ++ @with_core
            )

          assert reached(condition, :integer) ==
                   statements([
                     from(p in "posts", where: p.views > ^4, select: p.id),
                     from(p in "posts", where: p.views > ^2, select: p.id)
                   ])

          for placed <- [bound, extracted] do
            assert reached(placed, :integer) ==
                     statements([
                       from(p in "posts", limit: ^4, select: p.id),
                       from(p in "posts", limit: ^2, select: p.id)
                     ])
          end
        end

        test "pinned update fields reach the same writes as the extracted expressions" do
          compiled =
            spellings(
              [
                from: """
                from(u in MyApp.User, where: u.id > 1,
                  update: [set: [age: ^(size() + 1)], inc: [score: ^(size() - 1)]])
                """,
                pipe: """
                MyApp.User
                |> where([u], u.id > 1)
                |> update(set: [age: ^(size() + 1)], inc: [score: ^(size() - 1)])
                """,
                extracted: """
                age = size() + 1
                delta = size() - 1
                from(u in MyApp.User, where: u.id > 1, update: [set: [age: ^age], inc: [score: ^delta]])
                """
              ],
              [helpers: @sized] ++ @with_core
            )

          write = fn age, delta ->
            from(u in MyApp.User,
              where: u.id > 1,
              update: [set: [age: ^age], inc: [score: ^delta]]
            )
          end

          assert_same(compiled, :arithmetic, [write.(1, 1), write.(3, 3)])

          assert_same(compiled, :integer, [write.(2, 1), write.(4, 1), write.(3, 2), write.(3, 0)])
        end

        test "the interiors stay live beside a condition the plugin delivers, woven or rebuilt" do
          # A hosted condition makes core offer the whole `from` to the host, whose delivery
          # then stands around the selectors core put inside the pins: a splice for the woven
          # condition, a whole-call rebuild for the one before an overridden pinned bound
          # (`Mutare.Ecto.StaticCondition`). A mutant whose selector either one lost would
          # still be recorded and still build, as the baseline; only the statement it reaches
          # tells.
          woven =
            fixture(
              ~S|from(p in "posts", where: p.views > 1, where: [id: ^(size() + 3)], limit: ^(size() + 1), select: p.id)|,
              [helpers: @sized] ++ @with_core
            )

          rebuilt =
            fixture(
              ~S|from(p in "posts", where: p.views > 1, limit: ^(size() + 7), where: [id: ^(size() + 3)], limit: ^(size() + 1), select: p.id)|,
              [helpers: @sized] ++ @with_core
            )

          placed = fn id, limit ->
            from(p in "posts", where: p.views > 1, where: [id: ^id], limit: ^limit, select: p.id)
          end

          assert baseline(woven) == baseline(rebuilt)

          # The overridden `limit: ^(size() + 7)` adds nothing: it never reaches the query.
          for delivered <- [woven, rebuilt] do
            assert reached(delivered, :arithmetic) == statements([placed.(-1, 3), placed.(5, 1)])

            assert reached(delivered, :integer) ==
                     statements([
                       placed.(6, 3),
                       placed.(4, 3),
                       placed.(2, 3),
                       placed.(5, 4),
                       placed.(5, 2)
                     ])

            assert reached(delivered, :comparison) ==
                     statements([
                       from(p in "posts",
                         where: p.views >= 1,
                         where: [id: ^5],
                         limit: ^3,
                         select: p.id
                       )
                     ])
          end
        end

        test "a `dynamic` written inside a pinned `order_by` is left alone; built first, it is mutated" do
          inline =
            fixture(
              ~S|from(p in "posts", order_by: ^[asc: dynamic([p], p.views + p.id)], select: p.id)|
            )

          built_first =
            fixture(~S"""
            key = dynamic([p], p.views + p.id)
            from(p in "posts", order_by: ^[asc: key], select: p.id)
            """)

          assert baseline(inline) == baseline(built_first)
          assert reached(inline, :arithmetic) == MapSet.new()

          assert reached(built_first, :arithmetic) ==
                   statements([
                     from(p in "posts", order_by: [asc: p.views - p.id], select: p.id)
                   ])
        end
      end

      # ── stage drops: a weakened query, or a broken dependency ───────────────────────────────

      describe "Stage drop — a stage nothing later requires drops to a weaker query" do
        test "a join only the row set depends on" do
          compiled =
            fixture(
              ~S'"posts" |> join(:inner, [p], c in "comments", on: c.post_id == p.id) |> select([p], p.id)'
            )

          assert dropped(compiled, ~r/\|> join\(/) ==
                   H.outcome(@repo, 0, fn -> from(p in "posts", select: p.id) end)
        end

        test "a join before another: the drop runs, with the later bindings shifted onto its slot" do
          compiled =
            fixture(~S"""
            "posts"
            |> join(:inner, [p], c in "comments", on: c.post_id == p.id)
            |> join(:inner, [p], a in "audit", on: a.post_id == p.id)
            |> where([p, c], c.score > 3)
            |> select([p], p.id)
            """)

          # `c` is the second binding, which is now the audit join.
          shifted =
            from(p in "posts",
              join: a in "audit",
              on: a.post_id == p.id,
              where: a.score > 3,
              select: p.id
            )

          assert dropped(compiled, ~r/\|> join\(:inner, \[p\], c in/) ==
                   H.outcome(@repo, 0, fn -> shifted end)
        end
      end

      describe "Stage drop — a stage a later one requires drops to no query at all" do
        # Each of these mutants is killed by any test that runs the query, whatever it asserts:
        # the kill shows that the stage is *executed*, not that its effect is pinned.
        test "a join whose binding a later stage reads — by position or by name" do
          positional =
            fixture(
              ~S'"posts" |> join(:inner, [p], c in "comments", on: c.post_id == p.id) |> select([p, c], {p.id, c.id})'
            )

          named =
            fixture(
              ~S'"posts" |> join(:inner, [p], c in "comments", as: :c, on: c.post_id == p.id) |> select([c: c], c.id)'
            )

          # Ecto counts positional bindings when it plans, and resolves a name as the stage builds.
          assert dropped(positional, ~r/\|> join\(/) == {:breaks, :plan}
          assert dropped(named, ~r/\|> join\(/) == {:breaks, :build}
        end

        test "the `limit` a `with_ties` qualifies" do
          compiled =
            fixture(
              ~S'"posts" |> order_by([p], p.id) |> limit(2) |> with_ties(true) |> select([p], p.id)'
            )

          assert dropped(compiled, ~r/\|> limit\(/) == {:breaks, :build}
        end

        test "the `windows` an `over/2` names" do
          compiled =
            fixture(
              ~S'"posts" |> windows([p], w: [partition_by: p.user_id]) |> select([p], over(count(p.id), :w))'
            )

          assert dropped(compiled, ~r/\|> windows\(/) == {:breaks, :plan}
        end

        test "the `with_cte` a join reads from" do
          compiled =
            fixture(~S"""
            "posts"
            |> with_cte("viewed", as: ^from(v in "posts", where: v.views > 5, select: %{id: v.id}))
            |> join(:inner, [p], v in "viewed", on: v.id == p.id)
            |> select([p], p.id)
            """)

          assert dropped(compiled, ~r/\|> with_cte\(/) == {:breaks, :run}
        end

        test "the `select` a schemaless source needs" do
          compiled = fixture(~S'"posts" |> select([p], p.id)')

          assert dropped(compiled, ~r/\|> select\(/) == {:breaks, :plan}
        end
      end
    end
  end
end
