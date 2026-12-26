defmodule Mutare.Ecto.SourceIslandsRoutingTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  test "a helper that builds a subquery is Elixir even when it shares an aggregate's name" do
    opts = [mutators: [:integer, {Mutare.Ecto, families: :all}]]

    for condition <- [
          "p.id in subquery(sum(42))",
          "p.id == any(sum(42))",
          "p.id == all(subquery(sum(42)))",
          "not exists(sum(42))"
        ] do
      source = """
      defmodule Q do
        import Ecto.Query
        defp sum(n), do: from(x in MyApp.Post, select: x.id, limit: ^n)
        def q, do: from(p in MyApp.Post, where: #{condition})
      end
      """

      # Swapping the helper to avg/1 fails the whole build. Its argument belongs to core.
      sites = assert_builds(source, & &1.q(), opts)
      assert Enum.count(sites, &(&1.mutator == :integer and &1.mutated_code == "43")) == 1
      refute Enum.any?(sites, &(&1.mutator == :ecto and &1.original_code == "42"))
    end
  end

  test "a projection or ordering never swaps an Elixir helper inside a subquery" do
    source = """
    defmodule Q do
      import Ecto.Query
      defp sum(n), do: from(x in MyApp.Post, select: x.id, limit: ^n)
      def q do
        from p in MyApp.Post,
          select: {sum(p.views), subquery(sum(42))},
          order_by: exists(sum(43))
      end
    end
    """

    opts = [mutators: [{Mutare.Ecto, families: [:aggregate]}]]
    assert [{"sum(p.views)", "avg(p.views)"}] == ecto_diffs(source, opts)
    assert_builds(source, & &1.q(), opts)
  end

  test "subquery wrapper arguments preserve written schema and table names" do
    source = """
    defmodule Q do
      import Ecto.Query
      def q do
        from p in MyApp.Post,
          where: exists(MyApp.Post) and exists(subquery({"posts", MyApp.Post})),
          where: p.id in subquery("rows") and exists(:"Elixir.MyApp.Post")
      end
    end
    """

    opts = [mutators: [:alias, :atom, :string, {Mutare.Ecto, families: [:string_literal]}]]
    assert diffs(source, opts) == []
  end

  test "existence pruning treats a nested subquery with a raw route as opaque" do
    source = """
    defmodule Q do
      import Ecto.Query
      def q do
        from p in MyApp.Post,
          where: exists(from r in MyApp.Post,
            select: coalesce(0, subquery(from c in MyApp.Post, select: max(c.views))))
      end
    end
    """

    # The drop takes the nested query out of the projection. Read, that query aggregates only
    # itself, so the drop cannot change whether the EXISTS query returns a row, and is pruned.
    # Held back by the route it may hide an aggregate of the EXISTS query, so the drop stays.
    drop? = fn opts ->
      source
      |> assert_builds(& &1.q(), opts)
      |> Enum.any?(
        &(String.starts_with?(&1.original_code, "coalesce(") and &1.mutated_code == "0")
      )
    end

    assert drop?.(mutators: [Mutare.Ecto], call_routes: [{Ecto.Query, :subquery, 1, :raw}])
    refute drop?.(mutators: [Mutare.Ecto])
  end

  test "a raw route on subquery/1 holds back the query written inside it" do
    source = """
    defmodule Q do
      import Ecto.Query
      def q do
        from p in MyApp.Post,
          where: exists(subquery(from(c in MyApp.Post, where: c.id > 1)))
      end
    end
    """

    whole = "exists(subquery(from(c in MyApp.Post, where: c.id > 1)))"

    # Only the predicate as a whole is mutated: its polarity and its drop.
    routed = [mutators: [Mutare.Ecto], call_routes: [{Ecto.Query, :subquery, 1, :raw}]]
    sites = assert_builds(source, & &1.q(), routed)
    assert sites != []
    assert Enum.all?(sites, &(&1.original_code == whole))

    # Control: unrouted, the interior is reached.
    unrouted = assert_builds(source, & &1.q(), mutators: [Mutare.Ecto])
    assert Enum.any?(unrouted, &(&1.original_code == "c.id > 1"))
  end

  test "an explicit route can keep a subquery producer raw" do
    source = """
    defmodule Q do
      import Ecto.Query
      def build(n), do: from(MyApp.Post, limit: ^n)
      def q, do: from(p in MyApp.Post, where: p.id in subquery(build(42)))
    end
    """

    for route <- [:raw, :skip, :expression] do
      opts = [mutators: [:integer, Mutare.Ecto], call_routes: [{Ecto.Query, :subquery, 1, route}]]
      assert {:integer, "42", "43"} in diffs(source, opts) == (route == :expression)
    end
  end

  test "computed subquery sources honor resolved routes in both spellings" do
    for inner <- ["limit(build(2), 3)", "build(2) |> limit(3)"],
        condition <- ["exists(#{inner})", "p.id in subquery(#{inner})"] do
      source = """
      defmodule Q do
        import Ecto.Query
        def build(n), do: from(MyApp.Post, limit: ^n)
        def q, do: from(p in MyApp.Post, where: #{condition})
      end
      """

      for {route, source_mutated?} <- [
            {{Ecto.Query, :limit, :skip}, false},
            {{Ecto.Query, :limit, 2, :raw}, false},
            {{Ecto.Query, :limit, 2, [:raw, :expression]}, false},
            {{Ecto.Query, :limit, 2, [:expression, :raw]}, true}
          ] do
        opts = [mutators: [:builtins, {Mutare.Ecto, repo: MyApp.Repo}], call_routes: [route]]

        actual =
          Enum.any?(diffs(source, opts), fn {family, _, mutated} ->
            family == :integer and mutated == "3"
          end)

        assert actual == source_mutated?, "#{condition} with route #{inspect(route)}"
        assert_compiles(source, opts)
      end
    end
  end
end
