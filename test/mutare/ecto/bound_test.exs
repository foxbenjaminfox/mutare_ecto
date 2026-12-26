defmodule Mutare.Ecto.BoundTest do
  use ExUnit.Case, async: true

  # Direct unit tests for the `:bound` bump catalog. The bumps are exercised end to end through
  # the host (`query_test.exs`/`clause_test.exs`/`host_test.exs`); here the two contracts the
  # routing classifier and the host lean on are pinned on their own: the off-by-one arithmetic
  # (`n+1` always, `n-1` only while it stays non-negative) and `literal?/1` being exactly
  # `tags/1` non-emptiness — the "routing and host agree by definition" guarantee.

  import Mutare.Ecto.TestSupport, only: [context: 0]

  alias Mutare.Ecto.{Bound, Config}

  defp bumped(value) do
    for mutation <- Bound.bumps(value, context()) do
      {:ok, n} = Mutare.AST.literal_value(mutation.node)
      n
    end
  end

  describe "bumps/2" do
    test "a positive literal bumps both ways, tagged :bound" do
      assert Enum.sort(bumped({:__block__, [token: "10"], [10]})) == [9, 11]
      assert Enum.all?(Bound.bumps(10, context()), &(&1.variant == [:bound]))
    end

    test "n = 1 still bumps both ways — the lower bump reaches 0, which is valid SQL" do
      assert Enum.sort(bumped(1)) == [0, 2]
    end

    test "n = 0 bumps up only — a negative bound is invalid SQL" do
      assert bumped(0) == [1]
    end

    test "anything that is not a literal integer yields no bumps" do
      # A pinned/expression bound is mutated where it is bound, in ordinary Elixir.
      assert Bound.bumps({:^, [], [{:n, [], nil}]}, context()) == []
      assert Bound.bumps({:__block__, [], [:ten]}, context()) == []
      assert Bound.bumps(nil, context()) == []
    end

    test "an entry weaves none where an earlier entry of the plugin takes the family" do
      later = &%{context() | earlier: [Config.parse!(families: &1)]}

      assert Bound.bumps(10, later.([:bound])) == []
      assert [_, _] = Bound.bumps(10, later.([:comparison]))
    end
  end

  describe "literal?/1" do
    test "is exactly tags/1 non-emptiness" do
      for value <- [10, 1, 0, {:__block__, [token: "5"], [5]}, {:^, [], [{:n, [], nil}]}, nil] do
        assert Bound.literal?(value) == (Bound.tags(value) != [])
      end
    end

    test "does not depend on which entry asks: routing is shared by every entry" do
      assert Bound.literal?(10)
      assert Bound.bumps(10, %{context() | earlier: [Config.parse!(families: [:bound])]}) == []
    end
  end
end
