defmodule Mutare.Ecto.MultiInstanceTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  # The headline configuration story: **list the plugin twice**. Per the `:as` convention
  # (consumed by core, never reaching the plugin), two instances split the catalog into
  # separately-named report families, or report two repos separately (one entry with
  # `repo: [A, B]` covers both under one name — `config_test.exs`) — each instance parses its own
  # `families:`/`repo:` via `init/1` and filters through its own `finalize/2` funnel. These are
  # the only tests exercising two live instances at once; everything else runs one. The sharp
  # edges: both instances are offered every node and host every subscribed macro, so an instance
  # must never record a family outside its own selection, nor one an earlier instance takes
  # (the first-entry rule, `Mutare.Ecto.Config.taken?/3`), and each instance's sites must carry
  # *its* report name.

  describe "a families:/as: split (two instances over the same query surface)" do
    @src """
    defmodule M do
      import Ecto.Query
      def q, do: from(u in User, where: u.age > 18, limit: 10, select: u.id)
    end
    """

    @split [
      {Mutare.Ecto, repo: MyApp.Repo, families: [:comparison], as: :ecto_cmp},
      {Mutare.Ecto, repo: MyApp.Repo, families: {:default, except: [:comparison]}}
    ]

    test "each family records under its instance's report name" do
      sites = sites(@src, mutators: @split)

      # The comparison swap belongs to the renamed instance…
      assert [comparison] = Enum.filter(sites, &(&1.mutated_code =~ "u.age >= 18"))
      assert comparison.mutator == :ecto_cmp

      # …while the complementary instance keeps everything else under the default name: the
      # in-fragment literal bump, the hosted bound bump, and the whole-`from` drops.
      assert [literal] = Enum.filter(sites, &(&1.mutated_code =~ "19"))
      assert literal.mutator == :ecto

      assert [bump] = Enum.filter(sites, &(&1.mutated_code == "11"))
      assert bump.mutator == :ecto

      drops = Enum.filter(sites, &(&1.mutated_code == ""))
      assert drops != []
      assert Enum.all?(drops, &(&1.mutator == :ecto))
    end

    test "the split never double-fires: the two selections partition the mutant set" do
      sites = sites(@src, mutators: @split)

      # No logical mutant appears under both instances (same range, same rendering)…
      keys = Enum.map(sites, &{&1.range, &1.mutated_code})
      assert Enum.uniq(keys) == keys

      # …and the split's union equals the single-instance default run, site for site — renames
      # aside, splitting the catalog must not add, drop, or duplicate a mutant.
      merged =
        sites |> Enum.map(&{&1.range, &1.original_code, &1.mutated_code}) |> Enum.sort()

      single =
        @src
        |> sites()
        |> Enum.map(&{&1.range, &1.original_code, &1.mutated_code})
        |> Enum.sort()

      assert merged == single
    end

    test "the README's sensitive-family split records each mutant once" do
      sensitive = Mutare.Ecto.equivalence_sensitive_families()

      split = [
        {Mutare.Ecto, repo: MyApp.Repo, families: sensitive, as: :ecto_boundary_null},
        {Mutare.Ecto, repo: MyApp.Repo}
      ]

      project = &Enum.sort(Enum.map(&1, fn site -> {site.range, site.mutated_code} end))
      sites = sites(@src, mutators: split)

      assert project.(sites) == project.(sites(@src))
      assert [boundary] = Enum.filter(sites, &(&1.mutated_code =~ "u.age >= 18"))
      assert boundary.mutator == :ecto_boundary_null
    end
  end

  describe "entries whose selections overlap" do
    # One fixture over every delivery: a woven condition, a pin-only bound, whole-`from`
    # rewrites, a piped clause, a free-standing dynamic, a changeset pipeline, and calls on
    # two Repos.
    @surface """
    defmodule M do
      import Ecto.Query
      import Ecto.Changeset
      alias MyApp.{PgRepo, Repo, User}

      def q, do: from(u in User, left_join: p in assoc(u, :posts), where: u.age > 18, limit: 10)
      def piped(q), do: q |> where([u], is_nil(u.name)) |> order_by([u], asc: u.age)
      def filter(min), do: dynamic([u], u.age + 1 > ^min)
      def total(q), do: from(u in q, select: sum(u.age))

      def changeset(cs) do
        cs |> validate_required([:name]) |> validate_number(:age, greater_than: 0)
      end

      def sum(q), do: Repo.aggregate(q, :sum, :age)
      def create(cs), do: Repo.insert(cs, on_conflict: :nothing)
      def replica_sum(q), do: PgRepo.aggregate(q, :sum, :age)
      def replica_create(cs), do: PgRepo.insert(cs)
    end
    """

    # `first`/`last` and a Repo call two entries both name reach the plugin as plain calls.
    @plain """
    defmodule M do
      alias MyApp.Repo

      def newest(q), do: Ecto.Query.first(q, :inserted_at)
      def sum(q), do: Repo.aggregate(q, :sum, :age)
      def create(cs), do: Repo.insert(cs, on_conflict: :nothing)
    end
    """

    defp recorded(source, mutators) do
      source
      |> sites(mutators: mutators)
      |> Enum.map(&{&1.range, &1.original_code, &1.mutated_code})
      |> Enum.sort()
    end

    defp names(source, mutators, pattern) do
      for site <- sites(source, mutators: mutators),
          site.mutated_code =~ pattern or site.original_code =~ pattern,
          uniq: true,
          do: site.mutator
    end

    @both [MyApp.Repo, MyApp.PgRepo]

    test "a repo: split records each query and changeset mutant once, under the first entry" do
      split = [
        {Mutare.Ecto, repo: MyApp.Repo},
        {Mutare.Ecto, repo: MyApp.PgRepo, as: :ecto_replica}
      ]

      assert [_ | _] = single = recorded(@surface, [{Mutare.Ecto, repo: @both}])
      assert recorded(@surface, split) == single

      # The second entry keeps exactly the calls on its own Repo.
      replica =
        for site <- sites(@surface, mutators: split), site.mutator == :ecto_replica, do: site

      assert [_, _] = replica
      assert Enum.all?(replica, &(&1.original_code =~ "PgRepo"))
      assert names(@surface, split, "u.age >= 18") == [:ecto]
      assert names(@surface, split, "validate_required") == [:ecto]
    end

    test "a narrower entry listed first takes its families; a full entry after it takes the rest" do
      split = [
        {Mutare.Ecto, repo: @both, families: [:comparison, :validation_drop], as: :narrow},
        {Mutare.Ecto, repo: @both}
      ]

      assert recorded(@surface, split) == recorded(@surface, [{Mutare.Ecto, repo: @both}])
      assert names(@surface, split, "u.age >= 18") == [:narrow]
      assert names(@surface, split, "validate_required") == [:narrow]
      assert names(@surface, split, "is_nil") == [:ecto]
      assert names(@surface, split, "Repo.aggregate(q, :avg") == [:ecto]
    end

    test "a full entry listed first takes everything; a narrower one after it records nothing" do
      split = [
        {Mutare.Ecto, repo: MyApp.Repo},
        {Mutare.Ecto, repo: MyApp.Repo, families: [:comparison, :validation_drop], as: :narrow}
      ]

      sites = sites(@surface, mutators: split)
      assert Enum.all?(sites, &(&1.mutator == :ecto))
      assert recorded(@surface, split) == recorded(@surface, [{Mutare.Ecto, repo: MyApp.Repo}])
    end

    test "three entries divide the catalog in listed order" do
      split = [
        {Mutare.Ecto, repo: @both, families: [:comparison], as: :a},
        {Mutare.Ecto, repo: @both, families: [:comparison, :null_predicate, :bound], as: :b},
        {Mutare.Ecto, repo: @both}
      ]

      assert recorded(@surface, split) == recorded(@surface, [{Mutare.Ecto, repo: @both}])
      assert names(@surface, split, "u.age >= 18") == [:a]
      assert names(@surface, split, "not is_nil") == [:b]
      assert names(@surface, split, ~r/^11$/) == [:b]
    end

    test "a family goes to the first entry that selects it, whatever its dialects: would add" do
      # The rule reads the selection, not the production: the first entry selects `:join_type`
      # without the dialect that turns `left_join` to `right_join`, and the swap is not the
      # second entry's to add.
      split = [
        {Mutare.Ecto, repo: MyApp.Repo},
        {Mutare.Ecto, repo: MyApp.Repo, dialects: [:postgres], as: :pg}
      ]

      assert names(@surface, [{Mutare.Ecto, dialects: [:postgres]}], "right_join") == [:ecto]
      assert names(@surface, split, "right_join") == []
      assert names(@surface, split, "inner_join") == [:ecto]
    end

    @tag needs_core: :earlier_instances
    test "a plain call's mutants are divided too" do
      split = [
        {Mutare.Ecto, repo: MyApp.Repo, families: [:persistence], as: :writes},
        {Mutare.Ecto, repo: MyApp.Repo}
      ]

      assert [_ | _] = single = recorded(@plain, [{Mutare.Ecto, repo: MyApp.Repo}])
      assert recorded(@plain, split) == single
      assert names(@plain, split, "apply_action") == [:writes]
      assert names(@plain, split, "on_conflict: :raise") == [:ecto]
      assert names(@plain, split, "Ecto.Query.last") == [:ecto]

      overlapping = [{Mutare.Ecto, repo: MyApp.Repo, as: :a}, {Mutare.Ecto, repo: MyApp.Repo}]
      assert recorded(@plain, overlapping) == single
      assert names(@plain, overlapping, "") == [:a]
    end

    @tag needs_core: :earlier_instances
    test "an entry written twice records its mutants once" do
      twice = [{Mutare.Ecto, repo: @both}, {Mutare.Ecto, repo: @both}]

      assert recorded(@surface, twice) == recorded(@surface, [{Mutare.Ecto, repo: @both}])
      assert recorded(@plain, twice) == recorded(@plain, [{Mutare.Ecto, repo: @both}])
    end
  end

  describe "a pin's interior under a split" do
    # Core's mutants of a pin's interior are relayed by the plugin under their own family, so
    # no instance's `families:` filters them: only one instance may relay.
    @pinned %{
      "a hosted condition" => "from(u in User, where: u.age > ^(min + 1))",
      "a piped condition" => "User |> where([u], u.age > ^(min + 1))",
      "a root pin" => "where(User, ^(min + 1 > 2))",
      "a free-standing dynamic" => "dynamic([u], u.age > ^(min + 1))",
      "a join's on" => "from(u in User, join: p in Post, on: p.user_id == ^(min + 1))",
      "a query built inside the pin" =>
        "from(u in User, where: u.id in ^ids(from(p in Post, where: p.views > ^(min + 1))))"
    }

    @splits %{
      "by family" => [
        {Mutare.Ecto, repo: MyApp.Repo, families: [:comparison], as: :cmp},
        {Mutare.Ecto, repo: MyApp.Repo, families: {:default, except: [:comparison]}}
      ],
      "a first instance with no family of the condition's" => [
        {Mutare.Ecto, repo: MyApp.Repo, families: [:on_conflict], as: :writes},
        {Mutare.Ecto, repo: MyApp.Repo, families: {:default, except: [:on_conflict]}}
      ],
      "by repo" => [
        {Mutare.Ecto, repo: MyApp.RepoA, as: :ecto_a},
        {Mutare.Ecto, repo: MyApp.RepoB, as: :ecto_b}
      ]
    }

    for {shape, query} <- @pinned,
        {split, instances} <- @splits,
        delivery <- [:auto, :static] do
      test "#{shape} split #{split} records each core mutant once (#{delivery} delivery)" do
        source = """
        defmodule M do
          import Ecto.Query
          alias MyApp.{Post, Repo, User}
          def q(min), do: #{unquote(query)}
        end
        """

        core = [:integer, :arithmetic, :relational]
        with_delivery = &Keyword.put(elem(&1, 1), :condition_delivery, unquote(delivery))
        instances = Enum.map(unquote(Macro.escape(instances)), &{Mutare.Ecto, with_delivery.(&1)})

        tally = fn specs ->
          source
          |> sites(mutators: core ++ specs)
          |> Enum.filter(&(&1.mutator in core))
          |> Enum.frequencies_by(&{&1.mutator, &1.range, &1.mutated_code})
        end

        single = tally.([{Mutare.Ecto, repo: MyApp.Repo, condition_delivery: unquote(delivery)}])

        assert map_size(single) > 0
        assert tally.(instances) == single
      end
    end
  end

  describe "a per-repo report split (two instances with their own repo: and as:)" do
    test "each instance covers exactly its own repo's calls" do
      src = """
      defmodule M do
        def a(q), do: MyApp.RepoA.aggregate(q, :sum, :age)
        def b(q), do: MyApp.RepoB.aggregate(q, :sum, :age)
      end
      """

      sites =
        sites(src,
          mutators: [
            {Mutare.Ecto, repo: MyApp.RepoA, as: :repo_a},
            {Mutare.Ecto, repo: MyApp.RepoB, as: :repo_b}
          ]
        )

      # One aggregate swap per repo, each under its own report name — instance A never fires on
      # RepoB's call and vice versa.
      assert [a] = Enum.filter(sites, &(&1.mutator == :repo_a))
      assert a.mutated_code =~ "RepoA.aggregate(q, :avg, :age)"

      assert [b] = Enum.filter(sites, &(&1.mutator == :repo_b))
      assert b.mutated_code =~ "RepoB.aggregate(q, :avg, :age)"

      assert length(sites) == 2
    end
  end
end
