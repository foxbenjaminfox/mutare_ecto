defmodule Mutare.Ecto.TagTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport, only: [context: 0, context: 1]

  alias Mutare.Ecto.{Config, Tag}
  alias Mutare.Mutator.Mutation

  @repo Mutare.Calls.module_key(MyApp.Repo)
  @other Mutare.Calls.module_key(MyApp.PgRepo)

  describe "to_mutations/2" do
    test "a tag becomes a mutation labelled with its family, then its finer labels" do
      tag = Tag.new(:comparison, quote(do: 1), "<")

      assert [%Mutation{variant: [:comparison, "<"], producer: nil}] =
               Tag.to_mutations([tag], context())
    end

    test "only relays an already-final Mutation when it actually carries a producer" do
      # The relay clause is the *only* one that can ever match a bare `%Mutation{}` struct (the
      # other matches a `%Tag{}`) — so it isn't merely narrowing an already-Mutation-shaped
      # input, it's the contract that every relayed struct reaching here is producer-set (as
      # every real caller — the island sub-contract — guarantees). A producer-less Mutation is
      # a contract violation, and should fail loudly rather than quietly pass through unrelayed.
      spec = Mutare.Mutator.Spec.for_module(Mutare.Mutators.Arithmetic)
      relayed = Mutation.new(quote(do: 1 + 1), producer: spec)
      assert Tag.to_mutations([relayed], context()) == [relayed]

      producerless = Mutation.new(quote(do: 1 + 1))

      assert_raise FunctionClauseError, fn ->
        Tag.to_mutations([producerless], context())
      end
    end

    test "drops a tag whose family an earlier entry selects, and nothing else" do
      earlier = [Config.parse!(families: [:comparison])]
      context = %{context() | earlier: earlier}

      taken = Tag.new(:comparison, quote(do: 1), "<")
      kept = Tag.new(:bound, quote(do: 2))

      assert [%Mutation{variant: [:bound]}] = Tag.to_mutations([taken, kept], context)
    end

    test "a Repo-call tag is taken only by an earlier entry that also names its Repo" do
      tag = :persistence |> Tag.new(quote(do: 1)) |> Tag.on_repo(@repo)
      later = fn earlier -> %{context() | earlier: earlier} end

      # Selected, but for another Repo — or for none.
      assert [_] = Tag.to_mutations([tag], later.([Config.parse!(repo: MyApp.PgRepo)]))
      assert [_] = Tag.to_mutations([tag], later.([Config.parse!([])]))
      # The Repo named, the family not selected.
      assert [_] =
               Tag.to_mutations(
                 [tag],
                 later.([Config.parse!(repo: MyApp.Repo, families: [:on_conflict])])
               )

      assert [] = Tag.to_mutations([tag], later.([Config.parse!(repo: MyApp.Repo)]))

      assert [] =
               Tag.to_mutations([tag], later.([Config.parse!(repo: [MyApp.PgRepo, MyApp.Repo])]))

      # A mutant on no Repo is taken whatever Repo the earlier entry names.
      query_side = Tag.new(:aggregate, quote(do: 1), "sum")
      assert [] = Tag.to_mutations([query_side], later.([Config.parse!(repo: MyApp.PgRepo)]))

      assert [_] =
               Tag.to_mutations([Tag.on_repo(query_side, @other)], later.([Config.parse!([])]))
    end

    test "a relayed mutation is never dropped here: the island decides who relays" do
      spec = Mutare.Mutator.Spec.for_module(Mutare.Mutators.Arithmetic)
      relayed = Mutation.new(quote(do: 1 + 1), producer: spec)

      assert Tag.to_mutations([relayed], context(mutators: [])) == [relayed]
      assert Tag.to_mutations([relayed], %{context() | earlier: [Config.parse!([])]}) == [relayed]
    end
  end
end
