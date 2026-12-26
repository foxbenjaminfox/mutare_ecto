defmodule Mutare.Ecto.Bound do
  @moduledoc false
  # The `:bound` family's ±1 **bump** arm for a literal `limit`/`offset` value — the off-by-one
  # boundary of a paging bound — and the one home of how it is delivered. (The family's other
  # arm, the bound *drop*, is a whole-`from`/stage rewrite in `Mutare.Ecto.Query`/
  # `Mutare.Ecto.ClauseDrop`.)
  #
  # A bump is delivered **hosted, pin-only**: the selector host weaves the tagged mutants as
  # `limit: ^(case …)` — no `dynamic/2` wrap, no bindings — because a bound is an integer
  # parameter, so the pinned selector is plain Ecto interpolation with a behaviorally identical
  # baseline, and the bump never duplicates the whole query the way a whole-`from`/whole-call
  # rewrite would (NOTES "Bound bump: from whole-call rewrite to pin-only hosting").
  # `Mutare.Ecto.Host` builds the target; `Mutare.Ecto.Host.Target.bound_from_clause/3` and
  # `bound_argument/3` are the transforms; `Mutare.Ecto.Surface.bound?/1` names the clause
  # keys/macros whose value position hosts it (which is why `limit`/`offset` appear in
  # `Surface.hosted_macro_names/0`).
  #
  # The routing classifier (`Mutare.Ecto.Host.Routing`) marks the value `:hosted` through
  # `literal?/1`, defined as `tags/1` being non-empty, so routing and host agree **by
  # definition**: a value routes `:hosted` exactly when the host has a bump to weave for it, and
  # there is no second encoding of "literal integer" to drift. (An entry of the plugin weaves
  # none where an earlier entry takes the family — `bumps/2`.) A `^pinned` bound is left raw. For
  # a pinned *variable* (`limit: ^page_size`) that loses nothing: the value is mutated where it
  # is bound, in ordinary Elixir. An expression written inside the pin (`limit: ^(page_size +
  # 1)`) is mutated by nobody — a raw position is not sub-contracted (`Mutare.Ecto.Island`). So
  # is an *overridden* bound left raw — `limit: 5, limit: 10`'s `5`, which Ecto never puts in the
  # query (`Mutare.Ecto.AST.FromCall.effective_clause?/2`): both arms of the family skip it, the
  # host declining its bump and `Mutare.Ecto.Query` its drop.

  alias Mutare.Ecto.{AST, Context, Tag}

  @doc """
  The ±1 bumps this entry weaves for a bound value node (`limit:`/`offset:`), as the branches
  of the pin-only weave: `tags/1`, less what an earlier entry of the plugin takes
  (`Mutare.Ecto.Tag.to_mutations/2`).
  """
  @spec bumps(Macro.t(), Context.t()) :: [Mutare.Mutator.mutation()]
  def bumps(value, %Context{} = context), do: value |> tags() |> Tag.to_mutations(context)

  @doc """
  The tagged ±1 bumps for a bound value node: `n+1` always, and `n-1` only when it stays
  non-negative (a negative bound is invalid SQL). `[]` unless the value is a literal integer.
  Each bump is re-emitted through `Mutare.AST.literal/1`. Read as tags by the static subquery
  reconstruction.
  """
  @spec tags(Macro.t()) :: [Tag.t()]
  def tags(value) do
    case AST.int_value(value) do
      nil ->
        []

      n ->
        for bumped <- off_by_one(n),
            do: Tag.new(:bound, Mutare.AST.literal(bumped))
    end
  end

  @doc """
  The literal-only bound guard: whether `tags/1` produces any bump for this value. `off_by_one/1`
  always yields at least `n + 1`, so non-emptiness is precisely literal-integer-ness — the routing
  classifier routes a bound `:hosted` through this predicate.
  """
  @spec literal?(Macro.t()) :: boolean()
  def literal?(value), do: tags(value) != []

  defp off_by_one(n) when n > 0, do: [n + 1, n - 1]
  defp off_by_one(n), do: [n + 1]
end
