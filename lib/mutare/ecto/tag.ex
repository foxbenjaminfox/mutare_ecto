defmodule Mutare.Ecto.Tag do
  @moduledoc false
  # The **one** shape every producer emits — sub-mutators (`Mutare.Ecto.SubMutator`) and the
  # shared catalogs (`Mutare.Ecto.Fragment`/`Aggregate`/`Scalar`/`Ordering`) alike
  # (NOTES "Tag: one shape instead of three tuple arities"). `to_mutations/2` turns it into the
  # delivered `Mutare.Mutator.Mutation` on every path.
  #
  #   * `family` — the SQL family tag (`Mutare.Ecto.Config`'s catalog), the leading variant label
  #     `Mutare.Ecto.Equivalence.finalize/2` reads back for the `families:` filter and the
  #     equivalence note.
  #   * `node` — the mutated AST the delivery path splices/weaves.
  #   * `label` — the finer operator/kind a swap or value family also tags (`"<"`, `"zero"`,
  #     `"sum"`, …) so `# mutare:ignore[ecto:<]` can suppress one swap; a single label, a *list*
  #     when one mutant collapses several kinds (a deduped `0` is both `pred` and `zero`), or
  #     `nil` for a structural family. The full vocabulary is `Mutare.Ecto.variants/0`.
  #   * `attribution` — a `Mutare.Mutator.Mutation.at/2`/`at_drop/1` value naming the inner node
  #     the mutant changed — the clause a whole-`from` rewrite changed (`Mutare.Ecto.Query`), or
  #     the expression a walk mutant swapped (`Mutare.Ecto.Walk` anchors every one) — so core
  #     reports the Site there rather than at the whole rebuilt form, while `node` still splices
  #     the whole rewrite; `nil` for a producer that rewrites exactly the node it reports.
  #     Core preserves this attribution through hosted delivery too.
  #   * `repo` — the configured Repo a Repo-call mutant is on (`Mutare.Ecto.RepoCall`), as its
  #     module key; `nil` for every other mutant — a query or a changeset belongs to no Repo.
  #     Read by the first-entry rule (`Mutare.Ecto.Config.taken?/3`), which `to_mutations/2`
  #     applies.

  alias Mutare.Ecto.{Config, Context}
  alias Mutare.Mutator.Mutation

  @enforce_keys [:family, :node]
  defstruct [:family, :node, label: nil, attribution: nil, repo: nil]

  @type label :: String.t() | [String.t()]
  @type t :: %__MODULE__{
          family: Config.family(),
          node: Macro.t(),
          label: label() | nil,
          attribution: Mutation.Attribution.t() | nil,
          repo: Mutare.Calls.module_key() | nil
        }

  @doc "Build a tag; `label` and `attribution` default to `nil` (a plain structural mutant)."
  @spec new(Config.family(), Macro.t(), label() | nil, Mutation.Attribution.t() | nil) :: t()
  def new(family, node, label \\ nil, attribution \\ nil),
    do: %__MODULE__{family: family, node: node, label: label, attribution: attribution}

  @doc """
  The tag with `fun` applied to its node — the shared "rebuild the surrounding form around each
  mutant, keeping its family/label/attribution" step every structural walk and clause rebuilder
  performs.
  """
  @spec map_node(t(), (Macro.t() -> Macro.t())) :: t()
  def map_node(%__MODULE__{node: node} = tag, fun), do: %{tag | node: fun.(node)}

  @doc "The tag as a mutant of a call on the configured Repo `repo` (its module key)."
  @spec on_repo(t(), Mutare.Calls.module_key()) :: t()
  def on_repo(%__MODULE__{} = tag, repo), do: %{tag | repo: repo}

  @doc """
  The tags this entry records, each as a `Mutare.Mutator.Mutation` carrying its
  `# mutare:ignore` labels as `variant: [family | label]` (a qualifier matching **any** label
  suppresses the mutant; labels are recorded only because `Mutare.Ecto` declares `variants/0`)
  and its `attribution`. A tag an earlier entry of the plugin takes is dropped
  (`Mutare.Ecto.Config.taken?/3`, the first-entry rule). The one normalizer both delivery
  paths return through — `Mutare.Ecto.Dispatcher` for `mutate/2`, `Mutare.Ecto.Host.Catalog`
  and `Mutare.Ecto.Bound` for the host — and the only way a tag becomes a mutation, so no
  delivery site can record what an earlier entry takes, and adding a finer label to a producer
  never touches delivery code. This entry's own `families:` selection and the equivalence note
  are applied once, by core, via `finalize/2` (`Mutare.Ecto.Equivalence`).

  An already-final relayed `Mutation` (explicit `producer:` — a sub-contracted island mutant)
  passes through untouched: one entry relays it (`Mutare.Ecto.Island`).
  """
  @spec to_mutations([t() | Mutation.t()], Context.t()) :: [Mutation.t()]
  def to_mutations(tags, %Context{earlier: earlier}) do
    for tag <- tags, not taken?(tag, earlier), do: to_mutation(tag)
  end

  defp taken?(%Mutation{}, _earlier), do: false

  defp taken?(%__MODULE__{family: family, repo: repo}, earlier),
    do: Config.taken?(earlier, family, repo)

  defp to_mutation(%Mutation{producer: producer} = relayed) when not is_nil(producer), do: relayed

  defp to_mutation(%__MODULE__{
         family: family,
         node: node,
         label: label,
         attribution: attribution
       }),
       do: Mutation.new(node, variant: [family | List.wrap(label)], attribution: attribution)
end
