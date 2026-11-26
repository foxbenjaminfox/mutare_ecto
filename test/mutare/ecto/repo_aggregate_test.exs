defmodule Mutare.Ecto.RepoAggregateTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  defmodule ExtendedRepo do
    use Ecto.Repo, otp_app: :mutare_ecto, adapter: Ecto.Adapters.SQLite3

    def aggregate(q, agg, field, _actor, opts), do: aggregate(q, agg, field, opts)
  end

  test "only Ecto's arities of a configured Repo's aggregate get swaps" do
    src = """
    defmodule Stats do
      alias #{inspect(ExtendedRepo)}, as: Repo
      def total(q), do: Repo.aggregate(q, :sum, :amount, [])
      def total_as(q, actor), do: Repo.aggregate(q, :sum, :amount, actor, [])
    end
    """

    opts = [repo: ExtendedRepo]
    assert [site] = sites(src, opts)
    assert site.original_code == "Repo.aggregate(q, :sum, :amount, [])"
    assert_compiles(src, opts)
  end

  test "swaps :sum to :avg on a directly-aliased Repo.aggregate" do
    src = """
    defmodule Stats do
      alias MyApp.Repo
      def total(q), do: Repo.aggregate(q, :sum, :amount)
    end
    """

    assert [{original, mutated}] = ecto_diffs(src)
    assert original =~ ":sum"
    assert mutated =~ ":avg"
    assert mutated =~ "Repo.aggregate"
  end

  test "swaps :min to :max in a piped aggregate (effective-arity aware)" do
    src = """
    defmodule Stats do
      alias MyApp.Repo
      def lo(q), do: q |> Repo.aggregate(:min, :amount)
    end
    """

    assert [{_original, mutated}] = ecto_diffs(src)
    assert mutated =~ ":max"
  end

  test "leaves :count alone (different arity contract)" do
    src = """
    defmodule Stats do
      alias MyApp.Repo
      def n(q), do: Repo.aggregate(q, :count)
    end
    """

    assert ecto_diffs(src) == []
  end

  test "does not fire on a non-repo aggregate call" do
    src = """
    defmodule Stats do
      def total(q), do: Other.aggregate(q, :sum, :amount)
    end
    """

    assert ecto_diffs(src) == []
  end

  test "does not fire when no repo is configured" do
    src = """
    defmodule Stats do
      alias MyApp.Repo
      def total(q), do: Repo.aggregate(q, :sum, :amount)
    end
    """

    assert ecto_diffs(src, mutators: [Mutare.Ecto]) == []
  end
end
