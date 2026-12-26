defmodule Mutare.Ecto.SemanticCases do
  @moduledoc false
  # The shared body of the semantic-layer suite (*does the mutant run?*), factored into a
  # `use`-able template so it can be instantiated **once per enabled engine**. Each generated test
  # module (`Mutare.Ecto.SemanticTest.SQLite`, and — when Postgres is enabled — `.Postgres`) sets
  # `@repo` to its Repo module and runs these exact fixtures against it. `@repo` is a per-module
  # constant, so there is no loop/late-binding hazard: every helper, mutator config, and fixture
  # source string below reads the one repo the module was instantiated with.
  #
  # Why a `use` template rather than a `for` inside one module: two engines need two *modules* (an
  # Ecto repo bakes its adapter in at compile time), and separate modules also mean the describe/test
  # names never collide, with no per-test disambiguation. See `Mutare.Ecto.SemanticHarness` for the
  # flip-and-compare mechanics each helper composes.
  #
  # Postgres-gated fixtures also prove the non-portable `like`↔`ilike`, LEFT→RIGHT join,
  # and `intersect_all`↔`except_all` swaps live. They use `H.postgres?/1` and, where the
  # mutation requires it, a `dialects: [:postgres]` configuration.
  defmacro __using__(opts) do
    # The quote is deliberately the whole suite — this module exists to inject it verbatim into each
    # per-engine test module — so the long-block heuristic doesn't apply.
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote location: :keep do
      @repo unquote(opts[:repo])

      alias Mutare.Ecto.SemanticHarness, as: H

      defp audit_source(body) do
        """
        defmodule Q do
          import Ecto.Query
          alias MyApp.{Post, User}
          def q do
            #{body}
          end
        end
        """
      end

      test "audit: repeated and association join delivery matches native SQL and rows" do
        for query <- [
              "from u in User, join: p in Post, on: p.user_id == u.id, on: p.views > 10, select: {u.id, p.id}, order_by: [u.id, p.id]",
              "User |> join(:inner, [u], p in Post, on: p.user_id == u.id, on: p.views > 10) |> select([u, p], {u.id, p.id}) |> order_by([u, p], [u.id, p.id])",
              "from u in User, join: p in assoc(u, :posts), on: p.views > 10, select: {u.id, p.id}, order_by: [u.id, p.id]",
              "from u in User, join: p in assoc(u, :linked_posts), on: p.views > 10, select: {u.id, p.id}, order_by: [u.id, p.id]",
              "from u in User, join: p in assoc(u, :posts_again), on: p.views > 10, select: {u.id, p.id}, order_by: [u.id, p.id]"
            ] do
          {baseline, mutant} =
            H.assert_delivery(@repo, audit_source(query), {"p.views > 10", "p.views >= 10"}, [
              :comparison
            ])

          assert baseline != mutant
        end
      end

      test "dropping the only row in a tuple IN predicate produces an empty result" do
        predicate = "{p.id, p.views} in [{1, 10}]"
        source = audit_source("from p in Post, where: #{predicate}, select: p.id")
        assert H.assert_delivery(@repo, source, {predicate, "false"}, [:membership]) == {[1], []}
      end

      test "changing a dynamic NTILE bucket count changes the partition" do
        source =
          audit_source("""
          value = dynamic([p], over(ntile(2), order_by: p.id))
          from p in Post, select: ^value, order_by: p.id
          """)

        assert H.assert_delivery(@repo, source, {"2", "3"}, [:integer_literal]) ==
                 {[1, 1, 2], [1, 2, 3]}
      end

      if @repo == MyApp.PgRepo do
        test "a Postgres set-returning projection can empty an EXISTS subquery" do
          source =
            audit_source("""
            from p in Post,
              where: exists(from r in Post, where: r.id == 1,
                select: fragment("generate_series(10, ?)", r.views + 1)),
              select: p.id, order_by: p.id
            """)

          assert H.assert_delivery(@repo, source, {"r.views + 1", "r.views - 1"}, [:arithmetic]) ==
                   {[1, 2, 3], []}
        end

        test "Postgres ANY and ALL preserve the predicate inside a wrapped subquery" do
          for {operator, expected} <- [{"== any", {[2], [1, 2]}}, {"!= all", {[1, 3], [3]}}] do
            source =
              audit_source("""
              from p in Post,
                where: p.id #{operator}(subquery(from r in Post, where: r.views > 10, select: r.id)),
                select: p.id, order_by: p.id
              """)

            assert H.assert_delivery(@repo, source, {"r.views > 10", "r.views >= 10"}, [
                     :comparison
                   ]) ==
                     expected
          end
        end
      end

      test "audit: value dynamics preserve native window and list semantics" do
        for body <- ["[p.views + 1]", "over(sum(p.views + 1), partition_by: p.user_id)"] do
          source =
            audit_source("""
            value = dynamic([p], #{body})
            from p in Post, select: ^value, order_by: p.id
            """)

          {baseline, mutant} =
            H.assert_delivery(@repo, source, {"p.views + 1", "p.views - 1"}, [:arithmetic])

          assert baseline != mutant
        end
      end

      test "audit: EXISTS observes arithmetic through set comparisons" do
        for combination <- [:except, :intersect] do
          source =
            audit_source("""
            right = from p in Post, where: p.id == 1, select: 2
            from u in User, where: exists(from p in Post, where: p.id == 1,
              select: 1 + 1, #{combination}: ^right), select: u.id, order_by: u.id
            """)

          {baseline, mutant} = H.assert_delivery(@repo, source, {"1 + 1", "1 - 1"}, [:arithmetic])
          assert baseline != mutant
        end
      end

      test "audit: a scalar top-one ordering picks a different value" do
        source =
          audit_source("""
          from u in User, where: u.age > subquery(from p in Post,
            order_by: [desc: p.views, desc: p.id], limit: 1, select: p.views),
            select: u.id, order_by: u.id
          """)

        {baseline, mutant} =
          H.assert_delivery(@repo, source, {"desc: p.views", "asc: p.views"}, [:ordering])

        assert baseline != mutant
      end

      test "audit: EXISTS offset and limit mutations change row existence" do
        for {clause, replacement} <- [
              {"limit: 2, offset: 1", "limit: 2, offset: ^0"},
              {"limit: 1", "limit: ^0"}
            ] do
          source =
            audit_source("""
            from u in User, where: exists(from p in Post, where: p.id == 1,
              #{clause}, select: p.id), select: u.id, order_by: u.id
            """)

          {baseline, mutant} = H.assert_delivery(@repo, source, {clause, replacement}, [:bound])
          assert baseline != mutant
        end
      end

      # Scores: Bob (2) and Dave (4) are NULL. `u.id - u.id` puts every user in one partition,
      # whose sum is never NULL; `u.id + u.id` gives each user their own, so Bob's and Dave's
      # sums are NULL. Ordered by `u.age + u.id` (tie-broken by id), the row after Carol and
      # Frank is Dave or Bob, so their one-row frames are NULL. Ordered by `u.age - u.id`, it is
      # Carol and Alice. The key's NULL-ness is the same in both, only its value differs.
      test "audit: beneath is_nil, a window's partition and ordering keys are observed by value" do
        for {window, rewrite} <- [
              {"partition_by: u.id - u.id", {"u.id - u.id", "u.id + u.id"}},
              {~s|order_by: [u.age + u.id, u.id], frame: fragment("ROWS BETWEEN 1 FOLLOWING AND 1 FOLLOWING")|,
               {"u.age + u.id", "u.age - u.id"}}
            ] do
          source =
            audit_source("""
            value = dynamic([u], is_nil(over(sum(u.score), #{window})))
            from u in User, select: ^value, order_by: u.id
            """)

          {baseline, mutant} = H.assert_delivery(@repo, source, rewrite, [:arithmetic])
          assert baseline != mutant
        end
      end

      # P1's projection `1 + 1` deduplicates with the right side's `2` into one row, which
      # `offset: 1` skips; `1 - 1` leaves `{0, 2}`, one row past the offset. With DISTINCT,
      # `p.id - p.id` is one row over all three posts, `p.id + p.id` three — an equivalent
      # mutant on an engine that drops DISTINCT inside EXISTS (`H.exists_counts_distinct_rows?/1`).
      test "audit: EXISTS observes a deduplicated projection through an offset" do
        distinct =
          if H.exists_counts_distinct_rows?(@repo),
            do: ["from p in Post, distinct: true, select: p.id - p.id, limit: 5, offset: 1"],
            else: []

        for inner <- [
              "from p in Post, where: p.id == 1, select: 1 + 1, union: ^right, limit: 5, offset: 1"
              | distinct
            ] do
          rewrite =
            if inner =~ "union", do: {"1 + 1", "1 - 1"}, else: {"p.id - p.id", "p.id + p.id"}

          source =
            audit_source("""
            right = from p in Post, where: p.id == 1, select: 2
            from u in User, where: exists(#{inner}), select: u.id, order_by: u.id
            """)

          {baseline, mutant} = H.assert_delivery(@repo, source, rewrite, [:arithmetic])
          assert baseline == []
          assert mutant != []
        end
      end

      # No post has id 99, so the inner query's input is empty. Ungrouped, `coalesce(0, sum(…))`
      # still aggregates it into one row; the drop, `select: 0`, projects no rows.
      test "audit: EXISTS observes a projection mutant that removes the only aggregate" do
        source =
          audit_source("""
          from u in User, where: exists(from p in Post, where: p.id == 99,
            select: coalesce(0, sum(p.views))), select: u.id, order_by: u.id
          """)

        {baseline, mutant} =
          H.assert_delivery(@repo, source, {"coalesce(0, sum(p.views))", "0"}, [:coalesce])

        assert baseline == [1, 2, 3, 4, 5, 6]
        assert mutant == []
      end

      # An aggregate can hide in a window operand, a merged field, a projection dynamic, or a
      # windowed fragment. Each original aggregates the empty input into one row.
      test "audit: EXISTS observes the only aggregate removed wherever it is written" do
        for {inner, expression} <- [
              {"from p in Post, where: p.id == 99, select: coalesce(0, over(sum(sum(p.views))))",
               "coalesce(0, over(sum(sum(p.views))))"},
              # The earlier `n` is replaced by the merge, so `sum(p.id)` never aggregates.
              {"from p in Post, where: p.id == 99, select: %{n: sum(p.id)}, select_merge: %{n: coalesce(0, sum(p.views))}",
               "coalesce(0, sum(p.views))"},
              {"from p in Post, where: p.id == 99, select: ^dynamic([p], coalesce(0, sum(p.views)))",
               "coalesce(0, sum(p.views))"},
              {~s|from p in Post, where: p.id == 99, select: coalesce(0, over(fragment("sum(sum(?))", p.views)))|,
               ~s|coalesce(0, over(fragment("sum(sum(?))", p.views)))|},
              # The update replaces the taken `views`, leaving only the aggregate.
              {"from p in Post, where: p.id == 99, select: %{map(p, [:views]) | views: coalesce(0, sum(p.views))}",
               "coalesce(0, sum(p.views))"},
              {"from p in Post, where: p.id == 99, select: merge(%{n: sum(p.id)}, %{n: coalesce(0, sum(p.views))})",
               "coalesce(0, sum(p.views))"}
            ] do
          source =
            audit_source("""
            from u in User, where: exists(#{inner}), select: u.id, order_by: u.id
            """)

          {baseline, mutant} = H.assert_delivery(@repo, source, {expression, "0"}, [:coalesce])
          assert baseline == [1, 2, 3, 4, 5, 6]
          assert mutant == []
        end
      end

      test "audit: EXISTS with a pinned true HAVING matches the native aggregate drop" do
        source =
          audit_source("""
          truth = true
          from u in User, where: exists(from p in Post, where: p.id == 99,
            having: ^truth, select: coalesce(0, sum(p.views))), select: u.id, order_by: u.id
          """)

        projection = "coalesce(0, sum(p.views))"
        native = Mutare.Ecto.TestSupport.compile_native(source)
        expected = Mutare.Ecto.TestSupport.compile_native(String.replace(source, projection, "0"))

        {instrumented, sites} =
          H.compile(source, mutators: [{Mutare.Ecto, repo: @repo, families: [:coalesce]}])

        id = Mutare.Test.site_id(sites, {projection, "0"})

        assert H.outcome(@repo, 0, &instrumented.q/0) == H.outcome(@repo, 0, &native.q/0)
        assert H.under(@repo, 0, &instrumented.q/0) == [1, 2, 3, 4, 5, 6]

        expected_statement = Ecto.Adapters.SQL.to_sql(:all, @repo, expected.q())
        selected = H.activate(id, &instrumented.q/0)
        assert Ecto.Adapters.SQL.to_sql(:all, @repo, selected) == expected_statement

        # Ecto 3.14.3 started retaining the lone true predicate. PostgreSQL groups on HAVING
        # alone, while SQLite rejects HAVING after the last aggregate is removed.
        {sql, _params} = expected_statement

        case {String.contains?(sql, " HAVING "), H.postgres?(@repo)} do
          {false, _} ->
            assert @repo.all(selected) == []

          {true, true} ->
            assert @repo.all(selected) == [1, 2, 3, 4, 5, 6]

          {true, false} ->
            assert_raise Exqlite.Error, ~r/HAVING clause on a non-aggregate query/, fn ->
              @repo.all(selected)
            end
        end
      end

      # A projection pin that picks between prebuilt dynamics, or computes the merge key that
      # replaces an aggregate, decides whether the empty input aggregates into one row. Core's
      # `true` → `false` in the pin flips that; no plugin family is enabled to supply it.
      test "audit: EXISTS observes a core mutant in a pin that decides the aggregation" do
        for {inner, baseline_ids, mutant_ids} <- [
              {"from p in Post, where: p.id == 99, select: ^(if true, do: aggregate, else: plain)",
               [1, 2, 3, 4, 5, 6], []},
              {"from p in Post, where: p.id == 99, select: %{n: sum(p.views)}, select_merge: %{^(if true, do: :n, else: :other) => 0}",
               [], [1, 2, 3, 4, 5, 6]}
            ] do
          source =
            audit_source("""
            aggregate = dynamic([p], sum(p.views))
            plain = dynamic(0)
            from u in User, where: exists(#{inner}), select: u.id, order_by: u.id
            """)

          {module, sites} =
            H.compile(source,
              mutators: [Mutare.Mutators.BooleanLiteral, {Mutare.Ecto, repo: @repo, families: []}]
            )

          assert H.observe(@repo, sites, {"true", "false"}, &module.q/0) ==
                   {baseline_ids, mutant_ids}
        end
      end

      # `views - views` puts every post in one bucket, which `offset: 1` skips; `views + views`
      # makes three. The grouping reads the alias only through its pinned dynamic.
      test "audit: EXISTS observes a projection alias read through a pinned grouping" do
        source =
          audit_source("""
          grouping = [dynamic(selected_as(:bucket))]
          from u in User, where: exists(from p in Post, group_by: ^grouping, limit: 10, offset: 1,
            select: selected_as(p.views - p.views, :bucket)), select: u.id, order_by: u.id
          """)

        assert H.assert_delivery(@repo, source, {"p.views - p.views", "p.views + p.views"}, [
                 :arithmetic
               ]) == {[], [1, 2, 3, 4, 5, 6]}
      end

      # SQLite reads the bare `p.user_id` from the row `min`/`max` picks: post 3 (user 99) for
      # the least views, post 2 (user 2) for the most. Postgres rejects the bare column.
      if @repo.__adapter__() == Ecto.Adapters.SQLite3 do
        test "audit: EXISTS observes which row an aggregate hands a bare HAVING column" do
          source =
            audit_source("""
            from u in User, where: exists(from p in Post, select: min(p.views),
              having: p.user_id == 2), select: u.id, order_by: u.id
            """)

          assert H.assert_delivery(@repo, source, {"min(p.views)", "max(p.views)"}, [:aggregate]) ==
                   {[], [1, 2, 3, 4, 5, 6]}
        end
      end

      # Ecto's runtime filter path drops a condition that is the literal `true`, so a woven
      # `true` must still reach the engine: as an `or_where`, before one, and as the coalesce
      # drop's replacement (which is equivalent here, so the mutant keeps every row).
      test "audit: a woven literal true keeps its OR clause" do
        for {query, {before, after_code}, family, expected} <- [
              {"from p in Post, where: false, or_where: true, select: p.id, order_by: p.id",
               {"true", "false"}, :boolean_literal, {[1, 2, 3], []}},
              {"from p in Post, where: true, or_where: p.views > 100, select: p.id, order_by: p.id",
               {"true", "false"}, :boolean_literal, {[1, 2, 3], []}},
              {"from p in Post, group_by: p.user_id, having: false, or_having: true, select: p.user_id, order_by: p.user_id",
               {"true", "false"}, :boolean_literal, {[1, 2, 99], []}},
              {"from p in Post, where: false, or_where: coalesce(true, false), select: p.id, order_by: p.id",
               {"coalesce(true, false)", "true"}, :coalesce, {[1, 2, 3], [1, 2, 3]}},
              {"from p in Post, where: false, or_where: filter(true), select: p.id, order_by: p.id",
               {"true", "false"}, :boolean_literal, {[1, 2, 3], []}}
            ] do
          source = audit_source(query)
          assert H.assert_delivery(@repo, source, {before, after_code}, [family]) == expected
        end
      end

      # A splice's placeholders all name one parameter, which the static planner binds once and
      # the dynamic path once per placeholder: woven, the baseline bound four values to two.
      test "audit: a condition with a fragment splice keeps its parameters" do
        source =
          audit_source("""
          values = [1, 2]
          from p in Post, where: fragment("? IN (?)", p.id, splice(^values)) and p.views > 10,
            select: p.id, order_by: p.id
          """)

        assert H.assert_delivery(@repo, source, {"p.views > 10", "p.views >= 10"}, [:comparison]) ==
                 {[2], [1, 2]}
      end

      # A macro may expand to that splice where the source shows none, so a condition holding a
      # call Ecto can only be expanding is rebuilt too.
      test "audit: a condition with a macro that may splice keeps its parameters" do
        source =
          audit_source("""
          import Mutare.Ecto.QueryMacros
          values = [1, 2]
          from p in Post, where: member_sql(p.id, ^values) and p.views > 10,
            select: p.id, order_by: p.id
          """)

        assert H.assert_delivery(@repo, source, {"p.views > 10", "p.views >= 10"}, [:comparison]) ==
                 {[2], [1, 2]}

        refute Mutare.Ecto.TestSupport.metamutant(source, repo: @repo) =~
                 "Query.dynamic("
      end

      # A subquery wrapper's argument is Elixir, built into its own query with its own
      # parameters, so a splice there leaves the enclosing condition weavable.
      test "audit: a splice inside an inline subquery keeps its parameters when woven" do
        source =
          audit_source("""
          values = [1, 2]
          from p in Post, as: :p,
            where:
              exists(from r in Post,
                where: fragment("? IN (?)", r.id, splice(^values)) and r.id == parent_as(:p).id) and
                p.views > 10,
            select: p.id, order_by: p.id
          """)

        assert H.assert_delivery(@repo, source, {"p.views > 10", "p.views >= 10"}, [:comparison]) ==
                 {[2], [1, 2]}

        assert Mutare.Ecto.TestSupport.metamutant(source, repo: @repo) =~
                 "Query.dynamic("
      end

      # A woven condition makes the rest of its `from` runtime, where a later `or_where: true`
      # would be discarded, so no condition of a `from` holding such a filter is woven.
      test "audit: weaving a sibling condition keeps a later literal true" do
        for {query, expected} <- [
              {"from p in Post, where: p.views > 10, or_where: true, select: p.id, order_by: p.id",
               {[1, 2, 3], [1, 2, 3]}},
              {"from p in Post, where: p.views > 10, or_where: [], select: p.id, order_by: p.id",
               {[1, 2, 3], [1, 2, 3]}}
            ],
            families <- [[:comparison], :default] do
          source = audit_source(query)

          assert H.assert_delivery(@repo, source, {"p.views > 10", "p.views >= 10"}, families) ==
                   expected
        end
      end

      # Statically, `^"true"` takes the where clause's `:boolean` type through `coalesce` and
      # binds `true`; woven into a dynamic it would bind the string, which SQLite reads as false.
      test "audit: a pin typed by its where clause keeps its cast" do
        source =
          audit_source("""
          flag = "true"
          from p in Post, where: coalesce(^flag, false), select: p.id, order_by: p.id
          """)

        assert H.assert_delivery(@repo, source, {"false", "true"}, [:boolean_literal]) ==
                 {[1, 2, 3], [1, 2, 3]}
      end

      if @repo.__adapter__() == Ecto.Adapters.SQLite3 do
        # The keyword filter is `p.user_id == 2` on a bare column; see the bare-HAVING case.
        test "audit: EXISTS observes an aggregate swap under a keyword having" do
          source =
            audit_source("""
            from u in User, where: exists(from p in Post, select: min(p.views),
              having: [user_id: 2]), select: u.id, order_by: u.id
            """)

          assert H.assert_delivery(@repo, source, {"min(p.views)", "max(p.views)"}, [:aggregate]) ==
                   {[], [1, 2, 3, 4, 5, 6]}
        end

        # Either evaluation order works. Grouped by age, Alice's score of 100 matches.
        # Grouped by score, Bob's age of 25 matches. Dave has Alice's age and Bob's NULL
        # score, so MAX(id) chooses him over either of them and no row matches.
        test "audit: repeated field syntax in GROUP BY and HAVING can name different columns" do
          source =
            audit_source("""
            Process.delete(:seen)
            field_name = fn -> if Process.put(:seen, true), do: :age, else: :score end
            from p in Post, where: exists(from u in User,
              group_by: field(u, ^field_name.()), having: field(u, ^field_name.()) in ^[100, 25],
              select: min(u.id)), select: p.id, order_by: p.id
            """)

          assert H.assert_delivery(@repo, source, {"min(u.id)", "max(u.id)"}, [:aggregate]) ==
                   {[1, 2, 3], []}
        end

        # Beneath `is_nil`, `min` → `max` keeps the predicate but not the row SQLite reads the
        # bare `p.title` from. The published group holds P1 (10 views) and P3 (5 views): `min`
        # reads P3's title, `max` P1's. The unpublished group is P2 alone either way.
        test "audit: an aggregate swap beneath is_nil moves SQLite's bare column" do
          source =
            audit_source("""
            from p in Post, group_by: p.published, having: not is_nil(min(p.views)),
              select: p.title, order_by: p.title
            """)

          assert H.assert_delivery(@repo, source, {"min(p.views)", "max(p.views)"}, [:aggregate]) ==
                   {["P2", "P3"], ["P1", "P2"]}
        end

        # The named window's `sum` makes the query aggregate its empty input into one row only
        # while the projection uses the window (the definition stays written in the mutant).
        test "audit: EXISTS keeps an aggregate drop whose only aggregate is a named window's" do
          source =
            audit_source("""
            from u in User, where: exists(from p in Post, where: p.id == 99,
              windows: [w: [order_by: sum(p.views)]],
              select: coalesce(0, over(row_number(), :w))), select: u.id, order_by: u.id
            """)

          assert H.assert_delivery(@repo, source, {"coalesce(0, over(row_number(), :w))", "0"}, [
                   :coalesce
                 ]) == {[1, 2, 3, 4, 5, 6], []}
        end

        # The nested MAX reads only the enclosing post. It aggregates the empty input to
        # the EXISTS query into one row, even though COALESCE never needs its result.
        @tag needs_ecto: ">= 3.12.5"
        test "audit: a nested subquery can aggregate the query observed by EXISTS" do
          for nested <- [
                "from(c in User, select: max(parent_as(:post).views))",
                "from(c in User, select: ^aggregate)",
                "nested"
              ] do
            projection = "coalesce(0, subquery(#{nested}))"

            source =
              audit_source("""
              aggregate = dynamic(max(parent_as(:post).views))
              nested = from c in User, select: ^aggregate
              from u in User, where: exists(from p in Post, as: :post, where: p.id == 99,
                select: #{projection}), select: u.id, order_by: u.id
              """)

            assert H.assert_delivery(@repo, source, {projection, "0"}, [:coalesce]) ==
                     {[1, 2, 3, 4, 5, 6], []}
          end
        end

        # `max(parent_as(:outer).age)` aggregates the outer query, so without the `sum` the
        # inner query does not aggregate its empty input into a row.
        @tag needs_ecto: ">= 3.12.5"
        test "audit: EXISTS keeps an aggregate drop beside a correlated aggregate" do
          source =
            audit_source("""
            from u in User, as: :outer,
              having: exists(from p in Post, where: p.id == 99,
                select: coalesce(0, sum(p.views)) + max(parent_as(:outer).age)),
              select: count(u.id)
            """)

          assert H.assert_delivery(@repo, source, {"coalesce(0, sum(p.views))", "0"}, [:coalesce]) ==
                   {[6], []}
        end
      end

      # `GROUP BY 1` groups by the projection: `views - views` is one group, which `offset: 1`
      # skips; `views + views` is three.
      test "audit: EXISTS observes a projection grouped by position" do
        source =
          audit_source("""
          from u in User, where: exists(from p in Post, group_by: 1, limit: 10, offset: 1,
            select: p.views - p.views), select: u.id, order_by: u.id
          """)

        assert H.assert_delivery(@repo, source, {"p.views - p.views", "p.views + p.views"}, [
                 :arithmetic
               ]) == {[], [1, 2, 3, 4, 5, 6]}
      end

      # `group_by: nil` renders no GROUP BY, so the aggregate still makes one row of no input.
      test "audit: EXISTS keeps the aggregate drop under group_by: nil" do
        source =
          audit_source("""
          from u in User, where: exists(from p in Post, where: p.id == 99, group_by: nil,
            select: coalesce(0, sum(p.views))), select: u.id, order_by: u.id
          """)

        assert H.assert_delivery(@repo, source, {"coalesce(0, sum(p.views))", "0"}, [:coalesce]) ==
                 {[1, 2, 3, 4, 5, 6], []}
      end

      # The limit comes from `base`, so the direction picks user 1's post or the orphan's.
      test "audit: a value subquery orders under the limit its source brings" do
        source =
          audit_source("""
          base = from p in Post, limit: 1
          from u in User, where: u.id == subquery(from p in base, order_by: [asc: p.user_id],
            select: p.user_id), select: u.id
          """)

        assert H.assert_delivery(@repo, source, {"asc: p.user_id", "desc: p.user_id"}, [:ordering]) ==
                 {[1], []}
      end

      # `DISTINCT ON (published)` keeps one post per publication status, the first in the
      # inner order: the last published and the last unpublished post, or the first of each.
      test "audit: a value subquery orders under a distinct on expressions" do
        if H.postgres?(@repo) do
          source =
            audit_source("""
            from p in Post, where: p.id in subquery(from q in Post, distinct: q.published,
              order_by: [desc: q.id], select: q.id), select: p.id, order_by: p.id
            """)

          assert H.assert_delivery(@repo, source, {"desc: q.id", "asc: q.id"}, [:ordering]) ==
                   {[2, 3], [1, 2]}
        end
      end

      # Dropping the effective `limit: 5` uncovers the overridden `limit: 0`; dropping a pinned
      # limit lifts a runtime zero. Both change existence.
      test "audit: an EXISTS limit drop is observed when what it uncovers is zero" do
        for {inner, removed, dropped} <- [
              {"from p in Post, limit: 0, limit: 5, select: p.id", " limit: 5,", "5"},
              {"from p in Post, limit: ^n, select: p.id", " limit: ^n,", "^n"}
            ] do
          source =
            audit_source("""
            n = 0
            from u in User, where: exists(#{inner}), select: u.id, order_by: u.id
            """)

          {baseline, mutant} =
            H.assert_delivery(@repo, source, {removed, ""}, [:bound], {dropped, ""})

          assert baseline != mutant
        end
      end

      # Mutant lookup comes straight from core — the harness owns no lookup helper. Most tests are the
      # standard flip-and-compare pair, resolved and observed in one step by core's `observe_mutant/3`
      # (through `H.observe/4` / the `observe_*` helpers below): the mutant named by its
      # `{original, mutated}` diff, using exact strings or regular expressions. When distinct
      # sites have the same logical diff, select their source location first. The baseline runs
      # first, pinned to core's baseline selection. `site_id/2` remains for a build observed under
      # several mutant ids; `site_by/3` supports predicates beyond a diff pair.
      import Mutare.Test, only: [site_id: 2, site_by: 3]

      # Start + seed the real `MyApp.Repo` once for this module (and tear it down after). Owning the DB
      # lifecycle here — rather than in `test_helper.exs` — keeps every other test run, and the exqlite
      # NIF's runtime cost, out of it.
      setup_all do: H.start_repo!(@repo)

      # Build the metamutant for `source`, returning `{module, sites}`. Every fixture exposes a single
      # 0-arity `q/0` that returns the (full) query, so a test only varies the active id.
      defp build(source), do: H.compile(source, repo: @repo)

      # Run fixture `module`'s `q/0` under active mutant `id`, returning the sorted `Repo.all` rows.
      # These per-id observations serve the tests `observe_ids/3` can't: a mutant located by
      # `site_by/3` (the drops), a build observed under several ids, and the baseline-only regressions.
      defp ids(module, id), do: module |> q_under(id) |> Enum.sort()

      defp q_under(module, id), do: H.under(@repo, id, fn -> apply(module, :q, []) end)

      # The flip-and-compare pair for fixture `module`'s `q/0` (`H.observe/4` — core's
      # `observe_mutant/3` over the harness's Repo observation), both sides sorted like `ids/2`.
      # The workhorse of the query-family tests.
      defp observe_ids(module, sites, pattern) do
        {baseline, mutant} = observe_rows(module, sites, pattern)
        {Enum.sort(baseline), Enum.sort(mutant)}
      end

      # The unsorted twin, for observations where row order or a single computed value is the point.
      defp observe_rows(module, sites, pattern) do
        H.observe(@repo, sites, pattern, fn -> apply(module, :q, []) end)
      end

      # Write-path observation for the `:on_conflict` tests. Unlike the query families, an on_conflict
      # mutant changes what `Repo.insert/2` *does* on a unique conflict — so the test resets the
      # dedicated `accounts` table to its baseline row, runs the upsert under a chosen mutant id, and
      # reads the row's `name` back (or asserts the call raises).
      defp reset_accounts!, do: MyApp.Seed.reset_accounts!(@repo)

      defp account_name do
        import Ecto.Query
        @repo.one(from(a in MyApp.Account, where: a.email == "a@x", select: a.name))
      end

      # The account row for `email`, or `nil` — the persistence/validation tests observe a write
      # through the row's presence/absence, not through the call's return shape alone.
      defp account(email) do
        import Ecto.Query
        @repo.one(from(a in MyApp.Account, where: a.email == ^email))
      end

      # Normalize an adapter-typed aggregate value for numeric comparison: SQLite's AVG is a float,
      # other adapters may hand back a Decimal.
      defp to_number(%Decimal{} = d), do: Decimal.to_float(d)
      defp to_number(n) when is_number(n), do: n * 1.0

      # Did `fun` raise? Used instead of `assert_raise SpecificError` so the raise-observed on_conflict
      # test stays stable across the CI matrix's ecto_sqlite3 versions (the exception *type* for a unique
      # violation is adapter-version detail; *that it raises at all* is the live signal).
      defp raises?(fun) do
        fun.()
        false
      rescue
        _ -> true
      end

      describe "Comparison — `>` ↔ `>=` (dynamic-injected)" do
        # `u.age > 18` vs `u.age >= 18` differ only on the boundary rows (age == 18). If the injected
        # `dynamic([u], u.age >= 18)` were inert, the mutant would return the baseline set and this fails.
        test "the >= mutant admits the age-boundary rows the > baseline excludes" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age > 18, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age > 18", "u.age >= 18"})

          # Baseline: ages strictly over 18 — Bob(25), Eve(40), Frank(19).
          assert baseline == [2, 5, 6]
          # The `>=` mutant additionally keeps the two age-18 rows (Alice, Dave).
          assert mutant == [1, 2, 4, 5, 6]
          assert mutant -- baseline == [1, 4]
        end
      end

      describe "Island sub-contract — a core mutant of a pin interior (dynamic-injected)" do
        # A `^(8 + 10)` interior is ordinary Elixir the host sub-contracts to core's generation
        # (`Mutare.Analyze.collect_expression/3`), relaying each rebuild through its own weave with
        # `producer:` attribution. Compile-level attribution is SubcontractTest's; here we prove the
        # relayed mutant is **live**: flipping the active id changes the *parameter* the query binds,
        # and the engine's result set moves exactly as core's integer bump predicts.
        test "the integer-succ island mutant tightens the bound the baseline parameter set" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: u.age > ^(8 + 10), select: u.id)
              end
              """,
              mutators: [:integer, {Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} =
            observe_ids(mod, sites, {"10", "11"})

          # Baseline binds 18 — ages strictly over 18: Bob(25), Eve(40), Frank(19).
          assert baseline == [2, 5, 6]

          # The island mutant binds 19, so the boundary row Frank(19) falls out — the parameter the
          # woven dynamic interpolates really did change at runtime.
          assert mutant == [2, 5]
        end

        # The whole-call twin: the same island inside a **free-standing** `dynamic/1,2` is
        # sub-contracted through the same seam but delivered as an in-place whole-call rewrite
        # (`Mutare.Ecto.Dynamic` — no weave; the call sits in expression position and the mutated
        # `DynamicExpr` is spliced downstream by the raw `where(^d)`). Proves *that* delivery is
        # live too: the rebuilt call binds a different parameter and the result set moves.
        test "the integer-succ island mutant of a spliced free-standing dynamic is live" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q do
                  d = dynamic([u], u.age > ^(8 + 10))
                  from(u in User, select: u.id) |> where(^d)
                end
              end
              """,
              mutators: [:integer, {Mutare.Ecto, repo: @repo}]
            )

          site =
            site_id(sites, {"10", "11"})

          baseline = ids(mod, 0)
          mutant = ids(mod, site)

          # Baseline binds 18 — ages strictly over 18: Bob(25), Eve(40), Frank(19).
          assert baseline == [2, 5, 6]

          # The relayed mutant binds 19 — the boundary row Frank(19) falls out, exactly as in the
          # hosted twin above.
          assert mutant == [2, 5]
        end

        # The full-set twin: the island's *Ecto*. A pin interior is analyzed with the run's
        # complete spec set, so an inline `dynamic(...)` literal chosen by pinned Elixir logic
        # is offered whole-call back to the plugin itself (`Mutare.Ecto.Dynamic`) — its SQL
        # mutates under SQL semantics and the rebuild rides the same weave. Plugin-only run:
        # the producer *is* the plugin, no core family needed. Proves the woven branch carrying
        # an inner-dynamic mutant builds a valid query and moves the result set exactly as the
        # comparison swap predicts.
        test "an inner dynamic's comparison mutant is live through the woven pin" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q do
                  flag = true
                  from(u in User,
                    where: ^(if flag, do: dynamic([u], u.age > 18), else: dynamic([u], u.age < 0)),
                    select: u.id
                  )
                end
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/u\.age > 18/, ~r/u\.age >= 18/})

          # Baseline takes the `flag` branch — ages strictly over 18: Bob(25), Eve(40), Frank(19).
          assert baseline == [2, 5, 6]

          # The inner-dynamic mutant admits the two age-18 boundary rows (Alice, Dave): the
          # mutated branch really is the one the pinned `if` selected and spliced.
          assert mutant == [1, 2, 4, 5, 6]
          assert mutant -- baseline == [1, 4]
        end

        # The root pin's other native arm: a **keyword filter**. The fixture above would run
        # behind a `dynamic/2` wrap too (a nested `^DynamicExpr` is spliced), but a keyword list
        # is a field filter only at a condition's root — so these run only because a root pin
        # is woven pin-only (`Mutare.Ecto.Host.Target`). Both halves are the proof: the
        # *baseline* is still Ecto's `u.age == ^18`, and the mutant moves the rows as a
        # different filter value predicts.
        test "a root keyword filter's value mutant is live, over an intact baseline" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: ^[age: 18], select: u.id)
              end
              """,
              mutators: [:integer, {Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} = observe_ids(mod, sites, {"18", "19"})

          # Baseline filters `age == 18`: Alice, Dave.
          assert baseline == [1, 4]
          # The mutant filters `age == 19`: Frank alone.
          assert mutant == [6]
        end

        test "a computed root filter's value mutant is live, over an intact baseline" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q do
                  only_active = true
                  from(u in User,
                    where: ^(if only_active, do: [active: true], else: []),
                    select: u.id
                  )
                end
              end
              """,
              mutators: [:boolean, {Mutare.Ecto, repo: @repo}]
            )

          # The assignment and the filter contain identical boolean literals. Their
          # precise reports now differ by location, so select the filter's line.
          filter_sites = Enum.filter(sites, &(&1.line == 7))
          {baseline, mutant} = observe_ids(mod, filter_sites, {"true", "false"})

          # Baseline keeps the active users: Alice, Bob, Eve, Frank.
          assert baseline == [1, 2, 5, 6]
          # The mutant keeps the inactive ones instead: Carol, Dave.
          assert mutant == [3, 4]
        end

        # A root pin on a standalone join written without `x in`, woven pin-only. The realistic
        # occupant is an inline `dynamic`, which names the joined binding itself; its SQL is the
        # plugin's own to mutate, so this runs plugin-alone.
        test "an unnamed standalone join's root-pin on: carries a live inline-dynamic mutant" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                posts = from(p in Post, select: %{user_id: p.user_id, views: p.views})

                from(u in User, select: u.id)
                |> join(:inner, [u], subquery(posts),
                  on: ^dynamic([u, s], s.user_id == u.id and s.views > 10)
                )
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {~r/s\.views > 10/, ~r/s\.views >= 10/})

          # Baseline: only P2 (20 views) clears `> 10` — its author, Bob.
          assert baseline == [2]
          # The `>=` mutant admits the boundary post P1 (10 views) — Alice joins.
          assert mutant == [1, 2]
        end

        # The lowered twin: the island's *hosted* Ecto. A standalone query built inside the pin
        # (`^Repo.all(from ...)`) has its `where:` condition swap deliverable only by hosting —
        # which cannot nest — so core's collect **lowers** the hosted target: the mutant is the
        # whole inner `from` rebuilt with the mutated condition spliced `^dynamic(...)`-pinned,
        # by construction the value the weave takes when that branch is active. Proves the
        # lowered rebuild builds a valid query at runtime and the inner result set moves the
        # outer rows exactly as the swap predicts.
        test "an inner from's lowered condition mutant is live through the woven pin" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.{Post, User}
                def q do
                  from(u in User,
                    where:
                      u.id in ^#{inspect(@repo)}.all(
                        from(p in Post, where: p.views > 10, select: p.user_id)
                      ),
                    select: u.id
                  )
                end
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/p\.views > 10/, ~r/p\.views >= 10/})

          # Baseline: only P2 (views 20) clears the bound — its author, Bob.
          assert baseline == [2]

          # The lowered `>=` mutant admits P1 (views == 10, the boundary), adding Alice: the
          # rebuilt inner query really is the one the pin evaluated and bound.
          assert mutant == [1, 2]
        end
      end

      describe "Shorthand interpolation — a core integer mutant of a `where: [col: v]` value" do
        # The `{:keyword, …}`/`:interpolated` routing hands a shorthand scalar to *core's* integer
        # family, delivered `^`-pinned by core. The routing is the plugin's, the delivery core's —
        # and neither unit suite proves the pinned parameter actually *binds*. Same closure as the
        # island sub-contract test: flip the core mutant and watch the bound value move the rows.
        test "the integer-succ mutant of a shorthand value changes which rows match" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: [age: 18], select: u.id)
              end
              """,
              mutators: [:integer, {Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} = observe_ids(mod, sites, {"18", "19"})

          # Baseline binds 18 — the equality keeps Alice and Dave (both 18).
          assert baseline == [1, 4]
          # The mutant binds 19 — only Frank matches; the parameter, not the source, changed.
          assert mutant == [6]
        end

        # A hosted sibling summons the host for the whole call, and an explicit binding list puts
        # the shorthand where a predicate usually sits. Neither may turn the filter into a hosted
        # predicate (`Mutare.Ecto.Host.Condition`): `dynamic/2` refuses its pairs, so the
        # metamutant would not even compile — and a splice over the clause would orphan core's
        # mutant. The same observation as above must hold, unchanged, in both shapes.
        test "the same mutant is live beside a hosted `limit:`" do
          assert shorthand_age_mutant(
                   "from(u in User, where: [age: 18], limit: 10, select: u.id)"
                 ) ==
                   {[1, 4], [6]}
        end

        test "the same mutant is live after an explicit binding list" do
          assert shorthand_age_mutant("User |> where([u], age: 18) |> select([u], u.id)") ==
                   {[1, 4], [6]}
        end

        defp shorthand_age_mutant(body) do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: #{body}
              end
              """,
              mutators: [:integer, {Mutare.Ecto, repo: @repo}]
            )

          observe_ids(mod, sites, {"18", "19"})
        end
      end

      describe "Comparison — binding-less `as(:_)` condition (empty-binding dynamic)" do
        # The same `>` ↔ `>=` family, but the `where` is written with **no binding list** — it references
        # a *named* binding (`as(:user)`), so the host weaves an empty-binding `dynamic([], …)`. Proves
        # that path is live, not just compile-clean: an inert injection would hand back the baseline set.
        test "the >= mutant of a binding-less named-binding where admits the boundary rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                from(u in User, as: :user, select: u.id)
                |> where(as(:user).age > 18)
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"as(:user).age > 18", "as(:user).age >= 18"})

          # Identical to the binding-form Comparison test above — the empty-binding dynamic runs the same
          # SQL: baseline keeps ages strictly over 18, the `>=` mutant additionally admits the age-18 rows.
          assert baseline == [2, 5, 6]
          assert mutant == [1, 2, 4, 5, 6]
          assert mutant -- baseline == [1, 4]
        end

        test "the same fires in a bare-queryable `from` keyword clause (empty-binding dynamic)" do
          # The `from`-keyword twin: a bare schema source (`from(User, …)`, no `u in User`) with an `as:`
          # and a named-binding `where:`. The host weaves `dynamic([], as(:user).age >= 18)` into the
          # keyword clause — proving that path is live too, not just the standalone/pipe form.
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(User, as: :user, where: as(:user).age > 18, select: as(:user).id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"as(:user).age > 18", "as(:user).age >= 18"})

          assert baseline == [2, 5, 6]
          assert mutant == [1, 2, 4, 5, 6]
          assert mutant -- baseline == [1, 4]
        end

        test "the same fires in a piped `from` (bare source, empty-binding dynamic)" do
          # The pipe twin of the bare-queryable `from`: `User |> from(as: :user, where: …)`. The
          # source is the `|>` left side, so the host splices into the call's one visible
          # argument (`FromCall` rebuilt at the written arity) — a different rebuild than the
          # two-argument direct form, so its weave needs its own liveness proof: an inert splice
          # that recorded a perfect Site but bound the baseline on every branch would pass every
          # unit test. The bound bump rides the same rebuild, so it is observed here too.
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                User
                |> from(
                  as: :user,
                  where: as(:user).age > 18,
                  order_by: as(:user).id,
                  limit: 2,
                  select: as(:user).id
                )
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"as(:user).age > 18", "as(:user).age >= 18"})

          # Baseline: the first two ids strictly over 18 — Bob(2), Eve(5); the `>=` mutant admits
          # Alice(1, age 18) ahead of them, shifting the window.
          assert baseline == [2, 5]
          assert mutant == [1, 2]

          # The pin-only bound bump on the same piped `from` widens the window.
          assert ids(mod, site_id(sites, {"2", "3"})) == [2, 5, 6]
        end
      end

      test "a piped binding source delivers live hosted and whole-call mutants" do
        {mod, sites} =
          build("""
          defmodule Q do
            import Ecto.Query
            def q do
              (u in MyApp.User)
              |> from(where: u.age > 18, order_by: u.id, limit: 2, select: u.id)
            end
          end
          """)

        assert observe_ids(mod, sites, {"u.age > 18", "u.age >= 18"}) == {[2, 5], [1, 2]}
        assert observe_ids(mod, sites, {"2", "3"}) == {[2, 5], [2, 5, 6]}
        assert observe_ids(mod, sites, {"u.age > 18", ""}) == {[2, 5], [1, 2]}
        assert observe_ids(mod, sites, {"2", ""}) == {[2, 5], [2, 5, 6]}
      end

      test "an upstream condition stays live through a computed from source in either spelling" do
        for body <- [
              "MyApp.User |> where([u], u.age > 18) |> from(select: [:id])",
              "from(MyApp.User |> where([u], u.age > 18), select: [:id])"
            ] do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              def q, do: #{body}
            end
            """)

          {baseline, mutant} = observe_rows(mod, sites, {"u.age > 18", "u.age >= 18"})
          assert Enum.sort(Enum.map(baseline, & &1.id)) == [2, 5, 6]
          assert Enum.sort(Enum.map(mutant, & &1.id)) == [1, 2, 4, 5, 6]
        end
      end

      describe "Comparison — free-standing `dynamic` (whole-call in-place delivery)" do
        # The build-site path (`Mutare.Ecto.Dynamic`): the condition lives in a *free-standing*
        # `dynamic/2` spliced later with `where(q, ^d)`. Unlike every family above, the mutant is not
        # woven into a query clause — the whole `dynamic(...)` call is swapped by core's ordinary
        # in-place selector (the Site is reported at the comparison, so that is the diff the mutant
        # resolves by), so this proves that delivery builds a *live* `DynamicExpr` (an inert
        # rewrite would hand back the baseline set) and that the splice site composes it unchanged.
        test "the >= mutant of a prebuilt dynamic admits the boundary rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                d = dynamic([u], u.age > 18)
                from(u in User, where: ^d, select: u.id)
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"u.age > 18", "u.age >= 18"})

          # Same data as the hosted `>`↔`>=` test above: the `>=` mutant admits the age-18 rows.
          assert baseline == [2, 5, 6]
          assert mutant == [1, 2, 4, 5, 6]
          assert mutant -- baseline == [1, 4]
        end
      end

      describe "Comparison — `==` ↔ `!=` (dynamic-injected)" do
        # The equality arm of the same family: `u.role == "admin"` ↔ `u.role != "admin"`. Every row has a
        # non-null `role`, so the two predicates are exact complements — an inert injection would hand back
        # the baseline admins instead of their complement, and this fails.
        test "flipping equality to inequality returns the complementary roles" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.role == "admin", select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~s(u.role == "admin"), ~s(u.role != "admin")})

          # role == "admin": Alice, Eve.
          assert baseline == [1, 5]
          # Its complement — everyone who isn't an admin.
          assert mutant == [2, 3, 4, 6]
        end
      end

      describe "FragmentLiteral — `18` → `19` (dynamic-injected)" do
        # The in-fragment integer literal is the catalog's own (core never sees it). Bumping `18`→`19`
        # must drop the age-19 row — proving the literal the SQL engine compared against actually moved.
        test "raising the literal past 19 drops the age-19 row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age > 18, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"18", "19"})

          assert baseline == [2, 5, 6]
          # `> 19` excludes Frank (age 19); Bob(25)/Eve(40) remain.
          assert mutant == [2, 5]
          assert baseline -- mutant == [6]
        end
      end

      describe "FragmentLiteral — `18` → `17` / `0` (dynamic-injected)" do
        # The catalog emits the literal's *other* boundary values too — `n-1` and the `0` sentinel, not
        # only `n+1` — so the family isn't proven live by the `>19` case alone. `> 17` lowers the bar onto
        # the age-18 rows; `> 0` drops it below the whole table. Each is a different literal the engine
        # must actually have compared against.
        test "lowering the literal admits the boundary rows; the 0 sentinel admits the whole table" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age > 18, select: u.id)
            end
            """)

          assert ids(mod, 0) == [2, 5, 6]

          # `> 17` keeps everyone over 17 — the age-18 rows (Alice, Dave) join Bob/Eve/Frank; Carol (17)
          # still sits on the boundary, excluded.
          assert ids(mod, site_id(sites, {"18", "17"})) == [1, 2, 4, 5, 6]
          # `> 0` is below every age in the table — all six rows.
          assert ids(mod, site_id(sites, {"18", "0"})) == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "FragmentLiteral — inside a tuple comparison (dynamic-injected)" do
        # Ecto compares `{p.views, p.id} > {10, 1}` as one unit — SQL's row-value comparison,
        # `(views, id) > (10, 1)` — so a literal element is data the engine compares against, mutated
        # like any in-fragment literal. The probe is the *second* element: `{10, 1}` → `{10, 0}`
        # admits P1 `(10, 1)`, which the baseline excludes on the tie-break — the one row the second
        # element decides, so its admission is what proves the literal inside the tuple moved.
        test "moving the tuple's second element admits the row it tie-breaks" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Post
              def q, do: from(p in Post, where: {p.views, p.id} > {10, 1}, select: p.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"1", "0"})

          # Only P2 `(20, 2)` clears `(10, 1)`; P1 `(10, 1)` ties, P3 `(5, 3)` falls short.
          assert baseline == [2]
          # `(10, 1) > (10, 0)` — P1 joins.
          assert mutant == [1, 2]
        end
      end

      describe "NullPredicate — `is_nil` ↔ `not is_nil` (dynamic-injected)" do
        # The uniquely-SQL family: `IS NULL` flips to `IS NOT NULL`. The result sets are
        # complements, so an inert injection (returning the baseline) is impossible to miss.
        test "flipping is_nil selects exactly the non-null rows instead" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: is_nil(u.score), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"is_nil(u.score)", "not is_nil(u.score)"})

          # Null score: Bob, Dave.
          assert baseline == [2, 4]
          # Its complement — everyone with a score.
          assert mutant == [1, 3, 5, 6]
        end
      end

      describe "Connective — `and` ↔ `or` (dynamic-injected)" do
        # `active AND age>18` → `active OR age>18`. Under SQL's three-valued logic this is a real,
        # killable change; the broadened `or` admits the active-but-not-adult row.
        test "widening the connective to OR admits the active under-19 row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.active and u.age > 18, select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"u.active and u.age > 18", "u.active or u.age > 18"})

          # active AND age>18: Bob, Eve, Frank.
          assert baseline == [2, 5, 6]
          # active OR age>18 additionally admits Alice (active, age 18).
          assert mutant == [1, 2, 5, 6]
          assert mutant -- baseline == [1]
        end
      end

      describe "Membership — `in` ↔ `not in` (dynamic-injected)" do
        # `x in ^list` ↔ `x not in ^list`: portable polarity. The pinned list (`^[...]`) is left intact
        # — only the predicate's polarity flips — so the result sets are complements.
        test "flipping membership polarity returns the complementary roles" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.role in ^["admin", "mod"], select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {~s(u.role in ^["admin", "mod"]), ~s(u.role not in ^["admin", "mod"])}
            )

          # role ∈ {admin, mod}: Alice, Carol, Eve.
          assert baseline == [1, 3, 5]
          # The complement: the plain users.
          assert mutant == [2, 4, 6]
        end
      end

      describe "Membership — drop a written in-list element (dynamic-injected)" do
        # A *written* list drops one member per mutant — shrinking the set the engine matches against.
        # The fixture writes the list with pinned elements (`[^admin, ^mod]`): the drop is a mutation
        # of the written list either way, and pinned elements are what actually *runs* on SQLite —
        # a fully-literal list (`in ["admin", "mod"]`) fails to dump on this adapter even unmutated
        # (no array type), so the literal-list form is exercised at the catalog/compile level instead.
        test "dropping one member keeps only the other member's rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                admin = "admin"
                mod = "mod"
                from(u in User, where: u.role in [^admin, ^mod], select: u.id)
              end
            end
            """)

          {baseline, dropped} =
            observe_ids(mod, sites, {~s(u.role in [^admin, ^mod]), ~s(u.role in [^admin])})

          # role ∈ {admin, mod}: Alice, Carol, Eve.
          assert baseline == [1, 3, 5]
          # Without ^mod, Carol drops out.
          assert dropped == [1, 5]
        end

        test "a duplicated member drops every occurrence at once — the shrink is live" do
          # `IN` is set membership: dropping only one `^@admin` would leave the set, and the
          # rows, unchanged. The one drop of `admin` removes both occurrences, so only Carol
          # (`mod`) remains. (A module attribute is data; a bare variable could hold a
          # `dynamic`, whose occurrences Ecto expands apart, so each would drop alone.)
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              @admin "admin"

              def q do
                mod = "mod"
                from(u in User, where: u.role in [^@admin, ^@admin, ^mod], select: u.id)
              end
            end
            """)

          {baseline, dropped} =
            observe_ids(
              mod,
              sites,
              {~s(u.role in [^@admin, ^@admin, ^mod]), ~s(u.role in [^mod])}
            )

          assert baseline == [1, 3, 5]
          assert dropped == [3]
        end
      end

      describe "Membership — `exists` ↔ `not exists` (dynamic-injected)" do
        # The subquery cousin of the `in` polarity flip, correlated via `parent_as`: the baseline keeps
        # users who have at least one post; the mutant keeps exactly the complement. If the injected
        # `dynamic(not exists(...))` were inert, the mutant would return the baseline set.
        test "flipping exists returns the users without posts instead" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}

              def q do
                from u in User,
                  as: :user,
                  where: exists(from(p in Post, where: parent_as(:user).id == p.user_id)),
                  select: u.id
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/\Aexists\(from/, ~r/\Anot exists\(from/})

          # Users with a post: Alice (P1), Bob (P2). P3's user_id (99) matches nobody.
          assert baseline == [1, 2]
          # The complement: everyone else.
          assert mutant == [3, 4, 5, 6]
        end
      end

      describe "Subquery interior — an inner `where` mutation is woven and live" do
        # The inner condition of a correlated `exists` subquery is mutated in place and delivered through
        # the same host weave as the polarity flip. `p.views > 10` vs `>= 10` differ only on the boundary
        # post (P1, views == 10, user 1): the `>` baseline excludes user 1 (their only post sits exactly on
        # the bound), the `>=` mutant admits them. If the injected inner mutant were inert, both would agree.
        test "flipping the subquery's inner comparison changes which users the exists keeps" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}

              def q do
                from u in User,
                  as: :user,
                  where:
                    exists(
                      from(p in Post,
                        where: parent_as(:user).id == p.user_id and p.views > 10
                      )
                    ),
                  select: u.id
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {~r/p\.views > 10/, ~r/p\.views >= 10/})

          # Baseline: only Bob (user 2 — P2, views 20 > 10). User 1's only post (P1) sits on the bound.
          assert baseline == [2]
          # The `>=` mutant additionally admits user 1 (P1's views == 10, the bound).
          assert mutant == [1, 2]
        end
      end

      describe "Membership — `like` ↔ `ilike` (dialect-only, Postgres)" do
        # `like` is case-sensitive, `ilike` case-insensitive — a Postgres-only swap gated by
        # `dialects: [:postgres]`. `like(u.name, "a%")` (lowercase pattern) matches no name (all are
        # capitalized), while the `ilike` mutant matches Alice — a clean complement that proves the
        # swap live. SQLite can't run ILIKE and never offers the swap, so this is guarded off there.
        test "flipping like to ilike matches the capitalized name the case-sensitive form missed" do
          if H.postgres?(@repo) do
            {mod, sites} =
              H.compile(
                """
                defmodule Q do
                  import Ecto.Query
                  alias MyApp.User
                  def q, do: from(u in User, where: like(u.name, "a%"), select: u.id)
                end
                """,
                repo: @repo,
                mutators: [{Mutare.Ecto, repo: @repo, dialects: [:postgres]}]
              )

            {baseline, mutant} =
              observe_ids(mod, sites, {~s|like(u.name, "a%")|, ~s|ilike(u.name, "a%")|})

            # Case-sensitive `like` against a lowercase pattern: no capitalized name matches.
            assert baseline == []
            # Case-insensitive `ilike` admits Alice.
            assert mutant == [1]
          end
        end
      end

      describe "Arithmetic — `+` ↔ `-` (dynamic-injected)" do
        # `u.age + u.score > 100` vs `u.age - u.score > 100` differ on any row whose score is nonzero;
        # the NULL-score rows (Bob, Dave) drop out of both — the swap changes the computed value, never
        # a row's NULL-ness. If the injected dynamic were inert, the mutant would return the baseline.
        test "flipping the sum to a difference drops the row the score lifted over the bound" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age + u.score > 100, select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"u.age + u.score", "u.age - u.score"})

          # Baseline: only Alice clears 100 (18 + 100 = 118); Carol 67, Eve 40 (score 0 — the additive
          # identity: she is unmoved by the swap), Frank 89.
          assert baseline == [1]
          # `-`: Alice falls to -82 — nothing clears 100.
          assert mutant == []
        end
      end

      describe "Arithmetic — `*` ↔ `/` (dynamic-injected)" do
        # `u.age * 2 > 40` vs `u.age / 2 > 40`: the division mutant runs the *database's* `/` —
        # SQLite's integer division truncates — so the bar effectively moves from age > 20 to age > 80.
        test "flipping the product to a quotient raises the effective bound past every row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age * 2 > 40, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age * 2", "u.age / 2"})

          # Baseline: ages over 20 — Bob (25), Eve (40).
          assert baseline == [2, 5]
          # `/ 2 > 40` needs age > 80 — no row qualifies.
          assert mutant == []
        end
      end

      describe "Temporal — `ago` ↔ `from_now` (dynamic-injected)" do
        # `joined_at > ago(1, "day")` keeps the row seeded a minute ago (Frank); the flip re-asks the
        # comparison against tomorrow's instant, which nothing clears. Only a row *between* the two
        # instants distinguishes them — exactly what Frank is seeded to be.
        test "flipping the time direction empties the recent-rows window" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.joined_at > ago(1, "day"), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {"ago(1, \"day\")", "from_now(1, \"day\")"}
            )

          # Frank joined a minute ago; everyone else ten days back.
          assert baseline == [6]
          # Nothing is newer than tomorrow.
          assert mutant == []
        end
      end

      describe "Coalesce — drop the NULL fallback in a `where` (dynamic-injected)" do
        # `coalesce(u.score, 100) > 60` admits the NULL-score rows through the default; the drop
        # (`u.score > 60`) excludes them (NULL compares unknown). The difference is exactly the rows
        # the default exists for — if the injected dynamic were inert, the mutant would keep them.
        test "without the default the NULL-score rows fall out" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: coalesce(u.score, 100) > 60, select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"coalesce(u.score, 100)", "u.score"})

          # Alice (100), Bob (NULL → 100), Dave (NULL → 100), Frank (70); Carol 50 / Eve 0 miss.
          assert baseline == [1, 2, 4, 6]
          # Dropping the default excludes the NULL scores: Alice and Frank remain.
          assert mutant == [1, 6]
        end
      end

      describe "Coalesce — drop the fallback beneath `is_nil` (dynamic-injected)" do
        # `is_nil(coalesce(u.score, u.rating))` holds only where *both* columns are NULL; the drop
        # (`is_nil(u.score)`) holds wherever `score` alone is — the rows the fallback would have
        # covered. Bob (NULL score, rating 3.0) is the difference: a coalesce under `is_nil` is
        # constantly false only for a non-NULL *literal* default, not for a nullable column.
        test "without the fallback the NULL-score-but-rated row joins the result" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: is_nil(coalesce(u.score, u.rating)), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"coalesce(u.score, u.rating)", "u.score"})

          # Only Dave has both a NULL score and a NULL rating.
          assert baseline == [4]
          # Dropping the fallback: every NULL score — Bob (rated 3.0) joins Dave.
          assert mutant == [2, 4]
        end
      end

      describe "Beneath `is_nil` — a mutant whose NULL-ness is not known is live (dynamic-injected)" do
        # `is_nil` observes only whether its argument is NULL, and the catalog prunes a mutant
        # there only when it is *known* to be NULL on the original's rows (`Mutare.Ecto.Fragment`,
        # "What `is_nil` observes"). These three are the unknowns — each moves the row set.

        # An opaque fragment: `NULLIF(score, 0)` reads a zero score as NULL, `NULLIF(score, 1)`
        # does not — the literal is data, not a NULL-ness-preserving value bump.
        test "a literal inside a fragment decides which rows read as NULL" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q,
                do:
                  from(u in User,
                    where: is_nil(fragment("NULLIF(?, ?)", u.score, 0)),
                    select: u.id
                  )
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {"0", "1"}
            )

          # The NULL scores (Bob, Dave) plus the zero one (Eve).
          assert baseline == [2, 4, 5]
          # No score is 1, so only the genuinely NULL ones remain.
          assert mutant == [2, 4]
        end

        # A connective has no NULL rule: it is three-valued. `true and NULL` is NULL (Bob) where
        # `true or NULL` is true, and `false or NULL` is NULL (Dave) where `false and NULL` is
        # false.
        test "`and` → `or` changes the rows the predicate keeps" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: is_nil(u.active and u.score > 50), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {"u.active and u.score > 50", "u.active or u.score > 50"}
            )

          # Bob: active with a NULL score.
          assert baseline == [2]
          # Dave: inactive with a NULL score.
          assert 4 in mutant
        end

        # A pin: ordinary Elixir, sub-contracted to core. With the floor unconfigured, `||` binds
        # the `0` fallback (the coalesce is never NULL) and core's `&&` binds `nil` — the
        # parameter itself turns NULL, and so does the coalesce on every NULL-score row.
        test "a core mutant of a pin interior changes the parameter's nil-ness" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User

                def q do
                  from(u in User,
                    where:
                      is_nil(
                        coalesce(
                          u.score,
                          type(^(Application.get_env(:mutare_ecto, :semantic_floor) || 0), :integer)
                        )
                      ),
                    select: u.id
                  )
                end
              end
              """,
              mutators: [:logical, {Mutare.Ecto, repo: @repo}]
            )

          {baseline, mutant} = observe_ids(mod, sites, {~r/\|\| 0$/, ~r/&& 0$/})

          assert baseline == []
          assert mutant == [2, 4]
        end
      end

      describe "Coalesce — drop the fallback in a `select` (whole-`from`)" do
        # The in-place twin: a `select` coalesce is rewritten as a whole-`from` mutant
        # (`Mutare.Ecto.Scalar` via `Mutare.Ecto.Query`), so the selected value itself goes NULL.
        test "the selected default becomes NULL for the NULL-score row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.id == 2, select: coalesce(u.score, 0))
            end
            """)

          {baseline, drop} =
            observe_rows(mod, sites, {~r/coalesce\(u\.score, 0\)/, ~r/\Au\.score\z/})

          # Bob's score is NULL, so the baseline selects the default…
          assert baseline == [0]
          # …and the drop selects the raw NULL.
          assert drop == [nil]
        end
      end

      describe "binding-reorder — swap two author-written binding refs (in place)" do
        # The reorder swaps the **author-written** positional list in place — a `where([a, b], …)` whose
        # `[a, b]` the author could have transposed becomes `where([b, a], …)`, leaving the condition body
        # exactly as written. Over an asymmetric posts self-join this selects different pairs, proving the
        # swapped list is wired to the right rows. (A *synthesized* list — `from a in Post, join: b in
        # Post` with no written `[a, b]` — is deliberately not reordered.)
        test "swapping the two bindings reverses which self-join pairs match" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Post
              def q do
                from(a in Post, join: b in Post, on: a.id < b.id, select: {a.id, b.id})
                |> where([a, b], a.views > b.views)
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/where\(\[a, b\]/, ~r/where\(\[b, a\]/})

          # [a, b] with a.views>b.views over a.id<b.id pairs: (1,3) 10>5, (2,3) 20>5.
          assert baseline == [{1, 3}, {2, 3}]
          # Swapped to [b, a] (a now binds the join side, b the source): only (1,2) 20>10.
          assert mutant == [{1, 2}]
        end
      end

      describe "Anonymous join slots — an unnamed join still occupies a binding position" do
        # A join written without `x in` (`cross_join: "audit"`) is bound anonymously, and Ecto still
        # counts it. The woven `dynamic` re-declares it as `_` (`Mutare.Ecto.Host.Bindings`); when
        # it was left out instead, `c` resolved one position off — onto `"audit"` — in **every**
        # branch of the hosted selector, the original condition's included. `"audit"` and
        # `"comments"` share their column names (`MyApp.Seed`), so that was never a SQL error: the
        # instrumented query ran and returned the wrong rows. These fixtures therefore pin the
        # **baseline** as hard as the mutant. The same three placements run over a literal source
        # (slots counted from the front, so the join *before* `c` displaces it) and over a composed
        # one whose hidden join forces the `...` anchor (slots counted from the tail, so the join
        # *after* `c` does) — every one of the six reads `comments` exactly as the untouched query
        # does: comment 1 alone clears `score > 10`, and the `>=` mutant adds comment 2, on the bound.
        # Read through `audit` instead, the lone audit row (score 50) would pass every joined row.
        @anonymous_join_placements [
          {"before the named join",
           ~s(cross_join: "audit", join: c in "comments", on: c.post_id == p.id)},
          {"between two named joins",
           ~s(left_join: u in "users", on: u.id == p.user_id, cross_join: "audit", ) <>
             ~s(join: c in "comments", on: c.post_id == p.id)},
          {"after the named join",
           ~s(join: c in "comments", on: c.post_id == p.id, cross_join: "audit")}
        ]

        defp assert_anonymous_join_slots(source) do
          for {placement, joins} <- @anonymous_join_placements do
            {mod, sites} =
              build("""
              defmodule Q do
                import Ecto.Query
                def base, do: from(p in "posts", left_join: u in "users", on: u.id == p.user_id)
                def q, do: from(p in #{source}, #{joins}, where: c.score > 10, select: c.id)
              end
              """)

            {baseline, mutant} = observe_ids(mod, sites, {"c.score > 10", "c.score >= 10"})

            assert baseline == [1], "baseline read the wrong binding, unnamed join #{placement}"
            assert mutant == [1, 2], "mutant read the wrong binding, unnamed join #{placement}"

            # The hosted `on:` names `c` too. Its `!=` mutant pairs each post with the *other*
            # posts' comments — and comment 1, the only one over the bound, belongs to neither of
            # two posts (every placement keeps all three: the `users` join is a LEFT join).
            {^baseline, flipped} =
              observe_ids(mod, sites, {"c.post_id == p.id", "c.post_id != p.id"})

            assert flipped == [1, 1], "`on:` read the wrong binding, unnamed join #{placement}"
          end
        end

        test "a literal source: the slot is counted from the front (`[p, _, c]`)" do
          assert_anonymous_join_slots(~s("posts"))
        end

        test "a composed source: the slot is counted from the tail (`[p, ..., c, _]`)" do
          assert_anonymous_join_slots("base()")
        end

        # The standalone `join/4,5` twin. The author's own `[..., c]` names the query's last
        # binding *before* the join, but the hosted `on:` is resolved with the unnamed join in
        # place — as the last binding. The woven list declares that slot (`[..., c, _]`), so `c`
        # still reads `comments`; re-declaring `[..., c]` alone would read the audit row's score
        # (50) and pass every comment.
        test "a standalone unnamed join: a written `[..., c]` still names the binding before it" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              def base, do: from(p in "posts", join: c in "comments", on: c.post_id == p.id)

              def q do
                base()
                |> join(:inner, [..., c], "audit", on: c.score > 10)
                |> select([p, c], c.id)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"c.score > 10", "c.score >= 10"})

          assert baseline == [1]
          assert mutant == [1, 2]
        end
      end

      describe "filter-drop — remove a `where` clause (whole-`from`)" do
        # "Is this filter tested?" Dropping the whole `where: u.age > 18` clause widens the result to the
        # entire table. The drop is now reported (as a deletion) at the condition itself, so it's the
        # lone site whose mutated half is empty — located with the same one-and-only-one `site_by`
        # guard, so a sibling comparison/boundary mutant of the same condition can't be mistaken for it.
        test "dropping the where clause returns the whole table" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age > 18, select: u.id)
            end
            """)

          # Baseline: ages strictly over 18 — Bob(25), Eve(40), Frank(19).
          assert ids(mod, 0) == [2, 5, 6]

          drop =
            site_by(
              sites,
              "filter-drop",
              &(&1.original_code =~ "u.age > 18" and &1.mutated_code == "")
            )

          # With the filter gone, every row survives.
          assert ids(mod, drop.id) == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "clause-drop — remove a piped `where` stage (standalone/pipe)" do
        # The pipe-form twin of filter-drop (`Mutare.Ecto.ClauseDrop`): `q |> where([u], u.age > 18)`
        # becomes `q`. Proves the stage drop is **live** — the dropped `where` actually stops
        # filtering at the engine, not just in the recorded Site. The mutant is the pipe without
        # the stage, so locate it by the stage's absence (`H.stage_drop/1`).
        test "dropping a piped where stage returns the whole table" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, select: u.id) |> where([u], u.age > 18)
            end
            """)

          {baseline, dropped} = observe_ids(mod, sites, H.stage_drop(~r/where\(/))

          # Baseline: ages strictly over 18 — Bob(25), Eve(40), Frank(19).
          assert baseline == [2, 5, 6]
          # With the filter stage dropped, every row survives.
          assert dropped == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "Ordering — `asc` ↔ `desc` (whole-`from`)" do
        # A pinned-keyword direction flip. With `limit: 1` the top row flips from youngest to oldest —
        # observable proof the mutated `order_by` reached the engine.
        test "flipping the sort direction changes which row sorts to the top" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, order_by: [asc: u.age], limit: 1, select: u.id)
            end
            """)

          {baseline, flipped} = observe_rows(mod, sites, {~r/asc: u.age/, ~r/desc: u.age/})

          # Ascending, the youngest (Carol, 17) tops; descending, the oldest (Eve, 40).
          assert baseline == [3]
          assert flipped == [5]
        end
      end

      describe "OrderingNulls — `asc_nulls_first` ↔ `asc_nulls_last` (whole-`from`)" do
        # The equivalence-sensitive NULLs-placement axis, live against real NULL rows (SQLite has
        # supported NULLS FIRST/LAST since 3.30). Bob and Dave carry NULL scores; the flip moves
        # exactly them across the ordering while the non-NULL order is untouched. Their order
        # *within* the NULL group is engine-unspecified, so the test pins the group's position and
        # membership, never the intra-group order.
        test "the nulls_last mutant moves the NULL-score rows from the front to the back" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, order_by: [asc_nulls_first: u.score], select: u.id)
            end
            """)

          {baseline, mutant} = observe_rows(mod, sites, {~r/asc_nulls_first/, ~r/asc_nulls_last/})

          # Baseline: the NULL scores (Bob 2, Dave 4) lead, then 0 (Eve), 50 (Carol), 70 (Frank), 100 (Alice).
          assert baseline |> Enum.take(2) |> Enum.sort() == [2, 4]
          assert Enum.drop(baseline, 2) == [5, 3, 6, 1]

          # Mutant: same non-NULL ascent, the NULL rows now trail.
          assert Enum.take(mutant, 4) == [5, 3, 6, 1]
          assert mutant |> Enum.drop(4) |> Enum.sort() == [2, 4]
        end
      end

      describe "OrderingNulls — the engine-default equivalence behind the bare-direction rule" do
        # `Mutare.Ecto.Ordering` gives a bare `asc`/`desc` **no** nulls-placement mutant. The
        # author-intent half of that rule lives in the module doc; this fixture pins the *engine*
        # half, per engine: a bare direction already places NULLs exactly where one of the two
        # qualified forms does — Postgres sorts NULL as if larger than every non-null value (bare
        # `asc` ≡ `asc_nulls_last`, bare `desc` ≡ `desc_nulls_first`), SQLite as smaller (the
        # mirror image) — so a bare→qualified mutant would be provably unkillable in the default
        # direction, and *which direction that is* flips across engines (MySQL can't express the
        # qualifier at all: MyXQL raises). No Mutare machinery here, deliberately: the claim under
        # guard is the engines' own defaults, which the catalog's suppression rests on — if an
        # engine or the seeded data ever drifts, this fails before the docs go stale.
        test "a bare direction sorts NULLs exactly where the engine-default qualification does" do
          for {bare, default, non_default} <- H.default_null_placements(@repo) do
            # The two explicit placements genuinely differ here (so coinciding with one of them
            # is informative, and the flip the catalog DOES emit is live on this data)...
            assert order_shape(default) != order_shape(non_default)

            # ...and the bare direction coincides with exactly the engine-default one.
            assert order_shape(bare) == order_shape(default)
            assert order_shape(bare) != order_shape(non_default)
          end
        end
      end

      # The users ordered by score under `direction` (a runtime-interpolated direction atom), as a
      # comparable shape: the NULL-score rows (Bob 2, Dave 4) collapse to a `:null` marker because
      # their order *within* the NULL block is engine-unspecified — two behaviourally equivalent
      # queries may still tie-break the block differently.
      defp order_shape(direction) do
        import Ecto.Query

        @repo.all(from(u in MyApp.User, order_by: [{^direction, u.score}], select: u.id))
        |> Enum.map(fn id -> if id in [2, 4], do: :null, else: id end)
      end

      # The non-NULL-score user ids of `{id, rank}` rows, in rank order — the window-ordering
      # coalesce-drop fixture's stable half (the NULL rows tie, so only their rank *set* is
      # asserted).
      defp non_null_by_rank(rows) do
        for {id, _rank} <- Enum.sort_by(rows, &elem(&1, 1)), id not in [2, 4], do: id
      end

      describe "Bound — drop (whole-`from`) / bump (pin-only weave) of `limit`" do
        test "dropping the limit returns the whole table; +1 widens the window by one row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, limit: 2, order_by: [asc: u.id], select: u.id)
            end
            """)

          assert ids(mod, 0) == [1, 2]

          # The bump is woven pin-only (`limit: ^(case …)`), so its recorded diff is the bare
          # integer pair — the only site whose original is exactly "2".
          bump = site_id(sites, {"2", "3"})

          assert ids(mod, bump) == [1, 2, 3]

          # The −1 bump is a distinct live branch of the same weave, under its own id.
          assert ids(mod, site_id(sites, {"2", "1"})) == [1]

          # The drop is now reported (as a deletion) at the bound value, so it's the lone site whose
          # original is exactly "2" and whose mutated half is empty — distinct from the ±1 bumps of the
          # same value. `site_by` gives this the same one-and-only-one guard as `site_id`.
          drop =
            site_by(
              sites,
              "limit-drop",
              &(&1.original_code == "2" and &1.mutated_code == "")
            )

          assert ids(mod, drop.id) == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "Bound — drop (whole-`from`) / bump (pin-only weave) of `offset`" do
        # `offset` is the other half of the Bound family (`@bound_keys ~w(limit offset)a`): it slides the
        # window's start rather than its size. SQLite only honours `OFFSET` alongside a `LIMIT`, so the
        # fixture carries a wide `limit: 10` that never clips the six rows — every observable shift is the
        # `offset` mutation's doing.
        test "bumping the offset slides the window; dropping it returns from the top" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, order_by: [asc: u.id], limit: 10, offset: 2, select: u.id)
            end
            """)

          # offset 2: skip Alice/Bob, keep the rest.
          assert ids(mod, 0) == [3, 4, 5, 6]

          # offset 3 skips one more from the top. The bump's pin-only diff is the bare integer pair;
          # "2" is unambiguous here (the limit's bumps anchor on "10").
          bump = site_id(sites, {"2", "3"})

          assert ids(mod, bump) == [4, 5, 6]

          # The drop is now reported (as a deletion) at the bound value: the lone site whose original is
          # exactly "2" (the offset — the limit's bumps/drop anchor on "10") and whose mutated half is
          # empty, distinct from the offset's own ±1 bumps. Same one-and-only-one `site_by` guard as the
          # limit-drop case.
          drop =
            site_by(
              sites,
              "offset-drop",
              &(&1.original_code == "2" and &1.mutated_code == "")
            )

          assert ids(mod, drop.id) == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "Bound — bump of a standalone/pipe stage (pin-only weave)" do
        # The pipe form splices through a different transform than the from-keyword form
        # (`Target.bound_argument` / `QueryCall.replace_arg`, not the clause-list replacement), so
        # its weave needs its own liveness proof: an inert splice — one that recorded a perfect Site
        # but bound the baseline integer on every branch — would pass every unit test.
        test "bumping a piped limit widens the window against the engine" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: User |> order_by(asc: :id) |> limit(2) |> select([u], u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"2", "3"})

          assert baseline == [1, 2]
          assert mutant == [1, 2, 3]

          # Both branches of the woven selector are live, each under its own id.
          assert ids(mod, site_id(sites, {"2", "1"})) == [1]
        end
      end

      describe "JoinType — left → inner (whole-`from`, narrowing)" do
        # Cardinality change: a LEFT join keeps the orphan post (user_id 99 matches no user); the INNER
        # mutant drops it. This is the direction the plugin actually offers — see `Mutare.Ecto.Query`'s
        # moduledoc for why the reverse (widening inner to left) is deliberately not: a strong,
        # killable mutation that must hit the DB to show.
        test "the inner-join mutant drops the orphan row the left join keeps" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                from p in Post, left_join: u in User, on: u.id == p.user_id, select: p.id
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/left_join:/, ~r/inner_join:/})

          # Left join: the matched posts plus the orphan P3 (user_id 99).
          assert baseline == [1, 2, 3]
          # Inner join narrows away the orphan.
          assert mutant == [1, 2]
        end
      end

      describe "JoinType — full → left (whole-`from`, narrowing, portable)" do
        # `full_join`→`left_join` needs no dialect gate. LEFT keeps the orphan post
        # (user_id 99) but drops the four post-less users FULL preserves on the right.
        test "the left-join mutant drops the post-less users the full join keeps" do
          # Runtime-guarded rather than tag-skipped: the CI matrix pins the adapter (and its bundled
          # SQLite) per Ecto line, and a SQLite below 3.39 rejects FULL JOIN at query time — which
          # would be an engine limitation, not a delivery failure. Postgres always supports it.
          if H.full_join_supported?(@repo) do
            {mod, sites} =
              build("""
              defmodule Q do
                import Ecto.Query
                alias MyApp.{Post, User}
                def q do
                  from p in Post, full_join: u in User, on: u.id == p.user_id, select: {p.id, u.id}
                end
              end
              """)

            {baseline, mutant} =
              observe_ids(mod, sites, {~r/full_join:/, ~r/left_join:/})

            # Full join: the matched pairs, the orphan post (P3 → no user), and the four post-less users.
            assert baseline == [{1, 1}, {2, 2}, {3, nil}, {nil, 3}, {nil, 4}, {nil, 5}, {nil, 6}]
            # Left join narrows away the post-less users, keeping only the left-preserved rows.
            assert mutant == [{1, 1}, {2, 2}, {3, nil}]
          end
        end
      end

      describe "JoinType — right → inner (whole-`from`, narrowing)" do
        # The mirror of left → inner: a RIGHT join keeps the four post-less users, and the INNER
        # mutant drops them. The author wrote the RIGHT join, so the mutant needs no dialect;
        # the guard is for the baseline, which a SQLite below 3.39 (the release that brought
        # both RIGHT and FULL JOIN) cannot run.
        test "the inner-join mutant drops the unmatched rows the right join keeps" do
          if H.full_join_supported?(@repo) do
            {mod, sites} =
              build("""
              defmodule Q do
                import Ecto.Query
                alias MyApp.{Post, User}
                def q do
                  from p in Post, right_join: u in User, on: u.id == p.user_id, select: {p.id, u.id}
                end
              end
              """)

            {baseline, mutant} =
              observe_ids(mod, sites, {~r/right_join:/, ~r/inner_join:/})

            assert baseline == [{1, 1}, {2, 2}, {nil, 3}, {nil, 4}, {nil, 5}, {nil, 6}]
            assert mutant == [{1, 1}, {2, 2}]
          end
        end
      end

      describe "JoinType — left → right (dialect-only, Postgres/MySQL)" do
        # `dialects: [:postgres]` enables the swap; the runtime guard chooses the engine.
        # LEFT preserves the posts (including orphan P3); RIGHT preserves the users
        # (including the four post-less users, dropping the orphan post).
        test "the right-join mutant preserves the users instead of the posts" do
          if H.postgres?(@repo) do
            {mod, sites} =
              H.compile(
                """
                defmodule Q do
                  import Ecto.Query
                  alias MyApp.{Post, User}
                  def q do
                    from p in Post, left_join: u in User, on: u.id == p.user_id, select: {p.id, u.id}
                  end
                end
                """,
                repo: @repo,
                mutators: [
                  {Mutare.Ecto, repo: @repo, families: [:join_type], dialects: [:postgres]}
                ]
              )

            {baseline, mutant} =
              observe_ids(mod, sites, {~r/left_join:/, ~r/right_join:/})

            # Left join: the matched pairs plus the orphan post P3 (user_id 99 → no user).
            assert baseline == [{1, 1}, {2, 2}, {3, nil}]
            # Right join preserves the users: the matched pairs plus the four post-less users, and
            # the orphan post is dropped (its side is no longer preserved).
            assert mutant == [{1, 1}, {2, 2}, {nil, 3}, {nil, 4}, {nil, 5}, {nil, 6}]
          end
        end
      end

      describe "Combination — `intersect` ↔ `except` (whole-`from` clause key)" do
        # `A INTERSECT B` and `A EXCEPT B` partition the left query's rows (A∩B vs A∖B are disjoint), so
        # the swap flips the result to the *other* side of the partition — impossible to confuse with an
        # inert rewrite. Left: active users {1,2,5,6}; right: adults (age > 18) {2,5,6}.
        test "swapping intersect for except returns the left-only rows instead of the shared ones" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                adults = from(u in User, where: u.age > 18, select: u.id)
                from(u in User, where: u.active, select: u.id, intersect: ^adults)
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/intersect:/, ~r/except:/})

          # active ∩ adults: Bob, Eve, Frank.
          assert baseline == [2, 5, 6]
          # active ∖ adults: only Alice (active but sitting on the age-18 boundary).
          assert mutant == [1]
        end
      end

      describe "Combination — piped `intersect` ↔ `except` (standalone/pipe macro rename)" do
        # The standalone/pipe twin: the swap renames the *macro call itself* (`|> intersect(^adults)` →
        # `|> except(^adults)`), delivered by the in-place selector over the pipe stage — a different
        # rewrite path from the clause-key swap above, so its liveness is proven separately.
        test "renaming the piped intersect to except flips the partition side" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                adults = from(u in User, where: u.age > 18, select: u.id)

                from(u in User, where: u.active, select: u.id)
                |> intersect(^adults)
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~r/intersect\(\^adults\)/, ~r/except\(\^adults\)/})

          assert baseline == [2, 5, 6]
          assert mutant == [1]
        end
      end

      describe "Combination — `intersect_all` ↔ `except_all` (dialect-only, Postgres/MySQL)" do
        # The duplicate-preserving `_all` set-ops SQLite can't execute (covered only at the config
        # layer there). The plugin emits the swap on any dialect, so no `dialects:` gate is needed —
        # only the Postgres runtime guard. With no duplicate ids across the two sides, `INTERSECT
        # ALL`/`EXCEPT ALL` partition exactly like their plain twins: active ∩ adults vs active ∖
        # adults, so the swap flips to the other side of the partition.
        test "swapping intersect_all for except_all returns the left-only rows instead of the shared" do
          if H.postgres?(@repo) do
            {mod, sites} =
              H.compile(
                """
                defmodule Q do
                  import Ecto.Query
                  alias MyApp.User

                  def q do
                    adults = from(u in User, where: u.age > 18, select: u.id)
                    from(u in User, where: u.active, select: u.id, intersect_all: ^adults)
                  end
                end
                """,
                repo: @repo,
                mutators: [{Mutare.Ecto, repo: @repo, families: [:combination]}]
              )

            {baseline, mutant} =
              observe_ids(mod, sites, {~r/intersect_all:/, ~r/except_all:/})

            # active ∩ adults: Bob, Eve, Frank.
            assert baseline == [2, 5, 6]
            # active ∖ adults: only Alice (active but sitting on the age-18 boundary).
            assert mutant == [1]
          end
        end
      end

      describe "Regression — multi-condition join `on:` keeps a green baseline (BUG-multi-condition-join-on)" do
        # The host wraps even the *baseline* branch in `^dynamic`, so hosting an `on:` that isn't its
        # join's whole, top-level on-expression corrupts mutant id 0 itself: Ecto folds a join's
        # multiple/implicit on-conditions into one `and`, and a `^dynamic` operand of that `and` raises
        # ("dynamic expressions can only be interpolated at the top level…") — aborting `mix mutare`
        # before any mutant runs. `assert_compiles` can't catch it (the metamutant compiles fine; the
        # error is at query-build time), so only running the baseline against the DB proves the fix.

        test "two `on:` keys on one join — the baseline builds and runs" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                from u in User,
                  inner_join: p in Post,
                  on: p.user_id == u.id,
                  on: p.published == true,
                  select: u.id
              end
            end
            """)

          # The inner join keeps users with a *published* post: Alice (P1 published); Bob's P2 is not.
          assert ids(mod, 0) == [1]
        end

        test "an `assoc` join with an explicit `on:` — the baseline builds and runs" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                from u in User,
                  inner_join: p in assoc(u, :posts),
                  on: p.published == true,
                  select: u.id
              end
            end
            """)

          # Same result through the assoc join (implicit `p.user_id == u.id`) plus the explicit filter.
          assert ids(mod, 0) == [1]
        end

        test "a standalone `assoc` join with an `on:` — the baseline builds and runs" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                User
                |> join(:inner, [u], p in assoc(u, :posts), on: p.published == true)
                |> select([u], u.id)
              end
            end
            """)

          assert ids(mod, 0) == [1]
        end
      end

      describe "Join `on:` — a hosted condition of a standalone join (keyword-option weave)" do
        # The one splice shape without a liveness proof until now: a standalone/pipe join's sole
        # `on:` option is woven through `Target.keyword_condition` (the selector spliced *inside*
        # the trailing keyword list), a different transform than the from-clause and condition
        # weaves proven above. The nearby assoc-join test observes only the baseline.
        test "the >= mutant of the on-condition admits the boundary post" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}

              def q do
                User
                |> where([u], u.id == 1)
                |> join(:inner, [u], p in Post, on: p.views > 10)
                |> select([u, p], p.id)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"p.views > 10", "p.views >= 10"})

          # Baseline: user 1 joined to the posts with views strictly over 10 — only P2 (20).
          assert baseline == [2]
          # The `>=` mutant admits the boundary post P1 (views 10) into the join.
          assert mutant == [1, 2]
        end

        test "an empty binding list still weaves the on-condition, tail-anchoring the joined binding" do
          # `[]` declares no prior binding, so the woven dynamic re-declares only the joined `p`,
          # anchored to the tail (`dynamic([..., p], …)`). Under a wrong contiguous `[p]` the
          # dynamic's `p` would resolve to position 0 — `users` — and the query would fail on
          # `users.views`; a live boundary flip proves the anchor lands on `posts`.
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}

              def q do
                User
                |> where([u], u.id == 1)
                |> join(:inner, [], p in Post, on: p.views > 10)
                |> select([u, p], p.id)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"p.views > 10", "p.views >= 10"})

          assert baseline == [2]
          assert mutant == [1, 2]
        end
      end

      describe "Aggregate — `sum` ↔ `avg` in `select` (whole-`from`)" do
        test "swapping sum for avg reduces the column to a different number" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, select: sum(u.age))
            end
            """)

          {[sum], [avg]} = observe_rows(mod, sites, {~r/sum\(u\.age\)/, ~r/avg\(u\.age\)/})

          # Σ ages over the six users.
          assert sum == 18 + 25 + 17 + 18 + 40 + 19

          # avg = sum / 6 — a different value, and not the integer sum. `avg` is adapter-typed (a float
          # on SQLite, a Decimal on Postgres), so normalize it before the numeric delta.
          assert avg != sum
          assert_in_delta to_number(avg), sum / 6, 0.001
        end
      end

      describe "Arithmetic — `+` ↔ `-` in `select` (whole-`from`)" do
        # The in-place twin of the hosted arithmetic swap: an operator inside a `select` value is
        # rewritten as a whole-`from` mutant (`Mutare.Ecto.Scalar` via `Mutare.Ecto.Query`), so the
        # risk here is a rewrite that renders but never reaches the engine.
        test "swapping the select's sum to a difference returns a different computed value" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.id == 1, select: u.age + u.score)
            end
            """)

          {[total], [difference]} =
            observe_rows(
              mod,
              sites,
              {~r/u\.age \+ u\.score/, ~r/u\.age - u\.score/}
            )

          # Alice: 18 + 100.
          assert total == 118
          # The `-` mutant computes 18 - 100 over the same row.
          assert difference == -82
        end
      end

      describe "Aggregate — `sum` ↔ `avg` in a `having` (dynamic-injected)" do
        # The hosted twin of the select-aggregate swap: an aggregate inside a `having` rides the same
        # `^`/`dynamic` host as the operator swaps, so an inert injection is the real risk here too.
        # Grouped by role, `having: sum(u.age) > 25` keeps the groups whose ages *total* over 25 —
        # admin (18+40=58) and user (25+18+19=62); swapping `sum` for `avg` re-asks the question of the
        # group's *mean* (admin 29, user ≈20.7), which drops `user` while keeping `admin`. The surviving
        # group set changes, proving the woven `dynamic([u], avg(u.age) > 25)` actually ran.
        test "swapping sum for avg in a having changes which groups survive" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                from u in User,
                  group_by: u.role,
                  having: sum(u.age) > 25,
                  select: u.role
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"sum(u.age)", "avg(u.age)"})

          # sum(age) per role over 25: admin 58, user 62 clear it; mod 17 doesn't.
          assert baseline == ["admin", "user"]
          # avg(age) per role over 25: only admin (29); user (≈20.7) and mod (17) fall below.
          assert mutant == ["admin"]
        end
      end

      describe "StaticCondition — a subquery in a `having` (whole-call delivered)" do
        # The one condition the host declines (`Mutare.Ecto.StaticCondition`): Ecto rejects a
        # subquery inside a *dynamic* `having` when the query is built, so weaving this clause
        # would raise at baseline. Its mutants arrive as whole-`from` rebuilds instead, and this
        # proves both halves against the engine: the baseline runs at all, and a rebuilt mutant is
        # live. Grouped by role, the age totals are admin 58, user 62, mod 17; the threshold
        # subquery is the largest post view count (20), which the `max`→`min` interior mutant
        # lowers to the smallest (5) — admitting `mod`.
        test "the baseline runs, and the subquery's max→min mutant admits another group" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                from u in User,
                  group_by: u.role,
                  having: sum(u.age) > subquery(from(p in Post, select: max(p.views))),
                  select: u.role
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"max(p.views)", "min(p.views)"})

          assert baseline == ["admin", "user"]
          assert mutant == ["admin", "mod", "user"]
        end
      end

      describe "on_conflict — `:replace_all` → `:nothing` (Repo write, content-observed)" do
        # The write-path twin of the query-family liveness tests. An `:on_conflict` mutant changes what
        # `Repo.insert/2` *does* on a unique conflict rather than which rows a query returns: `:replace_all`
        # resolves the conflict to an UPDATE (overwriting the row), the `:nothing` mutant skips it. Observed
        # through the row's `name` after the upsert — no raise involved — so it's robust across the CI
        # Ecto/adapter matrix. Restricting to `families: [:on_conflict]` records exactly the one swap site
        # (no `:persistence` sibling on the same insert to disambiguate).
        @replace_all_upsert """
        defmodule W do
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo

          def upsert do
            Repo.insert(%Account{email: "a@x", name: "New"},
              on_conflict: :replace_all,
              conflict_target: :email
            )
          end
        end
        """

        test "replace_all overwrites the conflicting row; the :nothing mutant leaves it untouched" do
          {mod, sites} =
            H.compile(@replace_all_upsert,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:on_conflict]}]
            )

          swap = site_id(sites, {~r/on_conflict: :replace_all/, ~r/on_conflict: :nothing/})

          # Baseline (:replace_all): the conflict resolves to an UPDATE → the row's name becomes "New".
          reset_accounts!()
          H.activate(0, fn -> mod.upsert() end)
          assert account_name() == "New"

          # Mutant (:nothing): the conflict is silently skipped → the row keeps its baseline "Original".
          reset_accounts!()
          H.activate(swap, fn -> mod.upsert() end)
          assert account_name() == "Original"
        end
      end

      describe "on_conflict — `:nothing` → `:raise` (Repo write, raise-observed)" do
        # The other behavioural axis: `:nothing` swallows a unique conflict (returns `{:ok, _}`, leaving
        # the row); the `:raise` mutant lets the conflict raise. Asserting *that the call raises* — not a
        # specific exception type — keeps the test stable across the matrix's ecto_sqlite3 versions while
        # still proving the swapped atom reached the engine. The email is parameterized so the mutant can
        # be driven down both paths: the swap to `:raise` must leave *no* conflict target in force (Ecto
        # forbids the combination with an `ArgumentError` in the planner), so a non-conflicting insert
        # under the mutant must still succeed — with a target in force it raises on every insert, making
        # the raise assertion below pass without the swapped atom ever reaching the engine.
        @skip_upsert """
        defmodule W do
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo

          def upsert(email) do
            Repo.insert(%Account{email: email, name: "New"},
              on_conflict: :nothing,
              conflict_target: :email
            )
          end
        end
        """

        test ":nothing returns {:ok, _} on a conflict; the :raise mutant raises on the conflict only" do
          {mod, sites} =
            H.compile(@skip_upsert,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:on_conflict]}]
            )

          flip = site_id(sites, {~r/on_conflict: :nothing/, ~r/on_conflict: :raise/})

          # Baseline (:nothing): the conflict is skipped — an `{:ok, _}` result and the row unchanged.
          reset_accounts!()
          assert {:ok, _} = H.activate(0, fn -> mod.upsert("a@x") end)
          assert account_name() == "Original"

          # Mutant (:raise), no conflict: the insert still succeeds — the swap replaced the
          # `conflict_target:` pair by `[]`, so the mutant crashes on the conflict path only.
          reset_accounts!()
          assert {:ok, _} = H.activate(flip, fn -> mod.upsert("b@x") end)

          # Mutant (:raise), conflict: the engine's unique violation surfaces; the row is untouched.
          reset_accounts!()
          assert raises?(fn -> H.activate(flip, fn -> mod.upsert("a@x") end) end)
          assert account_name() == "Original"
        end
      end

      describe "on_conflict — `:nothing` → `:raise` under a target the call does not write" do
        # A conflict target can reach the write from the changeset's `repo_opts` (or the Repo's
        # `default_options/1`), which the call's options override. Removing a written pair would
        # leave that target in force, and the `:raise` mutant would raise on every insert.
        @inherited_upsert """
        defmodule W do
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo

          def upsert(email) do
            changeset = Ecto.Changeset.change(%Account{email: email, name: "New"})
            Repo.insert(%{changeset | repo_opts: [conflict_target: :email]}, on_conflict: :nothing)
          end
        end
        """

        test "the :raise mutant raises on the conflict only" do
          {mod, sites} =
            H.compile(@inherited_upsert,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:on_conflict]}]
            )

          flip = site_id(sites, {~r/on_conflict: :nothing/, ~r/on_conflict: :raise/})

          reset_accounts!()
          assert {:ok, _} = H.activate(0, fn -> mod.upsert("a@x") end)
          assert account_name() == "Original"

          reset_accounts!()
          assert {:ok, _} = H.activate(flip, fn -> mod.upsert("b@x") end)

          reset_accounts!()
          assert raises?(fn -> H.activate(flip, fn -> mod.upsert("a@x") end) end)
          assert account_name() == "Original"
        end
      end

      describe "RepoAggregate — `Repo.aggregate(q, :sum, :age)` → `:avg` (Repo call, value-observed)" do
        # A Bucket-1 plain-call family: no query weave, the aggregate *atom* is swapped in the call.
        # Observed through the computed value — the sum of the six ages vs their average — so an
        # unswapped atom (a dead in-place selector) fails on the exact number.
        test "the :avg mutant computes the average where the baseline sums" do
          {mod, sites} =
            build("""
            defmodule Q do
              alias MyApp.User
              alias #{inspect(@repo)}, as: Repo
              def total, do: Repo.aggregate(User, :sum, :age)
            end
            """)

          swap = site_id(sites, {~r/:sum/, ~r/:avg/})

          # Baseline: 18 + 25 + 17 + 18 + 40 + 19.
          assert H.activate(0, fn -> mod.total() end) == 137

          # Mutant: the same column's average (adapter-typed — float on SQLite, Decimal elsewhere).
          assert_in_delta to_number(H.activate(swap, fn -> mod.total() end)), 137 / 6, 0.001
        end
      end

      describe "QueryTerminal — `first` ↔ `last` (plain Ecto.Query function)" do
        # `first(q, :age)` orders ascending and takes one row; the `last` mutant reverses the order.
        # Ages 17 (Carol) and 40 (Eve) are unique at both edges, so each side pins one exact row.
        test "the last mutant returns the opposite edge of the ordering" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              alias #{inspect(@repo)}, as: Repo
              def edge, do: Repo.one(first(User, :age))
            end
            """)

          swap = site_id(sites, {~r/first\(User/, ~r/last\(User/})

          assert H.activate(0, fn -> mod.edge() end).id == 3
          assert H.activate(swap, fn -> mod.edge() end).id == 5
        end
      end

      describe "Persistence — `Repo.insert` → `apply_action` (Repo write, absence-observed)" do
        # The headline write mutation: the mutant preserves the `{:ok, struct}` shape while skipping
        # the write entirely, so it is killed only by asserting a *persistence consequence*. Both
        # halves observed: the baseline assigns an id and leaves a row; the mutant returns ok with a
        # nil id and leaves no row.
        @insert_src """
        defmodule W do
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo
          def create, do: Repo.insert(%Account{email: "new@x", name: "Fresh"})
        end
        """

        test "baseline and mutant evaluate both write arguments once, in source order" do
          source = """
          defmodule W do
            alias #{inspect(@repo)}, as: Repo
            def create(cs, observe) do
              observe.(:changeset, cs) |> Repo.insert(log: observe.(:options, false))
            end
          end
          """

          {mod, [site]} =
            H.compile(source, mutators: [{Mutare.Ecto, repo: @repo, families: [:persistence]}])

          cs = invalid_built_changeset()
          ref = make_ref()

          observe = fn step, value ->
            send(self(), {ref, step})
            value
          end

          for id <- [0, site.id] do
            assert {:error, %{action: :insert}} =
                     H.activate(id, fn -> mod.create(cs, observe) end)

            assert_received {^ref, first}
            assert_received {^ref, second}
            assert [first, second] == [:changeset, :options]
            refute_received {^ref, _}
          end
        end

        test "the apply_action mutant returns {:ok, _} without writing the row" do
          {mod, sites} =
            H.compile(@insert_src,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:persistence]}]
            )

          swap = site_id(sites, {~r/Repo\.insert/, ~r/apply_action/})

          # Baseline: a real INSERT — id assigned, row present.
          reset_accounts!()
          assert {:ok, %MyApp.Account{id: id}} = H.activate(0, fn -> mod.create() end)
          assert is_integer(id)
          assert %MyApp.Account{name: "Fresh"} = account("new@x")

          # Mutant: the same ok-shaped result, but nothing reached the table.
          reset_accounts!()
          assert {:ok, %MyApp.Account{id: nil}} = H.activate(swap, fn -> mod.create() end)
          refute account("new@x")
        end
      end

      describe "Persistence — the mutant's *failed* write is byte-for-byte the baseline's" do
        # The flip side of the fixture above, and what makes its kill condition precise: the mutant
        # may only differ on a **successful** write, so an invalid changeset has to come back
        # indistinguishable. The hard case is `insert_or_update`, whose action Ecto picks per call
        # from the changeset data's state — a row already loaded from the DB routes to `update`, so
        # the error changeset is stamped `action: :update`. (It was hard-coded `:insert`; see NOTES
        # "Persistence: the rewrite restates the write's Repo and action".)
        @upsert_src """
        defmodule W do
          alias #{inspect(@repo)}, as: Repo
          def upsert(cs), do: Repo.insert_or_update(cs)
        end
        """

        # An invalid changeset over the seeded `a@x` row — `:loaded`, so Ecto routes it to `update`.
        defp invalid_loaded_changeset do
          reset_accounts!()

          account("a@x")
          |> Ecto.Changeset.cast(%{"name" => nil}, [:name])
          |> Ecto.Changeset.validate_required([:name])
        end

        # An invalid changeset over an unsaved struct — `:built`, so Ecto routes it to `insert`.
        defp invalid_built_changeset do
          %MyApp.Account{}
          |> Ecto.Changeset.cast(%{"email" => "built@x"}, [:email, :name])
          |> Ecto.Changeset.validate_required([:name])
        end

        setup do
          {mod, sites} =
            H.compile(@upsert_src,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:persistence]}]
            )

          %{mod: mod, swap: site_id(sites, {~r/Repo\.insert_or_update/, ~r/apply_action/})}
        end

        test "a loaded changeset keeps the :update action Ecto chose", %{mod: mod, swap: swap} do
          run = fn id -> H.activate(id, fn -> mod.upsert(invalid_loaded_changeset()) end) end

          assert {:error, baseline} = run.(0)
          assert {:error, mutant} = run.(swap)

          # The action is *dynamic*: `:update`, not the write's name.
          assert baseline.action == :update
          assert {mutant.action, mutant.repo} == {baseline.action, baseline.repo}
          assert mutant.repo == @repo
          assert {mutant.errors, mutant.valid?} == {baseline.errors, baseline.valid?}
        end

        test "a built changeset still takes the :insert branch", %{mod: mod, swap: swap} do
          run = fn id -> H.activate(id, fn -> mod.upsert(invalid_built_changeset()) end) end

          assert {:error, baseline} = run.(0)
          assert {:error, mutant} = run.(swap)

          assert baseline.action == :insert
          assert {mutant.action, mutant.repo} == {baseline.action, baseline.repo}
        end

        test "the bang twin raises the baseline's exception, message included" do
          {mod, sites} =
            H.compile(String.replace(@upsert_src, "insert_or_update(", "insert_or_update!("),
              mutators: [{Mutare.Ecto, repo: @repo, families: [:persistence]}]
            )

          swap = site_id(sites, {~r/Repo\.insert_or_update!/, ~r/apply_action!/})

          raised = fn id ->
            try do
              H.activate(id, fn -> mod.upsert(invalid_loaded_changeset()) end)
            rescue
              e -> {e.__struct__, Exception.message(e)}
            end
          end

          # `Ecto.InvalidChangesetError` names the action in its message ("could not perform
          # update"), so a hard-coded `:insert` would surface right here.
          assert {Ecto.InvalidChangesetError, message} = raised.(0)
          assert message =~ "could not perform update"
          assert raised.(swap) == raised.(0)
        end
      end

      describe "ValidationDrop — a dropped `validate_required` admits the write it rejected" do
        # The changeset stage drop, observed through the write it gates: with `:name` missing the
        # baseline pipeline returns `{:error, changeset}` and inserts nothing; the mutant (validator
        # stage dropped) passes the changeset through valid and the insert lands.
        @validated_src """
        defmodule W do
          import Ecto.Changeset
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo

          def create(attrs) do
            %Account{}
            |> cast(attrs, [:email, :name])
            |> validate_required([:name])
            |> Repo.insert()
          end
        end
        """

        test "the dropped validator lets an invalid insert through" do
          {mod, sites} =
            H.compile(@validated_src,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:validation_drop]}]
            )

          drop = site_id(sites, H.stage_drop(~r/validate_required/))
          attrs = %{"email" => "v@x"}

          # Baseline: the validator rejects the nameless changeset — no row.
          reset_accounts!()

          assert {:error, %Ecto.Changeset{valid?: false}} =
                   H.activate(0, fn -> mod.create(attrs) end)

          refute account("v@x")

          # Mutant: the pipeline no longer validates — the insert succeeds and the row lands.
          reset_accounts!()
          assert {:ok, %MyApp.Account{}} = H.activate(drop, fn -> mod.create(attrs) end)
          assert %MyApp.Account{name: nil} = account("v@x")
        end
      end

      describe "the switch itself" do
        # A guard test for the whole harness: baseline (id 0) really is the *original* query, and an id
        # outside the recorded set falls through the selector's catch-all to the baseline too — so a
        # "mutant differs from baseline" assertion elsewhere can't be an artifact of id 0 being special.
        test "id 0 and an unknown id both run the original query" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age > 18, select: u.id)
            end
            """)

          assert ids(mod, 0) == [2, 5, 6]
          assert ids(mod, 999_999) == [2, 5, 6]
        end
      end

      describe "Regression — named source rebind + positional join (baseline correctness)" do
        # BUG-from_bindings-named-rebind-join: when a `from` rebinds a *named* source and adds a
        # *positional* join, the woven `dynamic` binding list used to place the join at position 0 — named
        # binds consume no position, so a lone trailing join read as "first positional". Because the host
        # wraps even the *original* branch in `dynamic([…], original)`, this corrupted the **baseline**
        # (id 0), not just the mutants: `mix mutare` aborts with "baseline suite is not green". The fix
        # anchors the join to the tail with `...`. This test pins the baseline to the *source* semantics —
        # the one thing the unit `assert_compiles` could never catch (the bad query compiled fine).
        test "the baseline reproduces the source query, not a join-at-position-0 corruption" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                base = from(u in User, as: :usr)

                from([usr: u] in base,
                  inner_join: u2 in User,
                  on: u2.id != u.id,
                  where: u2.age == u.age,
                  select: u2.id
                )
              end
            end
            """)

          # The hand-written source semantics (no weave): for each user, the *other* users sharing its
          # age. Only Alice(18)/Dave(18) pair up; no one else shares an age — so the source returns [1, 4].
          reference = Enum.sort(reference_same_age_peers())

          assert reference == [1, 4]

          # The baseline (id 0) must equal the source. Pre-fix the woven `[u2, usr: u]` collapsed the
          # predicate to `usr.age == usr.age` (a tautology keeping every joined pair), so it diverged.
          assert ids(mod, 0) == reference
        end

        # The hand-written twin of the fixture's `q/0`, run directly (no metamutant) — the exact semantics
        # the woven baseline must reproduce.
        defp reference_same_age_peers do
          import Ecto.Query
          base = from(u in MyApp.User, as: :usr)

          @repo.all(
            from([usr: u] in base,
              inner_join: u2 in MyApp.User,
              on: u2.id != u.id,
              where: u2.age == u.age,
              select: u2.id
            )
          )
        end
      end

      describe "Regression — explicit `...` in a source rebind (baseline correctness)" do
        # The sibling of the named-rebind bug: an *explicit* `...` in the source pattern (`[..., c] in q`)
        # declares `c` as the query's last binding, but the host used to drop the `...` when re-declaring
        # the woven dynamic, re-binding `c` to position 0. With a 3-binding base (only the last skipped to)
        # the woven `where` then filtered the *wrong* binding — corrupting the baseline while `c` in the
        # (un-woven) `select` stayed correct. The fix preserves the source `...` in the woven binding list.
        test "the baseline filters the binding the source `...` selects, not position 0" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                base =
                  from(u1 in User,
                    join: u2 in User, on: u2.id == u1.id + 1,
                    join: u3 in User, on: u3.id == u1.id + 2
                  )

                from([..., c] in base, where: c.age > 18, select: c.id)
              end
            end
            """)

          # base rows (u1, u2=u1+1, u3=u1+2): (1,2,3) (2,3,4) (3,4,5) (4,5,6). `[..., c]` binds c → u3.
          # Keeping c.age > 18 (u3 ∈ {Eve 40, Frank 19}) leaves rows (3,4,5) and (4,5,6) → c.id ∈ [5, 6].
          reference = Enum.sort(reference_last_binding())

          assert reference == [5, 6]

          # Pre-fix the woven `[c]` filtered position 0 (u1.age > 18 → only Bob's row (2,3,4)), so the
          # baseline returned that row's c.id (u3 = 4) — i.e. [4], diverging from the source.
          assert ids(mod, 0) == reference
        end

        # The hand-written twin of the fixture's `q/0`, run directly (no metamutant).
        defp reference_last_binding do
          import Ecto.Query

          base =
            from(u1 in MyApp.User,
              join: u2 in MyApp.User,
              on: u2.id == u1.id + 1,
              join: u3 in MyApp.User,
              on: u3.id == u1.id + 2
            )

          @repo.all(from([..., c] in base, where: c.age > 18, select: c.id))
        end
      end

      describe "Regression — an implicit-anchor source rebind (BUG-named-binding-misresolution)" do
        # The reported bug at the DB layer: composing `from(u1 in base, inner_join: u4 …, where: u4 …)`
        # onto an external `base` that carries *hidden* bindings. `u4` is appended at the tail (position 3
        # here), but the host wove `dynamic([u1, u4], …)` — binding `u4` to position 1 (`base`'s hidden
        # `u2`) — instead of `dynamic([u1, ..., u4], …)`. The hosted `where` then filtered the wrong
        # binding, corrupting the *baseline*. Unlike the `[..., c]` sibling above, the source here writes
        # *no* `...`: the host must insert one for the composed (variable) source itself.
        test "the baseline filters the appended join, not a hidden base binding" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                base =
                  from(u1 in User,
                    join: u2 in User, on: u2.id == u1.id + 1,
                    join: u3 in User, on: u3.id == u1.id + 2
                  )

                from(u1 in base,
                  inner_join: u4 in User,
                  on: u4.id == u1.id,
                  where: u4.age > 18,
                  select: u1.id
                )
              end
            end
            """)

          # `u4` is `u1` itself (`u4.id == u1.id`), so `u4.age > 18` keeps the u1 rows over 18. base exists
          # for u1 ∈ {1,2,3,4} (it needs u1+1 and u1+2 as user ids); of those only Bob (u1=2, age 25)
          # clears 18 → [2].
          reference = Enum.sort(reference_appended_join())

          assert reference == [2]

          # Pre-fix the woven `[u1, u4]` bound `u4` to base's hidden `u2` (id u1+1), filtering the wrong
          # user — a corrupted baseline. The anchored `[u1, ..., u4]` filters the real appended join.
          assert ids(mod, 0) == reference
        end

        # The hand-written twin of the fixture's `q/0`, run directly (no metamutant).
        defp reference_appended_join do
          import Ecto.Query

          base =
            from(u1 in MyApp.User,
              join: u2 in MyApp.User,
              on: u2.id == u1.id + 1,
              join: u3 in MyApp.User,
              on: u3.id == u1.id + 2
            )

          @repo.all(
            from(u1 in base,
              inner_join: u4 in MyApp.User,
              on: u4.id == u1.id,
              where: u4.age > 18,
              select: u1.id
            )
          )
        end
      end

      describe "Regression — a function-call source rebind (composed query via a call, not a var)" do
        # The same baseline corruption as the variable-source sibling above, reached through a *function
        # call* source (`from(u1 in base(), …)`) instead of a bound variable. A call is just as opaque a
        # composed query — it can return one carrying hidden bindings — yet the pre-fix `composed?` check
        # recognized only a bare variable, so it dropped the tail anchor and wove `dynamic([u1, u4], …)`,
        # binding `u4` to `base`'s hidden `u2` and corrupting the baseline. The anchored `[u1, ..., u4]`
        # filters the real appended join. `assert_compiles` can't catch this — the wrong baseline compiles.
        test "the baseline filters the appended join, not a hidden base binding" do
          {mod, _sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                from(u1 in base(),
                  inner_join: u4 in User,
                  on: u4.id == u1.id,
                  where: u4.age > 18,
                  select: u1.id
                )
              end

              defp base do
                from(u1 in User,
                  join: u2 in User, on: u2.id == u1.id + 1,
                  join: u3 in User, on: u3.id == u1.id + 2
                )
              end
            end
            """)

          # The same query as the variable-source sibling — only `base` is reached through a call. The
          # reference keeps u1 ∈ {Bob} → [2].
          assert ids(mod, 0) == reference_appended_join()
        end
      end

      describe "Binding declarations — Ecto's whole entry grammar re-declares faithfully" do
        # The two entry forms beyond `var` / `name: var` / `...` (`Mutare.Ecto.Binding`): the host
        # used to read neither, take the declaration for an absent one, and weave
        # `dynamic([], x.age > 18)` — an unbound `x`, failing the single build. `assert_compiles`
        # now proves the build; these prove the re-declared entry resolves to the *same binding*
        # the written one does (a wrong one compiles fine and only shows against rows).
        test "an interpolated name: the >= mutant admits the boundary rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                name = :user
                from(u in User, as: :user, select: u.id)
                |> where([{^name, x}], x.age > 18)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"x.age > 18", "x.age >= 18"})

          assert baseline == [2, 5, 6]
          assert mutant == [1, 2, 4, 5, 6]
        end

        test "an explicit index: the condition filters the binding the index names" do
          # `{u, 1}` is the joined users binding. Resolved to binding 0 instead (the posts), the
          # query would raise — posts have no `age` — so the row sets prove the index survived.
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                from(p in Post, join: u in User, on: u.id == p.user_id, select: u.id)
                |> where([{u, 1}], u.age > 18)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age > 18", "u.age >= 18"})

          # P1 → Alice (18), P2 → Bob (25); P3's user does not exist.
          assert baseline == [2]
          assert mutant == [1, 2]
        end

        # A literal source is ONE binding however many entries declare it, so its first join is
        # binding 1; the woven list anchors the join (`[{u, 0}, {x, 0}, ..., p]`) rather than
        # count it third. Before, the indexed spelling crashed the host outright (`clean_var/1`
        # on the list) and the plain one re-declared `[u, x, p]` — `p` at a binding that does not
        # exist, in the unmutated branch too. (`x` is the users in the indexed spelling and the
        # posts in the plain one, where it is simply position 1; `id` exists on both.)
        test "two entries over a literal source: the join lands on its own binding" do
          for declaration <- ["[{u, 0}, {x, 0}]", "[u, x]"] do
            {mod, sites} =
              build("""
              defmodule Q do
                import Ecto.Query
                alias MyApp.{Post, User}
                def q do
                  from(#{declaration} in User,
                    join: p in Post,
                    on: p.user_id == u.id,
                    where: p.views > 10 and x.id > 0,
                    select: u.id
                  )
                end
              end
              """)

            {baseline, mutant} =
              observe_ids(
                mod,
                sites,
                {"p.views > 10", "p.views >= 10"}
              )

            # P1 (views 10) → Alice sits on the boundary; P2 (views 20) → Bob.
            assert baseline == [2], declaration
            assert mutant == [1, 2], declaration
          end
        end

        test "a computed index is rebuilt whole-call: the baseline runs, and its mutant is live" do
          # `{u, index}` is outside the grammar the plugin re-declares — a woven `dynamic/2` would
          # compute the index a second time — so `Mutare.Ecto.StaticCondition` delivers the
          # condition's mutants as rebuilds of the whole `where`, under the declaration as written.
          # The rows prove the rebuilt branches filter the binding the computed index names.
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.{Post, User}
              def q do
                index = 1
                from(p in Post, join: u in User, on: u.id == p.user_id, select: u.id)
                |> where([{u, index}], u.age > 18)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age > 18", "u.age >= 18"})

          # As for the literal index above: P1 → Alice (18), P2 → Bob (25).
          assert baseline == [2]
          assert mutant == [1, 2]
        end
      end

      describe "Regression — a join written without `in` holds its binding position (baseline correctness)" do
        # `join: assoc(u, :posts)` names no variable, but it is binding 1 — so the next join's
        # `u2` is binding 2. The host skipped the anonymous join and re-declared `[u, u2]`, binding
        # `u2` to the *posts* join: in the unmutated branch too, since even the original condition
        # runs behind the woven `dynamic`. Posts have no `age`, so that baseline did not just
        # misfilter, it raised. The re-declared `[u, _, u2]` keeps every position.
        test "the baseline filters the named join, and its mutant is live" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q do
                from(u in User,
                  join: assoc(u, :posts),
                  join: u2 in User,
                  on: u2.id == u.id,
                  where: u2.age > 18,
                  select: u2.id
                )
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u2.age > 18", "u2.age >= 18"})

          # The users with a post are Alice (18) and Bob (25).
          assert baseline == [2]
          assert mutant == [1, 2]
        end
      end

      describe "Exotic constructs — a CTE interior mutant is live" do
        # The CTE's interior is an ordinary query mutated where it is *built*; this proves the woven
        # `dynamic` still runs when that query is then attached as a `WITH` and joined through its
        # name — the whole CTE plumbing (recursive machinery aside) between the mutant and the rows.
        test "the >= mutant inside the CTE admits the boundary post the > baseline excludes" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Post

              def q do
                popular = from(p in Post, where: p.views > 10, select: %{id: p.id})

                Post
                |> with_cte("popular", as: ^popular)
                |> join(:inner, [p], c in "popular", on: c.id == p.id)
                |> select([p, c], p.id)
              end
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"p.views > 10", "p.views >= 10"})

          # Baseline CTE keeps views strictly over 10 — only P2(20); the join filters posts to it.
          assert baseline == [2]
          # The `>=` mutant admits the boundary P1(10) into the CTE, and the join follows.
          assert mutant == [1, 2]
        end
      end

      describe "Exotic constructs — a window-function aggregate swap is live" do
        # The sum↔avg swap inside an inline `over/2` is a whole-`from` rewrite; the mutant query
        # computes a different number per partition, proving the swap survives the window syntax.
        test "the avg mutant computes a different partition total than the sum baseline" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Post

              def q do
                from p in Post,
                  order_by: p.id,
                  select: {p.id, over(sum(p.views), partition_by: p.published)}
              end
            end
            """)

          # The swap's site is node-level (the walk's attribution), so the diff names the bare
          # aggregate call, not the surrounding `over(...)`.
          {baseline, mutant} =
            observe_rows(mod, sites, {"sum(p.views)", "avg(p.views)"})

          # Partitions: published {P1(10), P3(5)} and unpublished {P2(20)}. The avg mutant's per-partition
          # value is adapter-typed (float on SQLite, Decimal on Postgres), so normalize before comparing.
          assert baseline == [{1, 15}, {2, 20}, {3, 15}]

          assert Enum.map(mutant, fn {id, value} -> {id, to_number(value)} end) ==
                   [{1, 7.5}, {2, 20.0}, {3, 7.5}]
        end
      end

      describe "Exotic constructs — a coalesce drop in a window's order_by is live" do
        # The `coalesce_in_ordering` drop (a window sort key's NULL fallback removed) re-sorts
        # only the NULL-score rows (Bob 2, Dave 4) to the engine's *default* NULL placement — so
        # its liveness depends on the fallback *disagreeing* with that default. Under `desc`,
        # SQLite defaults NULLs last (a high fallback ranks them first → live) and Postgres
        # defaults NULLs first (a low fallback ranks them last → live); with the agreeing
        # fallback the same drop is legitimately equivalent — exactly what its report note
        # warns. The fallback is chosen per engine to disagree, proving the mutant deliverable
        # and the note's engine-default claim in one observation.
        test "dropping the sort-key fallback moves the NULL rows to the engine's default end" do
          {fallback, baseline_null_ranks, mutant_null_ranks} =
            if H.postgres?(@repo),
              do: {-1, [5, 6], [1, 2]},
              else: {1000, [1, 2], [5, 6]}

          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                from u in User,
                  select: {u.id, over(row_number(), order_by: [desc: coalesce(u.score, #{fallback})])}
              end
            end
            """)

          # The drop's site is node-level (the walk's attribution), so the diff is the bare
          # coalesce pair.
          {baseline, mutant} =
            observe_rows(mod, sites, {"coalesce(u.score, #{fallback})", "u.score"})

          # The two NULL-score rows tie on the sort key (both as the fallback, then both as
          # NULL), so their ranks are asserted as a set; the non-NULL rows rank by score
          # descending — Alice(100), Frank(70), Carol(50), Eve(0) — on both sides.
          ranks = fn rows -> Map.new(rows) end

          baseline_ranks = ranks.(baseline)
          assert Enum.sort([baseline_ranks[2], baseline_ranks[4]]) == baseline_null_ranks
          assert non_null_by_rank(baseline) == [1, 6, 3, 5]

          mutant_ranks = ranks.(mutant)
          assert Enum.sort([mutant_ranks[2], mutant_ranks[4]]) == mutant_null_ranks
          assert non_null_by_rank(mutant) == [1, 6, 3, 5]
        end
      end

      describe "Exotic constructs — a composed-dynamic connective swap is live" do
        # `dynamic([u], ^d1 and ^d2)` is rebuilt whole (an in-place rewrite, not a weave); flipping
        # the id must change which *composition* the interpolated where receives at runtime.
        test "the or mutant admits rows satisfying either leaf where and required both" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User

              def q do
                d1 = dynamic([u], u.active == true)
                d2 = dynamic([u], u.age > 18)
                combined = dynamic([u], ^d1 and ^d2)
                from u in User, where: ^combined, select: u.id
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"^d1 and ^d2", "^d1 or ^d2"})

          # and: active AND over 18 — Bob(2), Eve(5), Frank(6). Alice is active but on the boundary.
          assert baseline == [2, 5, 6]

          # or: additionally Alice (active, 18). Carol/Dave are inactive and not over 18 either way.
          assert mutant == [1, 2, 5, 6]
        end
      end

      describe "Exotic constructs — a filtered-aggregate condition mutant is live" do
        # `filter(count(...), cond)` in a having: the woven dynamic carries the FILTER clause; the
        # mutant relaxes the inner condition and a group crosses the having threshold.
        test "the >= mutant inside filter/2 lifts the published group over the having bar" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Post

              def q do
                from p in Post,
                  group_by: p.published,
                  having: filter(count(p.id), p.views > 5) > 1,
                  select: p.published
              end
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {"p.views > 5", "p.views >= 5"}
            )

          # Per published-group counts of views > 5: {P1} and {P2} — one each, no group passes.
          assert baseline == []
          # views >= 5 admits P3(5) into the published group's count (2 > 1) — it now passes.
          assert mutant == [true]
        end
      end

      describe "Exotic constructs — a hosted mutant inside an update_all query is live" do
        # The where of an update query is hosted exactly like a select query's; the observation is
        # the write: the baseline updates the account row, the `!=` mutant updates everything but it.
        test "the != mutant redirects the update away from the matched row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.Account

              def q do
                #{inspect(@repo)}.update_all(
                  from(a in Account, where: a.email == "a@x", update: [set: [name: "Bumped"]]),
                  []
                )
              end
            end
            """)

          id = site_id(sites, {~s|a.email == "a@x"|, ~s|a.email != "a@x"|})

          reset_accounts!()
          H.activate(0, fn -> apply(mod, :q, []) end)
          assert account_name() == "Bumped"

          reset_accounts!()
          H.activate(id, fn -> apply(mod, :q, []) end)
          assert account_name() == "Original"
        end
      end

      # =======================================================================
      # Reverse-direction liveness. Every swap family elsewhere in this file is
      # proven in ONE direction. Each reverse is a *distinct* selector branch
      # under its own mutant id, so its delivery is a separate claim — a catalog
      # bug that broke only the reverse arm would pass every forward test. These
      # flip the sibling branch (the emphasis is the equivalence-sensitive
      # families, where a one-armed break is the most dangerous).
      # =======================================================================

      describe "Comparison — `>=` → `>` (reverse arm of the boundary swap)" do
        test "narrowing >= to > drops the boundary rows the baseline admits" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age >= 18, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age >= 18", "u.age > 18"})

          # Baseline >= 18 keeps the age-18 rows (Alice, Dave) alongside the strictly-over.
          assert baseline == [1, 2, 4, 5, 6]
          # The `>` mutant drops exactly the two boundary rows.
          assert mutant == [2, 5, 6]
          assert baseline -- mutant == [1, 4]
        end
      end

      describe "Comparison — `!=` → `==` (reverse arm of the equality swap)" do
        test "flipping inequality back to equality returns the complementary roles" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.role != "admin", select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {~s|u.role != "admin"|, ~s|u.role == "admin"|})

          # Baseline != admin: the four non-admins.
          assert baseline == [2, 3, 4, 6]
          # The `==` mutant returns exactly the admins.
          assert mutant == [1, 5]
        end
      end

      describe "Comparison — `<` ↔ `<=` (both arms — the `<` pair the `>` tests never reach)" do
        test "widening < to <= admits the age-18 boundary rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age < 18, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age < 18", "u.age <= 18"})

          # Baseline < 18: only Carol (17).
          assert baseline == [3]
          # The `<=` mutant additionally admits the two age-18 rows (Alice, Dave).
          assert mutant == [1, 3, 4]
        end

        test "narrowing <= to < drops the age-18 boundary rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age <= 18, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age <= 18", "u.age < 18"})

          assert baseline == [1, 3, 4]
          assert mutant == [3]
        end
      end

      describe "Connective — `or` → `and` (reverse arm of the connective swap)" do
        test "narrowing OR to AND requires both leaves instead of either" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.active or u.age > 30, select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"u.active or u.age > 30", "u.active and u.age > 30"})

          # Baseline OR: every active user (Alice, Bob, Eve, Frank) — the over-30 leaf (Eve) is
          # already among them.
          assert baseline == [1, 2, 5, 6]
          # AND keeps only rows satisfying both leaves — active *and* over 30: Eve alone.
          assert mutant == [5]
        end
      end

      describe "Arithmetic — `-` → `+` (reverse arm of the additive swap)" do
        test "flipping the difference to a sum admits the row the subtraction excluded" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.score - u.age > 0, select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"u.score - u.age", "u.score + u.age"})

          # score - age > 0 (NULL-score Bob/Dave drop under three-valued logic): Alice 82, Carol 33,
          # Frank 51 clear it; Eve (0 - 40) does not.
          assert baseline == [1, 3, 6]
          # score + age > 0 additionally admits Eve (0 + 40).
          assert mutant == [1, 3, 5, 6]
        end
      end

      describe "Arithmetic — `/` → `*` (reverse arm of the multiplicative swap)" do
        test "flipping the quotient to a product lifts every row over the bound" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.age / 2 > 10, select: u.id)
            end
            """)

          {baseline, mutant} = observe_ids(mod, sites, {"u.age / 2", "u.age * 2"})

          # age / 2 > 10 (integer division): only Bob (12) and Eve (20).
          assert baseline == [2, 5]
          # age * 2 > 10 clears for every age in the table.
          assert mutant == [1, 2, 3, 4, 5, 6]
        end
      end

      describe "Membership — `not in` → `in` (reverse arm of the polarity swap)" do
        test "flipping non-membership back to membership returns the complementary roles" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.role not in ^["admin", "mod"], select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {~s(u.role not in ^["admin", "mod"]), ~s(u.role in ^["admin", "mod"])}
            )

          # Baseline not in {admin, mod}: the plain users.
          assert baseline == [2, 4, 6]
          # The `in` mutant returns exactly the admins and mods.
          assert mutant == [1, 3, 5]
        end
      end

      describe "NullPredicate — `not is_nil` → `is_nil` (reverse arm of the null flip)" do
        # A catalog bug that broke only the reverse arm would pass the forward `is_nil` → `not is_nil`
        # test — so pin the reverse selector branch directly, as the section does for the others.
        test "flipping not-null back to is_nil returns exactly the null-score rows" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: not is_nil(u.score), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(mod, sites, {"not is_nil(u.score)", "is_nil(u.score)"})

          # not-null scores: everyone but Bob/Dave.
          assert baseline == [1, 3, 5, 6]
          # the reverse arm keeps exactly the null-score rows — the complement.
          assert mutant == [2, 4]
        end
      end

      describe "Temporal — `from_now` → `ago` (reverse arm of the direction flip)" do
        # The mirror of the forward `ago` → `from_now` test: written the other way round, a
        # reverse-only catalog break would slip past the forward arm.
        test "flipping the future window back to the past re-admits the recent row" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, where: u.joined_at > from_now(1, "day"), select: u.id)
            end
            """)

          {baseline, mutant} =
            observe_ids(
              mod,
              sites,
              {"from_now(1, \"day\")", "ago(1, \"day\")"}
            )

          # Nothing is timestamped in the future, so the from_now window is empty.
          assert baseline == []
          # Flipping to ago re-admits Frank (joined a minute ago).
          assert mutant == [6]
        end
      end

      describe "Ordering — `desc` → `asc` (reverse arm of the direction flip)" do
        test "flipping descending back to ascending changes which row sorts to the top" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, order_by: [desc: u.age], limit: 1, select: u.id)
            end
            """)

          {baseline, flipped} = observe_rows(mod, sites, {~r/desc: u.age/, ~r/asc: u.age/})

          # Descending, the oldest (Eve, 40) tops; ascending, the youngest (Carol, 17).
          assert baseline == [5]
          assert flipped == [3]
        end
      end

      describe "QueryTerminal — `last` → `first` (reverse arm of the edge swap)" do
        test "the first mutant returns the opposite edge of the ordering" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              alias #{inspect(@repo)}, as: Repo
              def edge, do: Repo.one(last(User, :age))
            end
            """)

          swap = site_id(sites, {~r/last\(User/, ~r/first\(User/})

          # Baseline `last(_, :age)` orders descending and takes the oldest (Eve); the `first` mutant
          # takes the youngest (Carol).
          assert H.activate(0, fn -> mod.edge() end).id == 5
          assert H.activate(swap, fn -> mod.edge() end).id == 3
        end
      end

      # =======================================================================
      # Dark families — families the rest of the file exercises only
      # structurally (catalog/compile), now proven live: the untested
      # aggregate/combination arms and the opt-in literal arms and the deferred
      # changeset hook drop.
      # =======================================================================

      describe "Aggregate — `min` → `max` in `select` (the untested aggregate arm)" do
        test "swapping min for max returns the opposite edge of the column" do
          {mod, sites} =
            build("""
            defmodule Q do
              import Ecto.Query
              alias MyApp.User
              def q, do: from(u in User, select: min(u.age))
            end
            """)

          {[min], [max]} = observe_rows(mod, sites, {~r/min\(u\.age\)/, ~r/max\(u\.age\)/})

          # min age = Carol (17); max age = Eve (40).
          assert min == 17
          assert max == 40
        end
      end

      describe "BooleanLiteral — a direct `== true` flips to `== false` (opt-in arm)" do
        test "negating the boolean literal returns the unpublished posts instead" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.Post
                def q, do: from(p in Post, where: p.published == true, select: p.id)
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:boolean_literal]}]
            )

          {baseline, mutant} =
            observe_ids(mod, sites, {"true", "false"})

          # published posts: P1, P3.
          assert baseline == [1, 3]
          # the negated literal selects the unpublished post: P2.
          assert mutant == [2]
        end
      end

      describe "StringLiteral — a string literal collapses to the empty string (opt-in arm)" do
        test "emptying the compared string drops every matching row" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: u.role == "admin", select: u.id)
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:string_literal]}]
            )

          {baseline, mutant} = observe_ids(mod, sites, {"\"admin\"", "\"\""})

          # role == "admin": Alice, Eve.
          assert baseline == [1, 5]
          # role == "": no user has an empty role, so the mutant matches nothing.
          assert mutant == []
        end
      end

      describe "AtomLiteral — an enum atom collapses to the invalid `:mutare` sentinel (opt-in arm)" do
        # `u.status == :active` compares an `Ecto.Enum` field to a bare atom literal — the one place
        # a literal atom is valid, result-affecting Ecto (a string column rejects an atom outright).
        # The AtomLiteral arm rewrites `:active` to the `:mutare` sentinel, which is not a member of
        # the enum, so the woven query *raises* when it runs — proving the atom reached SQL (an inert
        # delivery would return the baseline rows, not raise). The raise-observed twin of the
        # on_conflict `:nothing → :raise` test, and the only liveness proof for an atom that (unlike
        # a string/int/bool literal) can never flip a row set — every non-member value raises.
        test "the mutated atom is delivered — the invalid enum member makes the query raise" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: u.status == :active, select: u.id)
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:atom_literal]}]
            )

          id = site_id(sites, {":active", ":mutare"})

          # Baseline: the active-status users — a non-empty, correct row set, so the mutant's raise
          # is a genuine behavior change, not an already-broken query.
          assert ids(mod, 0) == [1, 2, 5, 6]

          # Mutant: `:mutare` is not a valid `status`, so the injected `dynamic` raises when the
          # query is built and run. An inert delivery would instead return the baseline ids.
          assert raises?(fn -> q_under(mod, id) end)
        end
      end

      describe "FloatLiteral — a non-pinned float literal bumps (distinct from the integer arm)" do
        test "the succ bump past the boundary row drops it" do
          {mod, sites} =
            H.compile(
              """
              defmodule Q do
                import Ecto.Query
                alias MyApp.User
                def q, do: from(u in User, where: u.rating > 2.5, select: u.id)
              end
              """,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:float_literal]}]
            )

          {baseline, mutant} = observe_ids(mod, sites, {"2.5", "3.5"})

          # rating > 2.5 (NULL-rating Dave excluded): Bob 3.0, Alice 4.5, Eve 5.0.
          assert baseline == [1, 2, 5]
          # the succ bump to 3.5 drops the boundary row Bob (rating 3.0).
          assert mutant == [1, 5]
        end
      end

      describe "HookDrop — a dropped `prepare_changes` no longer rewrites the row" do
        # `prepare_changes` runs its fn at Repo time (inside the insert's transaction); the baseline
        # hook overwrites `name`, the mutant (hook stage dropped) leaves the cast value.
        # Observed on the written `accounts` row — the deferred-hook twin of the validation drop.
        @hooked_src """
        defmodule W do
          import Ecto.Changeset
          alias MyApp.Account
          alias #{inspect(@repo)}, as: Repo

          def create do
            %Account{}
            |> cast(%{"email" => "h@x", "name" => "Original"}, [:email, :name])
            |> prepare_changes(fn cs -> put_change(cs, :name, "Hooked") end)
            |> Repo.insert()
          end
        end
        """

        test "the dropped prepare_changes lets the un-rewritten name land" do
          {mod, sites} =
            H.compile(@hooked_src,
              mutators: [{Mutare.Ecto, repo: @repo, families: [:hook_drop]}]
            )

          drop = site_id(sites, H.stage_drop(~r/prepare_changes/))

          # Baseline: the hook fires at insert time and rewrites the name to "Hooked".
          reset_accounts!()
          assert {:ok, %MyApp.Account{}} = H.activate(0, fn -> mod.create() end)
          assert account("h@x").name == "Hooked"

          # Mutant: the hook stage is dropped, so the cast "Original" lands unchanged.
          reset_accounts!()
          assert {:ok, %MyApp.Account{}} = H.activate(drop, fn -> mod.create() end)
          assert account("h@x").name == "Original"
        end
      end
    end
  end
end
