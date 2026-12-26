defmodule Mutare.Ecto.RepoAggregate do
  @moduledoc """
  Swap the aggregate of a `Repo.aggregate/3,4` call along an SQL-meaningful ladder —
  `:sum`↔`:avg`, `:min`↔`:max`. A surviving mutant means no test distinguishes, say, the
  sum of a column from its average: the aggregate is computed but its *kind* is unchecked.

  `:count` is deliberately left alone, here as in the query-side catalog — see
  `Mutare.Ecto.Aggregate`.

  Matched by resolving the call's module to one of the configured `repo:` modules (so the direct
  `MyApp.Repo.aggregate`, an aliased `Repo.aggregate`, and an imported form all match) and
  the call to `aggregate/3` or `aggregate/4`, the arities at which Ecto accepts a swappable
  aggregate and its field. A Repo's own `aggregate` at another arity is left alone. A piped `q |> Repo.aggregate(:sum, :col)` reaches the plugin as
  the direct call, its queryable at argument 0, so the aggregate atom sits at the same position
  in both spellings.
  """

  alias Mutare.Ecto.{Aggregate, AST, Context, RepoCall, Tag}

  @behaviour Mutare.Ecto.SubMutator

  # The aggregate's argument position: aggregate(queryable, agg, field) → 1.
  @agg_position 1

  # Ecto's `aggregate(queryable, agg, field, opts \\ [])`, the only head that takes a
  # non-`:count` aggregate.
  @arities 3..4

  @doc "Aggregate-swap mutations for a `Repo.aggregate/3,4` node as labelled `:aggregate` tags, or `[]`."
  @spec mutations(Macro.t(), Context.t()) :: [Tag.t()]
  @impl Mutare.Ecto.SubMutator
  def mutations(node, %Context{} = context) do
    case RepoCall.resolve(node, context) do
      {repo, :aggregate, args, rebuild} when length(args) in @arities ->
        args |> swap(rebuild) |> Enum.map(&Tag.on_repo(&1, repo))

      _ ->
        []
    end
  end

  # The swap as an `:aggregate` tag labelled with the **source** function name (`"sum"`), so
  # `# mutare:ignore[ecto:sum]` names just this swap — matching the query-side aggregate family's
  # labelling.
  defp swap(args, rebuild) do
    with node when not is_nil(node) <- Enum.at(args, @agg_position),
         source = AST.atom_value(node),
         to when not is_nil(to) <- Aggregate.swap(source) do
      mutated = rebuild.(:aggregate, List.replace_at(args, @agg_position, Mutare.AST.literal(to)))
      [Tag.new(:aggregate, mutated, to_string(source))]
    else
      _ -> []
    end
  end
end
