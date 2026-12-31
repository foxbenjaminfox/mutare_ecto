defmodule Mutare.Ecto.InterpolationTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  # Interpolation (`^expr`) across the **whole query surface** — the cross-product of "where a
  # pin can appear" × "who owns it". The island sub-contract inside a hosted condition has its
  # own file (`subcontract_test.exs`); this one pins everything *around* it:
  #
  #   * a pin that is a **parameter** outside a hosted condition — a bound (`limit:`/`offset:`),
  #     a shorthand pair value, an update field value — routes `:interpolated`. Core mutates its
  #     interior as it would the same code bound to a variable first;
  #   * a pin Ecto reads as **structure** (`order_by:`, `group_by:`), and a `from`/`join`
  #     source, is whole-value raw — the plugin's catalogs stop at it and core keeps DSL data
  #     raw, so its inline interior is nobody's (a pinned *variable* is mutated upstream where
  #     it is bound, as always);
  #   * a pinned **source** never blocks the machinery around it — the hosted condition still
  #     weaves, and the whole-`from` rewrites re-emit the pin byte-for-byte;
  #   * a bare pin as a **boolean operand** of a hosted condition rides the weave raw while the
  #     condition's own structure (and its other islands) mutate normally.
  #
  # Everything asserts through the public transform (`diffs`/`ecto_diffs`/`metamutant`), with
  # core's builtins in the run so "raw" means *nobody* mutates it — not merely "not the plugin".

  @with_core [mutators: [:builtins, {Mutare.Ecto, repo: MyApp.Repo}]]

  # Every diff (any family) whose original or mutated rendering touches `substring`.
  defp diffs_touching(src, substring) do
    for {mutator, original, mutated} <- diffs(src, @with_core),
        String.contains?(original, substring) or String.contains?(mutated, substring),
        do: {mutator, original, mutated}
  end

  # Core's families without `:return_value`, whose `nil` for a whole query is no queryable to
  # build.
  @building [mutators: [{:builtins, except: [:return_value]}, {Mutare.Ecto, repo: MyApp.Repo}]]

  # The diffs core's families record, the whole-body `:return_value` ones aside.
  defp core_diffs(src, opts \\ @with_core) do
    for {mutator, original, mutated} <- diffs(src, opts),
        mutator not in [:ecto, :return_value],
        do: {mutator, original, mutated}
  end

  describe "a pin that is a parameter is core's, in the pin as written" do
    test "a pinned limit/offset interior, in both spellings" do
      for body <- [
            ~S|from(u in "users", limit: ^(n + 1), offset: ^(page * n), select: u.id)|,
            ~S'"users" |> limit(^(n + 1)) |> offset(^(page * n)) |> select([u], u.id)'
          ] do
        src = """
        defmodule M do
          import Ecto.Query
          def q(n, page), do: #{body}
        end
        """

        assert Enum.sort(core_diffs(src)) == [
                 {:arithmetic, "n + 1", "n - 1"},
                 {:arithmetic, "page * n", "page / n"},
                 {:integer, "1", "0"},
                 {:integer, "1", "2"}
               ]

        # Core's selector sits inside the pin the source wrote; nothing re-pins it.
        assert metamutant(src, @with_core) =~ ~r/\^\(?case mutare_active do/
        refute metamutant(src, @with_core) =~ "^^"

        assert_builds(src, & &1.q(2, 3), @building)
      end
    end

    test "the bound's own drop still fires around the pin, re-emitting it verbatim" do
      src = """
      defmodule M do
        import Ecto.Query
        def q(n), do: from(u in User, limit: ^(n + 1), select: u.id)
      end
      """

      assert {"^(n + 1)", ""} in ecto_diffs(src, @with_core)
      assert_compiles(src, @with_core)
    end

    test "a pinned literal bound is core's integer, not the plugin's bump" do
      src = """
      defmodule M do
        import Ecto.Query
        def q, do: from(u in "users", limit: ^5, select: u.id)
      end
      """

      assert Enum.sort(core_diffs(src)) ==
               [{:integer, "5", "0"}, {:integer, "5", "4"}, {:integer, "5", "6"}]

      assert ecto_diffs(src, @with_core) == [{"^5", ""}]
    end

    test "an overridden pinned bound is left alone: it never reaches the query" do
      # `limit: ^(a + 1)` is replaced at compile time and `a + 1` is never evaluated, so every
      # mutant of it would be equivalent. The effective occurrence keeps its own.
      src = """
      defmodule M do
        import Ecto.Query
        def q(a, b), do: from(u in "users", limit: ^(a + 1), limit: ^(b * 2), select: u.id)
      end
      """

      assert Enum.sort(core_diffs(src)) == [
               {:arithmetic, "b * 2", "b / 2"},
               {:integer, "2", "0"},
               {:integer, "2", "1"},
               {:integer, "2", "3"}
             ]

      assert_builds(src, & &1.q(1, 2), @building)
    end

    test "a pinned shorthand pair value, beside a scalar sibling core pins itself" do
      # The per-pair routing (`{:keyword, …}`): both values are `:interpolated`. The written
      # scalar is mutated and `^`-pinned by core's delivery; the pinned value is descended, its
      # own `^` kept. Every clause that reads a keyword filter, in each spelling it has.
      for body <- [
            ~S|from(u in "users", where: [age: ^(n + 1), active: true], select: [:id])|,
            ~S'"users" |> where(age: ^(n + 1), active: true) |> select([:id])',
            ~S'"users" |> or_where(age: ^(n + 1), active: true) |> select([:id])',
            ~S|from(u in "users", group_by: u.id, having: [age: ^(n + 1), active: true], select: [:id])|,
            ~S'"users" |> group_by([u], u.id) |> having(age: ^(n + 1), active: true) |> select([:id])',
            ~S|from(u in "users", join: p in "posts", on: [user_id: ^(n + 1), published: true], select: [:id])|,
            ~S'join("users", :inner, [u], p in "posts", on: [user_id: ^(n + 1), published: true]) |> select([:id])',
            ~S'"users" |> join(:inner, [u], p in "posts", on: [user_id: ^(n + 1), published: true]) |> select([:id])'
          ] do
        src = """
        defmodule M do
          import Ecto.Query
          def q(n), do: #{body}
        end
        """

        assert Enum.sort(core_diffs(src)) == [
                 {:arithmetic, "n + 1", "n - 1"},
                 {:boolean, "true", "false"},
                 {:integer, "1", "0"},
                 {:integer, "1", "2"}
               ]

        # …and the select field-name atoms stay structural, not sentinel-swapped.
        refute Enum.any?(diffs(src, @with_core), fn {_m, _o, mutated} -> mutated =~ ":mutare]" end)

        assert_builds(src, & &1.q(2), @building)
      end
    end

    test "each update operator routes pinned field values in both spellings" do
      # A field named `nil` must leave both its own pin and its siblings' pins reachable.
      ops = """
      set: [published: true, nil: ^(n * m), views: ^(n + 1)], inc: [likes: ^(n - m)],
      push: [scores: ^(n + m)], pull: [flags: ^false]
      """

      for body <- [
            ~s|from(p in "posts", update: [#{ops}])|,
            ~s|update("posts", [p], #{ops})|,
            ~s'"posts" |> update(#{ops})'
          ] do
        src = """
        defmodule M do
          import Ecto.Query
          def q(n, m), do: #{body}
        end
        """

        assert Enum.sort(core_diffs(src)) == [
                 {:arithmetic, "n * m", "n / m"},
                 {:arithmetic, "n + 1", "n - 1"},
                 {:arithmetic, "n + m", "n - m"},
                 {:arithmetic, "n - m", "n + m"},
                 {:boolean, "false", "true"},
                 {:integer, "1", "0"},
                 {:integer, "1", "2"},
                 {:operand_swap, "n - m", "m - n"}
               ]

        assert_builds(src, & &1.q(5, 2), @building)
      end
    end

    test "pinned update lists and pins inside SQL stay raw beside a pinned field value" do
      src = """
      defmodule M do
        import Ecto.Query
        def q(n) do
          from(p in "posts",
            update: ^[set: [title: "draft"]],
            update: [set: ^[published: true], set: [views: p.views + ^(n + 3)], inc: [likes: ^(n + 1)]]
          )
        end
      end
      """

      assert Enum.sort(core_diffs(src)) == [
               {:arithmetic, "n + 1", "n - 1"},
               {:integer, "1", "0"},
               {:integer, "1", "2"}
             ]

      assert ecto_diffs(src, @with_core) == []
      assert_builds(src, & &1.q(2), @building)
    end

    test "an update field's pinned dynamic still gives its SQL to the plugin" do
      src = """
      defmodule M do
        import Ecto.Query
        def q, do: from(p in "posts", update: [set: [views: ^dynamic([p], p.views + p.id)]])
      end
      """

      assert ecto_diffs(src, @with_core) == [{"p.views + p.id", "p.views - p.id"}]
      assert core_diffs(src) == []
      assert_builds(src, & &1.q(), @building)
    end

    test "the pins mutate once, whatever delivers the conditions beside them" do
      # A woven condition, one rebuilt whole-call (the literal `true` after it), and a keyword
      # filter beside a hosted predicate, which core offers to the host whole: in each, the
      # pinned interiors are core's alone, recorded once.
      for body <- [
            ~S|from(u in "users", where: u.age > 3, limit: ^(n + 1), select: u.id)|,
            ~S|from(u in "users", where: u.age > 3, where: true, limit: ^(n + 1), select: u.id)|,
            ~S|from(u in "users", where: u.age > 3, where: [score: ^(n + 1)], select: u.id)|,
            ~S'"users" |> where([u], u.age > 3) |> where(score: ^(n + 1)) |> select([u], u.id)'
          ] do
        src = """
        defmodule M do
          import Ecto.Query
          def q(n), do: #{body}
        end
        """

        assert Enum.sort(core_diffs(src)) == [
                 {:arithmetic, "n + 1", "n - 1"},
                 {:integer, "1", "0"},
                 {:integer, "1", "2"}
               ]

        assert {"u.age > 3", "u.age >= 3"} in ecto_diffs(src, @with_core)
        assert_builds(src, & &1.q(2), @building)
      end
    end

    test "listed more than once, the plugin still records each of core's mutants once" do
      # The route is core's to follow, once per call, however many entries declare it — unlike
      # the island relay, which one entry must be chosen to make.
      src = """
      defmodule M do
        import Ecto.Query
        def q(n), do: from(u in "users", where: [age: ^(n + 1)], limit: ^(n * 2), select: u.id)
      end
      """

      split = [
        mutators: [
          :builtins,
          {Mutare.Ecto, repo: MyApp.Repo, families: [:bound], as: :paging},
          {Mutare.Ecto, repo: MyApp.Repo}
        ]
      ]

      assert Enum.sort(core_diffs(src, split) -- [{:paging, "^(n * 2)", ""}]) == [
               {:arithmetic, "n * 2", "n / 2"},
               {:arithmetic, "n + 1", "n - 1"},
               {:integer, "1", "0"},
               {:integer, "1", "2"},
               {:integer, "2", "0"},
               {:integer, "2", "1"},
               {:integer, "2", "3"}
             ]
    end
  end

  describe "a pin Ecto reads as structure is whole-value raw" do
    test "pinned order_by/group_by values are whole-value raw" do
      src = """
      defmodule M do
        import Ecto.Query
        def q(ord, cols), do: from(u in User, group_by: ^(cols ++ [:x]), order_by: ^(ord ++ [:y]), select: u.id)
      end
      """

      diffs = diffs(src, @with_core)

      whole_body =
        "from(u in User, group_by: ^(cols ++ [:x]), order_by: ^(ord ++ [:y]), select: u.id)"

      # The transform ran (positive control — without this the exhaustive check below would hold
      # vacuously on an empty diff set, "nothing ran" masquerading as "left raw"), and nothing it
      # produced is sourced from *inside* a pin — no `--`/list mutant of the appends, no literal
      # mutant of the atoms in them. Every diff takes a pin whole: core wrapping the whole `def q`
      # body in its return-value family, and the plugin's drop of the `group_by:` clause, which
      # re-emits the pinned value verbatim as its `original`. (`order_by:` never drops.)
      assert diffs != []

      {drops, rest} = Enum.split_with(diffs, fn {mutator, _o, _m} -> mutator == :ecto end)

      assert drops == [{:ecto, "^(cols ++ [:x])", ""}]

      assert Enum.all?(rest, fn {mutator, original, _mutated} ->
               mutator == :return_value and original == whole_body
             end)

      assert_compiles(src, @with_core)
    end
  end

  describe "a pinned source never blocks the machinery around it" do
    test "a composed plain-variable source still hosts its where and re-emits verbatim" do
      # A `from` source takes no `^` (Ecto rejects `from(u in ^base)` — a composed query is
      # written plain: `from u in base`), so this is the source shape a dynamic `from` uses.
      src = """
      defmodule M do
        import Ecto.Query
        def q(base, min), do: from(u in base, where: u.age > ^(min + 1), select: u.id)
      end
      """

      # The hosted condition mutates normally — the plugin's comparison swap and the relayed
      # island — with the opaque source untouched around them.
      assert {"u.age > ^(min + 1)", "u.age >= ^(min + 1)"} in ecto_diffs(src, @with_core)

      assert {:arithmetic, "min + 1", "min - 1"} in diffs_touching(
               src,
               "min - 1"
             )

      # The whole-`from` filter drop fires around the opaque source, now reported clause-level as
      # the delete of the condition value.
      assert {"u.age > ^(min + 1)", ""} in ecto_diffs(src, @with_core)

      assert_compiles(src, @with_core)
    end

    test "a fragment(...) source's pins are raw while the where still hosts" do
      # The one legal pin-carrying `from` source: a fragment source. Its pins are *source*
      # data (never a hosted condition), so `lo + 1` is nobody's — while the `where:` on the
      # fragment-sourced binding hosts and relays its island exactly as over a schema.
      src = """
      defmodule M do
        import Ecto.Query
        def q(lo, min) do
          from(f in fragment("generate_series(?::integer, 100) as x", ^(lo + 1)),
            where: f.x > ^(min + 1),
            select: f.x
          )
        end
      end
      """

      assert {"f.x > ^(min + 1)", "f.x >= ^(min + 1)"} in ecto_diffs(src, @with_core)

      assert {:arithmetic, "min + 1", "min - 1"} in diffs_touching(
               src,
               "min - 1"
             )

      # The source pin's interior is untouched by every family.
      refute Enum.any?(diffs(src, @with_core), fn {_m, _o, mutated} ->
               mutated =~ "lo - 1" or mutated =~ "lo + 2" or mutated =~ "lo + 0"
             end)

      assert_compiles(src, @with_core)
    end

    test "left_join: p in ^sub with a hosted on: — the weave and the join-type swap coexist" do
      src = """
      defmodule M do
        import Ecto.Query
        def q(sub, min), do: from(u in User, left_join: p in ^sub, on: p.views > ^(min + 1), select: u.id)
      end
      """

      ecto = ecto_diffs(src, @with_core)

      # The on-condition hosts (its own swap + the relayed island)…
      assert {"p.views > ^(min + 1)", "p.views >= ^(min + 1)"} in ecto

      assert {:arithmetic, "min + 1", "min - 1"} in diffs_touching(
               src,
               "min - 1"
             )

      # …while the whole-`from` join-type swap (narrowing `left_join`→`inner_join`) fires around
      # the pinned source, now reported clause-level as the join key only.
      assert {"left_join:", "inner_join:"} in ecto

      assert_compiles(src, @with_core)
    end
  end

  describe "a bare pin as a boolean operand of a hosted condition" do
    test "rides the weave raw while the condition's structure and islands mutate" do
      # `^flag` is a legal boolean operand in Ecto — the host re-emits it inside the woven
      # dynamic. The connective and comparison swaps fire, the sibling pin's island relays,
      # and the flag pin itself is never rewritten (a bare variable, mutated where bound).
      src = """
      defmodule M do
        import Ecto.Query
        def q(flag, n), do: from(u in User, where: u.age > ^(n + 1) or ^flag, select: u.id)
      end
      """

      original = "u.age > ^(n + 1) or ^flag"
      ecto = ecto_diffs(src, @with_core)

      assert {original, "u.age > ^(n + 1) and ^flag"} in ecto
      assert {"u.age > ^(n + 1)", "u.age >= ^(n + 1)"} in ecto

      assert {:arithmetic, "n + 1", "n - 1"} in diffs_touching(
               src,
               "n - 1"
             )

      # Every condition-level mutant carries the flag pin verbatim — except the filter drop,
      # which (now reported clause-level, its `original` the condition itself) legitimately
      # deletes the whole where to `""`.
      assert Enum.all?(diffs(src, @with_core), fn {_m, o, mutated} ->
               o != original or mutated == "" or mutated =~ "^flag"
             end)

      assert_compiles(src, @with_core)
    end
  end

  describe "bindings and islands compose" do
    test "a join-referencing where re-declares [u, p] and relays both islands single-point" do
      # Integration of the two host halves: the binding accumulation (`Host.Bindings`) and the
      # island sub-contract. The woven dynamic re-declares the accumulated binding list, and
      # each pin relays independently — the sibling pin verbatim in every relayed mutant.
      src = """
      defmodule M do
        import Ecto.Query
        def q(lo, hi) do
          from(u in User,
            join: p in Post,
            on: p.user_id == u.id,
            where: u.age > ^(lo + 1) and p.views < ^(hi - 1),
            select: u.id
          )
        end
      end
      """

      islands = diffs_touching(src, "lo") ++ diffs_touching(src, "hi")

      assert {:arithmetic, "lo + 1", "lo - 1"} in islands
      assert {:arithmetic, "hi - 1", "hi + 1"} in islands

      for {site, patched} <- patched_sources(src, @with_core), site.mutator == :arithmetic do
        assert (patched =~ "lo - 1" and patched =~ "hi - 1") or
                 (patched =~ "lo + 1" and patched =~ "hi + 1")
      end

      # The weave re-declares the accumulated bindings for the where's dynamic.
      assert metamutant(src, @with_core) =~ "dynamic([u, p]"

      assert_compiles(src, @with_core)
    end
  end
end
