defmodule Mutare.Ecto.Changeset do
  @moduledoc """
  Drop a transparent step from a changeset pipeline — the changeset equivalent of removing a
  guard. `cs |> validate_required([:name])` → `cs`. A surviving mutant means **no test
  exercises** the behaviour that step contributes. Matched by resolving the call to
  `Ecto.Changeset` (direct, aliased, or the common `import Ecto.Changeset`), so the form the
  call uses doesn't matter.

  Two families, dropped by the same machinery but kept apart because the thing being removed
  differs:

    * **`:validation_drop`** — a validator or constraint (`validate_required`, `unique_constraint`,
      …). Each returns the changeset unchanged on the happy path, so dropping it is always
      behaviour-preserving *except* for the rule it enforces. A survivor means the rule is untested.
    * **`:hook_drop`** — a deferred Repo-time hook (`prepare_changes`, `optimistic_lock`). These
      are **not** validators: they register code/locks the Repo runs at `insert`/`update` time
      (a counter bump, a derived column, a stale-version guard). Dropping one is still
      compile-safe and changeset-shape-preserving, but the gap it surfaces is "this side effect /
      concurrency guard is never asserted", a different question — so it gets its own family.

  `Mutare.Ecto.StageDrop` collapses the call to its changeset argument. `optimistic_lock` is the
  one stage that also accepts a schema struct, which it turns into a changeset, so its drop
  keeps that conversion: `post |> optimistic_lock(:lock_version)` →
  `post |> Ecto.Changeset.change()`. A changeset passes through `change/1` unchanged, and the
  stages after the lock still receive one, so the mutant differs only by the lock.
  """

  alias Mutare.Ecto.{Context, StageDrop}

  @behaviour Mutare.Ecto.SubMutator

  # Transparent validators and constraints — each returns the changeset, so dropping it only
  # removes its rule. Content-*producing* calls (`cast`, `change`, `put_change`, …) are NOT
  # here: dropping them changes the changeset's data, a different (and less focused) mutation.
  @droppable ~w(
    validate_required validate_length validate_format validate_number
    validate_inclusion validate_exclusion validate_subset validate_acceptance
    validate_confirmation validate_change unsafe_validate_unique
    unique_constraint foreign_key_constraint assoc_constraint no_assoc_constraint
    check_constraint exclusion_constraint
  )a

  # Deferred Repo-time hooks — they register code/locks the Repo runs at insert/update time,
  # not a validation rule. Same drop mechanics, distinct family (`:hook_drop`); see the moduledoc.
  @hooks ~w(prepare_changes optimistic_lock)a

  @doc """
  Every pipeline stage the plugin mutates — the droppable validators/constraints and the Repo-time
  hooks. The one list `Mutare.Ecto.call_routes/0` registers `:routing` (through
  `Mutare.Ecto.Changeset.Routing`), so a stage is routed exactly when it is mutated.
  """
  @spec stages() :: [atom()]
  def stages, do: @droppable ++ @hooks

  @doc """
  Changeset-step drop mutations for an `Ecto.Changeset` call as tags, or `[]`.
  A validator/constraint drops under `:validation_drop`; a Repo-time hook under `:hook_drop`.
  """
  @spec mutations(Macro.t(), Context.t()) :: [Mutare.Ecto.Tag.t()]
  @impl Mutare.Ecto.SubMutator
  def mutations(node, %Context{}),
    do: StageDrop.mutations(node, Ecto.Changeset, &family/1, &passthrough/2)

  @changeset Mutare.AST.absolute_alias([:Ecto, :Changeset])

  defp passthrough(:optimistic_lock, threaded),
    do: Mutare.AST.remote_call(@changeset, :change, [threaded])

  defp passthrough(_fun, threaded), do: threaded

  defp family(fun) when fun in @droppable, do: :validation_drop
  defp family(fun) when fun in @hooks, do: :hook_drop
  defp family(_fun), do: nil
end
