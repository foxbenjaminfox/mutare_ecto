defmodule Mutare.Ecto.ExoticQueryTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  # The exotic-Ecto surface: constructs beyond the everyday `from`/`where`/`select` diet —
  # window functions, CTEs, dynamic field access, JSON paths, VALUES lists, update queries,
  # lateral joins, subqueries in expression position, `selected_as` aliases, `with_ties`, and
  # friends. Each block pins *precisely* what the transform records (so a regression that starts
  # mutating a structural name, or stops offering a legitimate swap, fails loudly) and that the
  # rendered metamutant still compiles (the single-build net). Where a construct's interior is
  # deliberately left raw, the test documents the boundary it sits behind.
  #
  # `@all` turns every family on (including the opt-in literal arms) under the widest dialect
  # set — the harshest configuration, where a structural name wrongly classified as data would
  # produce a broken mutant.

  @all [
    mutators: [{Mutare.Ecto, repo: MyApp.Repo, families: :all, dialects: [:postgres, :mysql]}]
  ]

  defp mutated(diffs), do: Enum.map(diffs, fn {_original, mutated} -> mutated end)

  defp query(clauses) do
    """
    defmodule Q do
      import Ecto.Query
      def q, do: from(p in MyApp.Post, #{clauses})
    end
    """
  end

  describe "coalesce drops at Ecto grammar boundaries" do
    @coalesce [mutators: [{Mutare.Ecto, families: [:coalesce]}]]

    test "a dropped fallback cannot turn a parameter or list into a whole filter" do
      for clause <- [
            ~s|where: coalesce(^"true", false)|,
            "having: coalesce([1], false)",
            "join: c in MyApp.Post, on: coalesce(^nil, p.published)",
            "where: exists(from c in MyApp.Post, where: coalesce([1], false))"
          ],
          delivery <- [:auto, :static] do
        opts = [mutators: [{Mutare.Ecto, condition_delivery: delivery, families: [:coalesce]}]]
        assert assert_builds(query(clause), & &1.q(), opts) == []
      end

      src = query("where: not coalesce(^nil, p.published)")
      assert [{"coalesce(^nil, p.published)", "^nil"}] = ecto_diffs(src, @coalesce)
    end

    test "a dropped fallback cannot leave nil as the whole condition" do
      # A join reads a written `on: nil` as no condition (`on: true`), and a woven one as
      # SQL's NULL, so the mutant that ran joined no rows where its report joined all.
      for clause <- [
            ~s|join: c in "comments", on: coalesce(nil, p.id == c.post_id)|,
            "where: coalesce(nil, p.published)",
            "group_by: p.id, having: coalesce(nil, p.published)"
          ],
          delivery <- [:auto, :static] do
        opts = [mutators: [{Mutare.Ecto, condition_delivery: delivery, families: [:coalesce]}]]
        assert assert_builds(query(clause), & &1.q(), opts) == []
      end

      # Beneath the root a `nil` is an operand like any other.
      src = query("where: not coalesce(nil, p.published)")
      assert [{"coalesce(nil, p.published)", "nil"}] = ecto_diffs(src, @coalesce)
    end

    test "a projection stays an expression, even in a list" do
      for projection <- [
            "coalesce(:active, p.title)",
            "[coalesce(nil, p.views), p.views + 1]",
            "[p.id, coalesce(false, p.published)]"
          ] do
        src = query("select: #{projection}")
        assert assert_builds(src, & &1.q(), @coalesce) == []
      end

      for projection <- ["coalesce(nil, p.views)", "{p.id, coalesce(false, p.published)}"] do
        assert [_drop] = assert_builds(query("select: #{projection}"), & &1.q(), @coalesce)
      end
    end

    test "an ordering or partition term cannot become a shorthand field" do
      for clause <- [
            "order_by: coalesce(false, p.published)",
            "order_by: [asc: coalesce(nil, p.views)]",
            "select: over(row_number(), partition_by: coalesce(false, p.published))",
            "select: over(row_number(), order_by: [desc: coalesce(true, p.published)])"
          ] do
        assert assert_builds(query(clause), & &1.q(), @coalesce) == []
      end
    end
  end

  # A stage drop is diffed over the pipe up to the stage and collapses to the pipe upstream of
  # it: the stage's text is in the original and gone from the replacement.
  defp stage_dropped?(diffs, stage),
    do:
      Enum.any?(diffs, fn {original, mutated} -> original =~ stage and not (mutated =~ stage) end)

  describe "window functions (windows/over)" do
    test "bucket counts and row numbers stay positive, while lag still reaches zero" do
      for {call, alternatives} <- [
            {"ntile(2)", ["1", "3"]},
            {"nth_value(p.views, 1)", ["2"]},
            {"lag(p.views, 1)", ["0", "2"]}
          ] do
        src = """
        defmodule Q do
          import Ecto.Query
          def q do
            rank = dynamic([p], over(#{call}, order_by: p.id))
            from p in MyApp.Post, select: ^rank
          end
        end
        """

        sites = assert_builds(src, & &1.q(), @all)
        assert Enum.sort(Enum.map(sites, & &1.mutated_code)) == alternatives
      end
    end

    test "no mutant puts a written count below one, pinned or computed from written integers" do
      opts = [mutators: [:integer, :arithmetic, {Mutare.Ecto, families: :all}]]

      for {call, expected} <- [
            # A pinned literal is core's to mutate, through the island.
            {"ntile(^1)", [{"1", "2"}]},
            {"nth_value(p.views, ^1)", [{"1", "2"}]},
            {"ntile(^(1 + 1))", [{"1", "0"}, {"1", "0"}, {"1", "2"}, {"1", "2"}]},
            # Query-side arithmetic over written integers: the value is what counts, so a
            # literal may reach zero (`1 + 0`) where the swapped operator may not (`1 - 1`).
            {"nth_value(p.views, 1 + 1)", [{"1", "0"}, {"1", "0"}, {"1", "2"}, {"1", "2"}]},
            {"ntile(2 - 1)", [{"1", "0"}, {"2", "3"}, {"2 - 1", "2 + 1"}]},
            {"ntile(3 - ^1)",
             [{"1", "0"}, {"1", "2"}, {"3", "2"}, {"3", "4"}, {"3 - ^1", "3 + ^1"}]},
            # What a variable takes part in is not a written constant: core's mutants stand.
            {"ntile(^(n - 1))", [{"1", "0"}, {"1", "2"}, {"n - 1", "n + 1"}]},
            # An offset may be zero.
            {"lag(p.views, ^1)", [{"1", "0"}, {"1", "2"}]}
          ] do
        src = """
        defmodule Q do
          import Ecto.Query
          def q(n) do
            rank = dynamic([p], over(#{call}, order_by: p.id))
            from p in MyApp.Post, select: ^%{rank: rank, n: n}
          end
        end
        """

        sites = assert_builds(src, & &1.q(3), opts)
        assert Enum.sort(for s <- sites, do: {s.original_code, s.mutated_code}) == expected, call
      end
    end

    test "a count's floor holds in a select and an order_by, in both spellings" do
      opts = [mutators: [{Mutare.Ecto, families: [:arithmetic]}]]

      for {query, expected} <- [
            {"from p in MyApp.Post, select: over(nth_value(p.views, 1 + 1), order_by: p.id)", []},
            {"from p in MyApp.Post, order_by: over(ntile(0 + 1), order_by: p.id)", []},
            {"MyApp.Post |> select([p], over(ntile(2 - 1), order_by: p.id))", ["2 + 1"]},
            {"from p in MyApp.Post, where: p.id in subquery(from c in MyApp.Post, select: over(ntile(1 + 1), order_by: c.id))",
             []}
          ] do
        src = "defmodule Q do\n  import Ecto.Query\n  def q, do: #{query}\nend"
        assert Enum.map(assert_builds(src, & &1.q(), opts), & &1.mutated_code) == expected
      end
    end

    test "a count is read only as the function of an over, outside a pin" do
      opts = [mutators: [:integer, {Mutare.Ecto, families: :all}]]

      ones = fn condition ->
        src = """
        defmodule Q do
          import Ecto.Query
          def ntile(n), do: n
          def q, do: from(p in MyApp.Post, where: #{condition})
        end
        """

        sites = assert_builds(src, & &1.q(), opts)
        Enum.sort(for s <- sites, s.original_code == "1", do: s.mutated_code)
      end

      # Inside a pin, `ntile(1)` calls an Elixir function, which may well take zero.
      assert ones.("p.id == ^ntile(1)") == ["0", "2"]

      # A query built inside a pin keeps the floor through its own walk.
      assert ones.("^dynamic([p], over(ntile(1), order_by: p.id) > 5)") == ["2"]
    end

    test "a windows: definition and a named-window over/2 are left untouched" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            windows: [w: [partition_by: p.user_id, order_by: p.views]],
            select: %{id: p.id, rank: over(row_number(), :w)}
        end
      end
      """

      # The window definition is DSL data of an unhosted clause key (kept raw), the window
      # *name* is structural, and `row_number()` has no principled swap — nothing to mutate.
      assert ecto_diffs(src, @all) == []
      assert_compiles(src, @all)
    end

    test "an aggregate inside an inline over/2 gets its swap; the partition definition stays" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            select: %{total: over(sum(p.views), partition_by: p.user_id, order_by: p.views)}
        end
      end
      """

      assert {"sum(p.views)", "avg(p.views)"} in ecto_diffs(src, @all)

      assert_compiles(src, @all)
    end
  end

  describe "CTEs (with_cte / recursive_ctes)" do
    @cte_src """
    defmodule Q do
      import Ecto.Query

      def q do
        popular = from(p in MyApp.Post, where: p.views > 10)

        MyApp.Post
        |> recursive_ctes(true)
        |> with_cte("popular", as: ^popular)
        |> join(:inner, [p], c in "popular", on: c.id == p.id)
        |> where([p, c], p.views > 5)
      end
    end
    """

    test "the CTE's interior query is mutated where it is built, and each stage drops" do
      diffs = ecto_diffs(@cte_src, @all)

      # The CTE interior is an ordinary query expression — full comparison/literal treatment.
      assert {"p.views > 10", "p.views >= 10"} in diffs
      assert {"10", "11"} in diffs

      # Pipeline stages drop one at a time — the CTE attachment, the join, and the where — each
      # diffed over the pipe up to it, collapsing to the pipe upstream of it.
      assert stage_dropped?(diffs, ~s|with_cte("popular", as: ^popular)|)
      assert stage_dropped?(diffs, ~s|join(:inner, [p], c in "popular", on: c.id == p.id)|)
      assert stage_dropped?(diffs, "where([p, c], p.views > 5)")

      # The join's on: condition and the outer where are mutated as usual; the recursive_ctes
      # toggle is never touched (flipping the flag is a broken query, not a mutant).
      assert {"c.id == p.id", "c.id != p.id"} in diffs
      assert {"p.views > 5", "p.views >= 5"} in diffs
      refute Enum.any?(mutated(diffs), &(&1 =~ "recursive_ctes(false)"))
    end

    test "the CTE metamutant compiles (a dropped with_cte surfaces at runtime, not build time)" do
      assert_compiles(@cte_src, @all)
    end
  end

  describe "field/2 dynamic column access" do
    test "the column-name atom is structural — never mutated, even with :atom_literal on" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(col) do
          from p in MyApp.Post,
            where: field(p, :views) > 10 and field(p, ^col) < 100
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      # `field(p, :mutare)` would be a wrong (usually nonexistent) column, not a live mutant.
      refute Enum.any?(mutated(diffs), &(&1 =~ ":mutare"))

      # Both comparisons still swap around the field accesses, static and pinned alike.
      assert {"field(p, :views) > 10", "field(p, :views) >= 10"} in diffs

      assert {"field(p, ^col) < 100", "field(p, ^col) <= 100"} in diffs

      assert {"field(p, :views) > 10 and field(p, ^col) < 100",
              "field(p, :views) > 10 or field(p, ^col) < 100"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "selected_as select aliases" do
    @selected_as_src """
    defmodule Q do
      import Ecto.Query

      def q do
        from p in MyApp.Post,
          group_by: p.user_id,
          select: %{user: p.user_id, total: selected_as(sum(p.views), :total)},
          having: selected_as(:total) > 2
      end
    end
    """

    test "the alias name is structural in both arities; the aggregate and comparison still swap" do
      diffs = ecto_diffs(@selected_as_src, @all)

      # `selected_as(:mutare)` would reference an unknown alias — structural, never mutated.
      refute Enum.any?(mutated(diffs), &(&1 =~ ":mutare"))

      # The hosted having condition swaps around the alias reference…
      assert {"selected_as(:total) > 2", "selected_as(:total) >= 2"} in diffs
      assert {"2", "3"} in diffs

      # …and the select-side aggregate swaps inside the alias definition (reported at the swapped
      # call's own node — the walk stamps node-level attribution).
      assert {"sum(p.views)", "avg(p.views)"} in diffs

      assert_compiles(@selected_as_src, @all)
    end
  end

  describe "named bindings as structural names (as/parent_as)" do
    test "a correlated-subquery condition swaps; binding names are never mutated" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from u in MyApp.User,
            as: :u,
            where: as(:u).age > 21 and
                     exists(from p in MyApp.Post, where: p.user_id == parent_as(:u).id)
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      # `as(:mutare)`/`parent_as(:mutare)` are unknown-binding errors, not mutants.
      refute Enum.any?(mutated(diffs), &(&1 =~ ":mutare"))

      assert {"as(:u).age > 21", "as(:u).age >= 21"} in diffs

      assert {"exists(from(p in MyApp.Post, where: p.user_id == parent_as(:u).id))",
              "not exists(from(p in MyApp.Post, where: p.user_id == parent_as(:u).id))"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "JSON access" do
    @json_src """
    defmodule Q do
      import Ecto.Query

      def q do
        from p in MyApp.Post,
          where: p.title["meta"]["kind"] == "news",
          select: json_extract_path(p.title, ["a", "b"])
      end
    end
    """

    test "path keys are data under the opt-in :string_literal arm (off by default)" do
      # Default configuration: the string arms are opt-in, so only the operator swap and the
      # clause drop fire — no path key (or comparison value) is touched.
      default_diffs = ecto_diffs(@json_src)

      assert {~s|p.title["meta"]["kind"] == "news"|, ~s|p.title["meta"]["kind"] != "news"|} in default_diffs

      refute Enum.any?(mutated(default_diffs), &(&1 =~ "mutare"))

      # With :string_literal enabled, a bracket key mutates like any in-fragment string — the
      # mutant selects a different JSON path, which differs exactly on rows carrying the
      # original key (killable, though noisy — why the arm is opt-in).
      all_diffs = ecto_diffs(@json_src, @all)

      assert {"\"meta\"", "\"mutare\""} in all_diffs

      assert {"\"news\"", "\"mutare\""} in all_diffs

      assert_compiles(@json_src, @all)
    end

    test "a json_extract_path select value is left raw (select paths are not conditions)" do
      diffs = ecto_diffs(@json_src, @all)

      # Positive control: the `where` condition mutates, so `diffs` is non-empty and the transform
      # actually ran — otherwise the guard below would hold vacuously.
      assert {~s|p.title["meta"]["kind"] == "news"|, ~s|p.title["meta"]["kind"] != "news"|} in diffs

      # The `select` path is never a condition, so no recorded mutation is sourced from it: the
      # `json_extract_path(...)` projection appears on neither side of any diff.
      refute Enum.any?(diffs, fn {original, mutated} ->
               original =~ "json_extract_path" or mutated =~ "json_extract_path"
             end)
    end
  end

  describe "filter/2 on aggregates" do
    test "the filter condition and the outer comparison both swap" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            group_by: p.user_id,
            having: filter(count(p.id), p.views > 10) > 5,
            select: p.user_id
        end
      end
      """

      diffs = ecto_diffs(src)

      assert {"p.views > 10", "p.views >= 10"} in diffs

      assert {"filter(count(p.id), p.views > 10) > 5", "filter(count(p.id), p.views > 10) >= 5"} in diffs

      assert {"5", "6"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "values/2 lists" do
    @values_src """
    defmodule Q do
      import Ecto.Query

      def q do
        from v in values([%{id: 1, views: 10}], %{id: :integer, views: :integer}),
          where: v.views > 5,
          select: v.id
      end
    end
    """

    test "the entries and types stay raw; the query around them mutates as usual" do
      diffs = ecto_diffs(@values_src, @all)

      assert {"5", "6"} in diffs
      assert {"v.views > 5", "v.views >= 5"} in diffs

      # The VALUES data is the skipped source position: no recorded mutation is sourced from inside
      # it (a descent would surface `{"10", "11"}`, `{"1", "2"}`, or a `:integer` → `:mutare` swap)…
      refute Enum.any?(diffs, fn {original, _m} -> original in ["1", "10", ":integer"] end)

      # …and the call survives verbatim in the rendered metamutant.
      assert metamutant(@values_src, @all) =~
               "values([%{id: 1, views: 10}], %{id: :integer, views: :integer})"
    end

    test "core mutators do not splice into the values/2 DSL arguments (no poisoned build)" do
      opts = [mutators: [:builtins, {Mutare.Ecto, repo: MyApp.Repo, families: :all}]]
      diffs = diffs(@values_src, opts)

      # Core's only contribution is the whole-def return-value family; nothing reaches inside
      # the values(...) data, and the single build stays healthy.
      core = Enum.reject(diffs, fn {mutator, _o, _m} -> mutator == :ecto end)
      # Core *does* contribute (the return-value family), so the "and nothing else" guarantee
      # below isn't vacuously true on an empty list.
      assert Enum.any?(core, fn {mutator, _o, _m} -> mutator == :return_value end)
      assert Enum.all?(core, fn {mutator, _o, _m} -> mutator == :return_value end)

      assert_compiles(@values_src, opts)
    end
  end

  describe "update queries (update_all/delete_all)" do
    @update_src """
    defmodule Q do
      import Ecto.Query

      def bump do
        from(p in MyApp.Post,
          where: p.views > 10,
          update: [inc: [views: 1], set: [published: true]]
        )
        |> MyApp.Repo.update_all([])
      end

      def wipe do
        from(p in MyApp.Post, where: p.views < 1) |> MyApp.Repo.delete_all()
      end
    end
    """

    test "the filters mutate; the update: instructions stay raw" do
      diffs = ecto_diffs(@update_src, @all)

      assert {"p.views > 10", "p.views >= 10"} in diffs
      assert {"p.views < 1", "p.views <= 1"} in diffs

      # The update instructions are write *payload*, not a filter — every mutant keeps them
      # verbatim (an inc/set literal bump would mutate what gets written, a mutation family
      # this plugin deliberately does not own at the DSL level).
      update_instr = "update: [inc: [views: 1], set: [published: true]]"

      for {_original, m} <- diffs, m =~ "update:" do
        assert m =~ update_instr
      end

      assert_compiles(@update_src, @all)
    end

    test "update_all/delete_all themselves are not persistence-swap targets" do
      # :persistence rewrites insert/update/delete (the changeset path, where apply_action is
      # a faithful dry-run). update_all/delete_all have no changeset to apply — no swap.
      refute Enum.any?(ecto_diffs(@update_src, @all), fn {_o, m} -> m =~ "apply_action" end)
    end
  end

  describe "cross and lateral joins" do
    @lateral_src """
    defmodule Q do
      import Ecto.Query

      def q do
        from p in MyApp.Post,
          as: :p,
          cross_join: u in MyApp.User,
          inner_lateral_join:
            t in subquery(
              from(p2 in MyApp.Post,
                where: p2.user_id == parent_as(:p).user_id,
                select: p2.views
              )
            ),
          as: :t,
          where: p.views > 1
      end
    end
    """

    test "cross/lateral joins get no join-type swap even under the widest dialects" do
      diffs = ecto_diffs(@lateral_src, @all)
      mutated = mutated(diffs)

      # A cross join has no on-condition to preserve across an inner↔left flip, and a lateral
      # join's laterality is not a cardinality knob — neither key swaps.
      refute Enum.any?(mutated, &(&1 =~ "left_join:"))
      refute Enum.any?(mutated, &(&1 =~ "left_lateral_join:"))

      # The ordinary where still mutates.
      assert {"p.views > 1", "p.views >= 1"} in diffs

      assert_compiles(@lateral_src, @all)
    end

    @cross_lateral_src """
    defmodule Q do
      import Ecto.Query

      def q do
        from p in MyApp.Post,
          as: :p,
          cross_lateral_join:
            c in subquery(
              from(p2 in MyApp.Post,
                where: p2.user_id == parent_as(:p).user_id,
                select: %{views: p2.views}
              )
            ),
          where: c.views > 1
      end
    end
    """

    test "a cross_lateral_join contributes its binding to the woven dynamic" do
      # Every join kind Ecto spells out as a `from` key must carry `:join_binding`, or the
      # host re-declares a short binding list and the woven `dynamic/2` references an unbound
      # variable — a *build* failure that poisons every mutant in the file, not one dead mutant.
      diffs = ecto_diffs(@cross_lateral_src, @all)

      assert {"c.views > 1", "c.views >= 1"} in diffs

      # Laterality is still not a cardinality knob: the key itself never swaps.
      refute Enum.any?(mutated(diffs), &(&1 =~ "cross_join:"))

      assert_compiles(@cross_lateral_src, @all)
    end
  end

  describe "hints and prefixes" do
    test "hints:/prefix:/{prefix, Schema} are untouched even with the string arm on" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            hints: ["INDEXED BY posts_idx"],
            prefix: "main",
            where: p.views > 1
        end

        def q2 do
          from p in {"legacy_posts", MyApp.Post}, where: p.views > 1
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # Hint text, prefix names, and the source-table override are all structural SQL naming;
      # a mutated one is a broken query, never a live mutant.
      for m <- mutated do
        refute m =~ "mutare"

        if m =~ "hints:", do: assert(m =~ "INDEXED BY posts_idx")
        if m =~ "prefix:", do: assert(m =~ "prefix: \"main\"")
        if m =~ "legacy", do: assert(m =~ "{\"legacy_posts\", MyApp.Post}")
      end

      assert {"p.views > 1", "p.views >= 1"} in diffs
      assert_compiles(src, @all)
    end
  end

  describe "subqueries in expression position" do
    test "value-wrapper subqueries (all/any/subquery) mutate the outer operator AND the interior" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            where: p.views >= all(from p2 in MyApp.Post, select: max(p2.views))
        end

        def q2 do
          from p in MyApp.Post,
            where: p.views < any(from p2 in MyApp.Post, where: p2.views > 5, select: p2.views)
        end

        def q3 do
          from p in MyApp.Post,
            where: p.views > subquery(from p2 in MyApp.Post, select: avg(p2.views))
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # The outer operator still swaps (unchanged).
      assert Enum.any?(mutated, &(&1 =~ "p.views > all("))
      assert Enum.any?(mutated, &(&1 =~ "p.views <= any("))
      assert Enum.any?(mutated, &(&1 =~ "p.views >= subquery("))

      # Under a value-wrapper the projected `select` IS the observed value, so its aggregate swaps
      # now surface — `max`→`min` under `all`, `avg`→`sum` under `subquery`.
      assert Enum.any?(mutated, &(&1 =~ "min(p2.views)"))
      assert Enum.any?(mutated, &(&1 =~ "sum(p2.views)"))

      # …and the interior `where` condition mutates too — a row-set change every wrapper observes.
      assert Enum.any?(mutated, &(&1 =~ "p2.views >= 5"))

      # A value-wrapper's `subquery(from …)` interior (q3) is reached by ordinary `Fragment.lift`
      # descent into the inner `from` — and **only** that path, never also the `:existence` unwrap.
      # So every interior mutant is recorded exactly once; a lifted confinement would double it.
      assert Enum.count(mutated, &(&1 =~ "sum(p2.views)")) == 1

      assert_compiles(src, @all)
    end

    test "an exists interior mutates its condition/filter, but not its (unobserved) select" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from u in MyApp.User,
            as: :u,
            where: exists(from p in MyApp.Post, where: p.views > 10, select: max(p.views))
        end

        def q2 do
          from u in MyApp.User,
            as: :u,
            where:
              exists(
                from p in MyApp.Post,
                  group_by: p.user_id,
                  having: sum(p.views) > 10
              )
        end

        def q3 do
          from u in MyApp.User,
            as: :u,
            where:
              exists(
                subquery(
                  from p2 in MyApp.Post,
                    where: p2.views > 7,
                    select: max(p2.views)
                )
              )
        end

        def q4 do
          from u in MyApp.User,
            as: :u,
            where:
              not exists(
                subquery(
                  from p3 in MyApp.Post,
                    where: p3.views < 4,
                    select: max(p3.views)
                )
              )
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # The whole-predicate polarity flip (unchanged).
      assert Enum.any?(mutated, &(&1 =~ ~r/\Anot exists\(from/))

      # The inner `where` condition mutates — a row-set change EXISTS observes…
      assert Enum.any?(mutated, &(&1 =~ "p.views >= 10"))
      assert Enum.any?(mutated, &(&1 == "11"))
      assert Enum.any?(mutated, &(&1 == "p2.views >= 7"))

      # …including through a `not exists` wrapper: the interior still mutates, each mutant
      # re-wrapped in the whole `not exists(subquery(…))` predicate.
      assert Enum.any?(
               mutated,
               &(&1 == "p3.views <= 4")
             )

      # …and each is produced **exactly once**: the `:existence` unwrap of `subquery(from …)` must
      # not double up with the ordinary value-wrapper descent (the whole reason the unwrap is
      # confined to existence mode). A double-produced interior would record the same mutant twice.
      assert Enum.count(mutated, &(&1 =~ "p2.views >= 7")) == 1
      assert Enum.count(mutated, &(&1 =~ "p3.views <= 4")) == 1

      # …and an inner `having` condition uses the full hosted condition catalog, including
      # aggregate swaps, not just `Fragment`'s operator/literal swaps.
      assert Enum.any?(mutated, &(&1 == "avg(p.views)"))
      # …as does dropping the inner filter entirely (the `where` gone, the rest kept).
      assert {"p.views > 10", ""} in ecto_diffs(src, @all)

      # But EXISTS observes only whether a row comes back, and an aggregate swapped for an
      # aggregate returns the same number of rows — equivalent, so pruned. No `min`.
      refute Enum.any?(mutated, &(&1 =~ "min(p.views)"))
      refute Enum.any?(mutated, &(&1 =~ "min(p2.views)"))
      refute Enum.any?(mutated, &(&1 =~ "min(p3.views)"))

      assert_compiles(src, @all)
    end

    test "an outer join-type swaps under a subquery wrapper" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from u in MyApp.User,
            where:
              exists(
                from p in MyApp.Post,
                  left_join: c in MyApp.Post,
                  on: c.user_id == p.user_id,
                  where: p.views > 0
              )
        end
      end
      """

      mutated = mutated(ecto_diffs(src, @all))

      # The subquery's own join is a row-set knob EXISTS observes — outer→inner surfaces.
      assert Enum.any?(mutated, &(&1 =~ "inner_join:"))

      assert_compiles(src, @all)
    end

    test "subquery interiors nest — an exists inside a subquery's own where still mutates" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from u in MyApp.User,
            as: :u,
            where:
              exists(
                from p in MyApp.Post,
                  where: exists(from c in MyApp.Post, where: c.views > 3)
              )
        end
      end
      """

      mutated = mutated(ecto_diffs(src, @all))

      # The doubly-nested condition mutates — the recursion re-enters Fragment at each level.
      assert Enum.any?(mutated, &(&1 =~ "c.views >= 3"))

      assert_compiles(src, @all)
    end

    test "a pin inside a subquery's condition is sub-contracted to core (not the SQL catalog)" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(threshold) do
          from u in MyApp.User,
            as: :u,
            where: exists(from p in MyApp.Post, where: p.views > ^(threshold + 1))
        end

        def q2(wrapped) do
          from u in MyApp.User,
            as: :u,
            where: exists(subquery(from p in MyApp.Post, where: p.views > ^(wrapped + 1)))
        end
      end
      """

      # With core's own families in play, the pin's *interior* Elixir (`threshold + 1`) is mutated
      # by core (arithmetic), delivered through the host's weave — while the SQL `>` stays ours.
      opts = [mutators: [:builtins, {Mutare.Ecto, repo: MyApp.Repo, families: :all}]]
      all_mutated = for {_mutator, _original, m} <- diffs(src, opts), do: m

      assert Enum.any?(all_mutated, &(&1 =~ "threshold - 1"))
      assert Enum.any?(all_mutated, &(&1 == "wrapped - 1"))

      # The wrapped pin's island is sub-contracted exactly once — the `:existence` unwrap does not
      # also re-surface it through the value-wrapper descent path.
      assert Enum.count(all_mutated, &(&1 =~ "wrapped - 1")) == 1
      assert_compiles(src, opts)
    end

    test "a pin inside a value-wrapper's select is sub-contracted to core; under exists it is not" do
      value_src = """
      defmodule Q do
        import Ecto.Query

        def q(bump) do
          from p in MyApp.Post,
            where: p.views < any(from p2 in MyApp.Post, select: p2.views + ^(bump + 1))
        end
      end
      """

      exists_src = """
      defmodule Q do
        import Ecto.Query

        def q(bump) do
          from u in MyApp.User,
            where: exists(from p in MyApp.Post, select: p.views + ^(bump + 1), where: p.views > 0)
        end
      end
      """

      opts = [mutators: [:builtins, {Mutare.Ecto, repo: MyApp.Repo, families: :all}]]
      value_mutated = for {_m, _o, mut} <- diffs(value_src, opts), do: mut
      exists_mutated = for {_m, _o, mut} <- diffs(exists_src, opts), do: mut

      # Under a value-wrapper the projected select IS observed: its SQL `+` swaps (ours), and its
      # pin interior (`bump + 1`) is sub-contracted to core (arithmetic), both through the weave.
      assert Enum.any?(value_mutated, &(&1 =~ "p2.views - "))
      assert Enum.any?(value_mutated, &(&1 =~ "bump - 1"))

      # Under exists the select is unobserved — neither the SQL swap nor the pin sub-contract fires
      # (a pin mutant there would be equivalent); the observed inner `where` still mutates.
      refute Enum.any?(exists_mutated, &(&1 =~ "bump - 1"))
      refute Enum.any?(exists_mutated, &(&1 =~ "p.views - "))
      assert Enum.any?(exists_mutated, &(&1 =~ "p.views >= 0"))

      assert_compiles(value_src, opts)
      assert_compiles(exists_src, opts)
    end

    test "a subquery source is mutated where the query is built, not inline" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          base = from p in MyApp.Post, where: p.views > 10
          from s in subquery(base), select: s.id
        end

        def q2 do
          from s in subquery(from p in MyApp.Post, where: p.views > 100), select: s.id
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # `base` is an ordinary from — fully mutated where it is built…
      assert {"p.views > 10", "p.views >= 10"} in diffs
      # …while the inline subquery source sits inside the from's skipped source position, so
      # its interior is out of reach. (The from-source is routed :raw wholesale; the idiomatic
      # build-then-wrap form above is how a subquery's interior earns mutants.)
      refute Enum.any?(mutated, &(&1 =~ "p.views >= 100"))
      refute Enum.any?(mutated, &(&1 =~ "p.views > 101"))

      assert_compiles(src, @all)
    end
  end

  describe "query manipulation functions" do
    test "exclude/2 and has_named_binding?/2 are not mutation targets" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(base) do
          base |> exclude(:order_by) |> exclude(:limit)
        end

        def q2(base) do
          if has_named_binding?(base, :p), do: base, else: from(p in base, as: :p)
        end
      end
      """

      # Mutating exclude's clause-name atom would silently stop excluding — a plausible but
      # structural change; the plugin leaves query-manipulation functions alone.
      assert ecto_diffs(src) == []
      assert_compiles(src, @all)
    end
  end

  describe "dynamic composition" do
    test "a dynamic built from other dynamics swaps its connective; each leaf swaps too" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(min, max) do
          d1 = dynamic([p], p.views > ^min)
          d2 = dynamic([p], p.views < ^max)
          combined = dynamic([p], ^d1 and ^d2)
          from p in MyApp.Post, where: ^combined
        end
      end
      """

      diffs = ecto_diffs(src)

      # Each reported at the mutated expression (the walk's anchor), delivered as its whole call.
      assert {"^d1 and ^d2", "^d1 or ^d2"} in diffs
      assert {"p.views > ^min", "p.views >= ^min"} in diffs
      assert {"p.views < ^max", "p.views <= ^max"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "union_all" do
    test "union/union_all get no combination swap (no principled complement) but filters mutate" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          recent = from p in MyApp.Post, where: p.views > 100
          from(p in MyApp.Post, where: p.published == true, union_all: ^recent)
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      refute Enum.any?(mutated, &(&1 =~ "union:"))
      refute Enum.any?(mutated, &(&1 =~ "except"))
      refute Enum.any?(mutated, &(&1 =~ "intersect"))

      assert {"p.views > 100", "p.views >= 100"} in diffs
      assert {"p.published == true", "p.published != true"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "interpolated whole clauses" do
    test "an interpolated order_by keyword list is core's business, not the plugin's" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post, order_by: ^[asc: :views, desc: :id]
        end
      end
      """

      assert ecto_diffs(src, @all) == []
      assert_compiles(src, @all)
    end
  end

  describe "map/2 and struct/2 selects" do
    test "field-list selects are shape declarations — nothing to mutate" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post, select: map(p, [:id, :views])
        end

        def q2 do
          from p in MyApp.Post, select: struct(p, [:id, :title])
        end
      end
      """

      assert ecto_diffs(src, @all) == []
      assert_compiles(src, @all)
    end
  end

  describe "fragment interpolation helpers (identifier/literal/splice)" do
    # `identifier/1` is Ecto 3.13+ (see `test_helper.exs`).
    @tag needs_ecto: "~> 3.13"
    test "the helper calls stay raw while the surrounding condition mutates" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(col, vals) do
          from p in MyApp.Post,
            where: fragment("? > 10", identifier(^col)) and
                     fragment("? IN ?", p.views, splice(^vals)),
            select: fragment("count(?)", literal(^col))
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # Connective swap between the fragments; the fragments themselves (template + helper
      # pins) are untouched — the template is structural and the pins are core's islands.
      assert {~s|fragment("? > 10", identifier(^col)) and\n  fragment("? IN ?", p.views, splice(^vals))|,
              ~s|fragment("? > 10", identifier(^col)) or\n  fragment("? IN ?", p.views, splice(^vals))|} in diffs

      for m <- mutated do
        if m =~ "identifier", do: assert(m =~ "identifier(^col)")
        if m =~ "splice", do: assert(m =~ "splice(^vals)")
      end

      assert_compiles(src, @all)
    end
  end

  describe "keyword-form fragment" do
    test "the keyword grammar is the fragment's own — its interior stays raw" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            where: fragment(title: [foo: "bar"]) == true
        end
      end
      """

      diffs = ecto_diffs(src, @all)
      mutated = mutated(diffs)

      # Only the surrounding condition mutates (the == swap and, under the opt-in arm, the
      # boolean flip) — never the "bar" inside the fragment's private keyword grammar.
      assert {~s|fragment(title: [foo: "bar"]) == true|,
              ~s|fragment(title: [foo: "bar"]) != true|} in diffs

      refute Enum.any?(mutated, &(&1 =~ "foo: \"\""))
      refute Enum.any?(mutated, &(&1 =~ "foo: \"mutare\""))

      assert_compiles(src, @all)
    end
  end

  describe "type/2 with composite types" do
    test "a composite cast type is structural whatever its shape" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(ids, min) do
          from p in MyApp.Post,
            where: p.id in type(^ids, {:array, :integer}) and p.views > type(^min, :integer)
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      assert {"p.id in type(^ids, {:array, :integer})",
              "p.id not in type(^ids, {:array, :integer})"} in diffs

      assert {"p.views > type(^min, :integer)", "p.views >= type(^min, :integer)"} in diffs

      refute Enum.any?(mutated(diffs), &(&1 =~ ":mutare"))

      assert_compiles(src, @all)
    end
  end

  describe "a membership compared as a value" do
    # Ecto types `in` and `exists` `:any` and `not` `:boolean`, and checks a comparison's
    # operand against the type of the other when the query compiles. SQLite and MySQL run
    # `exists(q) == 1`; a `not` beside the `1` fails the whole build.
    @exists "exists(from(c in MyApp.Post, where: c.id == parent_as(:p).id, select: c.id))"

    test "its polarity is not flipped beside a typed operand" do
      for predicate <- [
            "#{@exists} == 1",
            "1 == #{@exists}",
            "#{@exists} != 1",
            "is_nil(#{@exists} == 1)"
          ],
          delivery <- [:auto, :static] do
        src = query("as: :p, where: #{predicate}")

        sites =
          assert_builds(src, & &1.q(),
            mutators: [{Mutare.Ecto, families: :all, condition_delivery: delivery}]
          )

        refute Enum.any?(sites, &(&1.mutated_code =~ "not exists")), predicate
        # The subquery's own mutants are kept.
        assert Enum.any?(sites, &(&1.mutated_code =~ "c.id != parent_as")), predicate
      end
    end

    test "its polarity still flips where it is the condition, or a connective's operand" do
      for predicate <- [@exists, "#{@exists} and p.views > 1", "p.id in [1, 2] or p.views > 1"] do
        sites = assert_builds(query("as: :p, where: #{predicate}"), & &1.q(), @all)
        assert Enum.any?(sites, &(&1.mutated_code =~ ~r/^not exists|not in/)), predicate
      end
    end
  end

  describe "tuple comparison" do
    test "emptying an IN list of rows yields false without losing the comparison's tuple type" do
      for {fields, rows} <- [
            {"{p.id, p.views}", "[{1, 10}]"},
            {"{p.id, p.views}", "[{1, 10}, {1, 10}]"},
            {"{p.id, p.user_id, p.views}", "[{1, 1, 10}]"}
          ],
          {op, expected} <- [{"in", "false"}, {"not in", "not false"}] do
        predicate = "#{fields} #{op} #{rows}"
        src = query("where: #{predicate}")
        sites = assert_builds(src, & &1.q(), @all)
        assert Enum.any?(sites, &(&1.mutated_code == expected and "element" in &1.variant))
        assert Enum.any?(sites, &(&1.original_code == "10" and &1.mutated_code == "11"))
      end
    end

    test "row membership keeps nonempty drops and changes that preserve the row types" do
      predicate = "{p.id, p.views} in [{coalesce(1, 2), 10}, {^1, 20}]"
      src = query("where: #{predicate}")
      sites = assert_builds(src, & &1.q(), @all)
      assert Enum.count(sites, &("element" in &1.variant)) == 2
      refute Enum.any?(sites, &("coalesce" in &1.variant))
      assert Enum.any?(sites, &(&1.mutated_code == "11"))
    end

    test "changing a nested membership must preserve the type shared by all rows" do
      for op <- ["in", "not in"] do
        predicate = "{p.published, p.views} in [{p.id #{op} [1], 2}, {p.id #{op} [2], 5}]"
        sites = assert_builds(query("where: #{predicate}"), & &1.q(), @all)
        assert Enum.count(sites, &("in" in &1.variant)) == 1
        assert Enum.count(sites, &("element" in &1.variant)) == 4
      end
    end

    test "a tuple compared as a unit is walked: each literal element mutates, and the weave compiles" do
      # Ecto's `{p.views, p.id} > {^min, 1}` (SQL's row-value comparison) is hosted like any
      # condition; the literal element inside the tuple is fragment data, not a cast spec, so it
      # carries its integer mutants — woven behind the same selector as the operator swap.
      src = """
      defmodule Q do
        import Ecto.Query

        def q(min) do
          from p in MyApp.Post,
            where: {p.views, p.id} > {^min, 1}
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      assert {"{p.views, p.id} > {^min, 1}", "{p.views, p.id} >= {^min, 1}"} in diffs
      assert {"1", "2"} in diffs
      assert {"1", "0"} in diffs

      assert_compiles(src, @all)
    end
  end

  describe "group_by/distinct expressions" do
    test "grouping and distinctness declarations drop whole, and are never mutated inside" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            group_by: [p.user_id, fragment("date(?)", p.title)],
            distinct: [asc: p.views],
            select: p.user_id
        end
      end
      """

      # A mutated group key changes every aggregate's meaning at once (a shotgun, not a probe),
      # and DISTINCT ON ordering is tied to the group shape — both values stay raw by design: no
      # literal mutant of the fragment template, no direction flip of the `distinct` ordering.
      # What each clause gets is its whole-clause drop (`Mutare.Ecto.Query`, "Clause drop").
      assert ecto_diffs(src, @all) == [
               {~s|[p.user_id, fragment("date(?)", p.title)]|, ""},
               {"[asc: p.views]", ""}
             ]

      assert_compiles(src, @all)
    end
  end

  describe "preload" do
    test "a pinned preload query mutates where it is built; a join preload rides the join" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          posts_query = from p in MyApp.Post, where: p.published == true, order_by: p.views
          from u in MyApp.User, preload: [posts: ^posts_query]
        end

        def q2 do
          from u in MyApp.User,
            left_join: p in assoc(u, :posts),
            where: p.views > 3,
            preload: [posts: p]
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      # The standalone preload query gets full treatment where it is built…
      assert {"p.published == true", "p.published != true"} in diffs
      # …the join-preload's join narrows kind (now reported clause-level as the join key), and
      # its filter mutates…
      assert {"left_join:", "inner_join:"} in diffs
      assert {"p.views > 3", "p.views >= 3"} in diffs
      # …while the preload declaration itself (which associations to load) stays raw: no diff
      # touches the preload clause on either side.
      refute Enum.any?(diffs, fn {o, m} -> o =~ "preload" or m =~ "preload" end)

      assert_compiles(src, @all)
    end
  end

  describe "bound literal forms" do
    test "hex and underscored bounds bump by value and report the written original" do
      # `AST.int_value` reads the token's *value* (10, 1000); the diff's original side keeps the
      # *written* form, and the weave's baseline branch re-emits the token verbatim — the
      # reads-through-`int_value`/emits-through-`Mutare.AST.literal` convention at the seam.
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            limit: 0x0A,
            offset: 1_000,
            select: p.id
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      assert {"0x0A", "11"} in diffs
      assert {"0x0A", "9"} in diffs
      assert {"1_000", "1001"} in diffs
      assert {"1_000", "999"} in diffs

      mm = metamutant(src, @all)
      assert mm =~ "0x0A"
      assert mm =~ "1_000"

      assert_compiles(src, @all)
    end
  end

  describe "with_ties" do
    test "an unset or default tie mode has no independent drop" do
      for mode <- ["nil", "false"] do
        src = query("order_by: p.id, limit: 5, with_ties: #{mode}")
        opts = [mutators: [{Mutare.Ecto, families: [:clause_drop]}]]
        assert assert_builds(src, & &1.q(), opts) == []
      end
    end

    test "a limit takes every attached option, including an unset tie mode" do
      src = query("order_by: p.id, limit: 5, with_ties: nil, with_ties: true")
      sites = assert_builds(src, & &1.q(), @all)
      drops = for %{original_code: value, mutated_code: ""} <- sites, do: value
      assert Enum.sort(drops) == ["5", "true"]
    end

    test "a later limit replaces the earlier limit's tie mode" do
      src = query("order_by: p.id, limit: 5, with_ties: true, limit: 2")
      opts = [mutators: [{Mutare.Ecto, families: [:clause_drop]}]]
      assert assert_builds(src, & &1.q(), opts) == []
    end

    test "a stage that turns ties off over a limit written without them has no drop" do
      opts = [mutators: [{Mutare.Ecto, families: [:clause_drop]}]]

      for pipeline <- [
            "MyApp.Post |> order_by(:id) |> limit(5) |> with_ties(false)",
            "with_ties(limit(order_by(MyApp.Post, :id), 5), false)",
            "MyApp.Post |> order_by(:id) |> limit(5) |> where([p], p.id > 1) |> with_ties(false)",
            "MyApp.Post |> limit(9) |> with_ties(true) |> limit(5) |> with_ties(false)",
            "from(p in MyApp.Post, order_by: p.id, limit: 5) |> with_ties(false)",
            "from(p in MyApp.Post, order_by: p.id, limit: 5, with_ties: false) |> with_ties(false)",
            "limit(MyApp.Post, 5) |> from(order_by: :id) |> with_ties(false)"
          ] do
        src = "defmodule Q do\n  import Ecto.Query\n  def q, do: #{pipeline}\nend"
        refute stage_dropped?(ecto_diffs(src, opts), "with_ties(false)"), pipeline
        assert_builds(src, & &1.q(), opts)
      end
    end

    test "a tie mode written with a binding declaration is read like one without" do
      opts = [mutators: [{Mutare.Ecto, families: [:clause_drop]}]]

      dropped? = fn pipeline, stage ->
        src = "defmodule Q do\n  import Ecto.Query\n  def q(flag), do: #{pipeline}\nend"
        assert_builds(src, & &1.q(true), opts)
        stage_dropped?(ecto_diffs(src, opts), stage)
      end

      # Ties are on beneath the stage, so turning them off is no restatement.
      for mode <- ["[], true", "[p], true", "[], ^flag"] do
        pipeline = "MyApp.Post |> limit(5) |> with_ties(#{mode}) |> with_ties(false)"
        assert dropped?.(pipeline, "with_ties(false)"), pipeline
      end

      assert dropped?.(
               "with_ties(Ecto.Query.with_ties(limit(MyApp.Post, 5), [], true), [], false)",
               "[], false)"
             )

      # Ties are off beneath it, whichever arity says so or restates it.
      for {pipeline, stage} <- [
            {"MyApp.Post |> limit(5) |> with_ties([], false)", "with_ties([], false)"},
            {"MyApp.Post |> limit(5) |> with_ties([p], false)", "with_ties([p], false)"},
            {"MyApp.Post |> limit(5) |> with_ties([], false) |> with_ties(false)",
             "with_ties(false)"},
            {"MyApp.Post |> limit(9) |> with_ties(true) |> with_ties([], false) |> with_ties(false)",
             "with_ties(false)"}
          ] do
        refute dropped?.(pipeline, stage), pipeline
      end
    end

    test "a stage that may be turning ties off keeps its drop" do
      opts = [mutators: [{Mutare.Ecto, families: [:clause_drop]}]]

      # Ties are on beneath it, or what is beneath it is not written here.
      for {pipeline, stage} <- [
            {"MyApp.Post |> limit(5) |> with_ties(true) |> with_ties(false)", "with_ties(false)"},
            {"MyApp.Post |> limit(5) |> with_ties(^flag) |> with_ties(false)",
             "with_ties(false)"},
            {"from(p in MyApp.Post, limit: 5, with_ties: true) |> with_ties(false)",
             "with_ties(false)"},
            {"from(p in MyApp.Post, limit: 5, with_ties: ^flag) |> with_ties(false)",
             "with_ties(false)"},
            {"q |> with_ties(false)", "with_ties(false)"},
            {"q |> where([p], p.id > 1) |> with_ties(false)", "with_ties(false)"},
            {"from(p in q, order_by: p.id) |> with_ties(false)", "with_ties(false)"},
            # A binding declaration's query is handed over unresolved.
            {"from(p in limit(MyApp.Post, 5), order_by: p.id) |> with_ties(false)",
             "with_ties(false)"},
            {"MyApp.Post |> limit(5) |> exclude(:order_by) |> with_ties(false)",
             "with_ties(false)"},
            {"MyApp.Post |> limit(5) |> with_ties(flag)", "with_ties(flag)"},
            # A later stage replaces this one's mode, which the stage itself cannot see.
            {"MyApp.Post |> limit(5) |> with_ties(true) |> limit(2)", "with_ties(true)"}
          ] do
        src = "defmodule Q do\n  import Ecto.Query\n  def q(q, flag), do: #{pipeline}\nend"
        assert stage_dropped?(ecto_diffs(src, opts), stage), pipeline
      end
    end

    test "dropping a limit takes its with_ties along (the pair is one syntactic unit)" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post,
            order_by: [desc: p.views],
            limit: 3,
            with_ties: true
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      # The bound drop removes the limit — now reported clause-level as the delete of its VALUE.
      # In the metamutant it takes with_ties along (a dangling `with_ties:` fails Ecto's
      # expansion-time adjacency check and would poison the whole build — proven by
      # assert_compiles below).
      assert {"3", ""} in diffs

      # The off-by-one bumps are hosted pin-only (bare-integer diffs), so the limit/with_ties
      # pair — and the whole query — stays intact around the woven selector.
      assert {"3", "4"} in diffs
      assert {"3", "2"} in diffs

      # The single-build net: this exact shape used to fail to compile.
      assert_compiles(src, @all)
    end

    test "a pinned limit with with_ties still drops as a pair and compiles" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q(n) do
          from p in MyApp.Post,
            order_by: [desc: p.views],
            limit: ^n,
            with_ties: true
        end
      end
      """

      # The pinned bound drops as the clause-level delete of its VALUE (`^n`); the metamutant
      # takes with_ties along so the build doesn't dangle a `with_ties:` (proven below).
      assert {"^n", ""} in ecto_diffs(src, @all)

      assert_compiles(src, @all)
    end

    test "the standalone pipe form drops each stage independently and still compiles" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          MyApp.Post
          |> order_by([p], desc: p.views)
          |> limit(3)
          |> with_ties(true)
        end
      end
      """

      diffs = ecto_diffs(src, @all)

      # Standalone with_ties/2 validates at query-build time, not expansion time — so the
      # limit-stage drop compiles (the dangling with_ties mutant dies at runtime instead).
      assert stage_dropped?(diffs, "limit(3)")
      assert stage_dropped?(diffs, "with_ties(true)")

      assert_compiles(src, @all)
    end
  end

  describe "negated conditions" do
    test "a not-wrapped comparison mutates inside the negation without double-wrapping" do
      src = """
      defmodule Q do
        import Ecto.Query

        def q do
          from p in MyApp.Post, where: not (p.views > 10)
        end
      end
      """

      diffs = ecto_diffs(src)

      assert {"p.views > 10", "p.views >= 10"} in diffs
      assert {"10", "11"} in diffs
      refute Enum.any?(mutated(diffs), &(&1 =~ "not not"))

      assert_compiles(src, @all)
    end
  end
end
