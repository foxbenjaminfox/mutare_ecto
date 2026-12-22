defmodule Mutare.Ecto.ClauseDrop do
  @moduledoc """
  Drop a standalone/pipe **query clause** — the composable counterpart of `Mutare.Ecto.Query`'s
  whole-`from` clause drops, analogous to `Mutare.Ecto.Changeset`'s validator drop.
  Where `Query` removes a `where:`/`limit:`/`group_by:` clause from a `from(…)` keyword list, this
  removes the same kinds of clause written as a standalone call or pipe stage:

      q |> where([u], u.active)   →  q          "is this filter tested?"
      q |> limit(10)              →  q          "is the page size pinned?"
      q |> group_by([u], u.role)  →  q          "is this grouping tested?"

  A surviving mutant means **no test exercises** what that clause contributes — the primary
  motivating mutation for a query builder (NOTES "ClauseDrop: the pipe form was the common one").

  `Mutare.Ecto.StageDrop` collapses the call to its query argument. Resolution through
  `Mutare.Calls` matches direct, aliased and imported Ecto calls, never a same-named user function.

  ## Families

  The recorded family mirrors `Mutare.Ecto.Query`, so the **same** semantic mutation carries the
  **same** family regardless of the syntax used:

    * `where`/`or_where`/`having`/`or_having` → **`:filter_drop`**;
    * `limit`/`offset` → **`:bound`** (the bound family also covers the `n`→`n±1` bumps);
    * every other clause builder (`group_by`, `distinct`, `select`/`select_merge`, `join`,
      `preload`, `lock`, `with_cte`, `windows`, the set-operation macros) → **`:clause_drop`**.

  `order_by`/`prepend_order_by` are deliberately **not** droppable (an unordered query's row order
  is SQL-unspecified); the implicit-direction flip in `Mutare.Ecto.Ordering` is the reliable
  ordering mutant instead.

  ## A drop weakens the query, or breaks it

  Which one depends on the stages *after* the dropped one, and a stage is mutated alone — a
  pipeline is assembled at runtime, often across functions, and `mutate/2` is offered one call
  at a time — so both kinds are emitted under the same family:

    * **Nothing later needs the stage** — a filtering join, a `group_by`, a `distinct`, a
      `preload`. The mutant is the query without it, and a kill means a test pins what the
      stage contributes.
    * **A later stage needs what it provided** — a join's binding (by position or by `as:`
      name), the `windows` name an `over/2` uses, the `limit` a `with_ties` qualifies, the CTE
      a join reads, a schemaless source's `select`. The mutant is no query at all: it raises
      as the pipeline is built (`with_ties`, a named binding), as Ecto plans it (a positional
      binding, a window, the missing `select`), or at the engine (the CTE's table). Any test
      that executes the query kills it, whatever it asserts — so the kill shows that the stage
      *runs*, not that its effect is tested.
    * **In between**: dropping a join ahead of another runs, with every later positional
      binding shifted onto the freed slot — `[p, c]`'s `c` now names the next join's table.

  None of this reaches the single build. These macros assemble the query at runtime, so a broken
  dependency raises only under its own mutant — the inactive branches, and every other mutant
  in the file, are untouched. The `from` form differs exactly there: Ecto expands the whole
  keyword list at compile time, so a dropped `join:` would leave `where: c.x` naming an unbound
  variable in the metamutant itself. That is why `Mutare.Ecto.Query` drops a `limit:` together
  with its `with_ties:`, and drops only the keys nothing else in the list can need (its "Clause
  drop"); a `from` join drop would first have to prove the binding unreferenced, and none is
  offered. Telling the two kinds apart *here* needs the rest of the pipeline in view (NOTES
  "Stage drops: a dependency break is not told from a weakened query").

  ## A stage that restates what is beneath it

  What a stage does have in view is everything written *beneath* it: its own first argument.
  So one drop is withheld as equivalent: a `with_ties(false)` over a query whose
  written stages show its limit to carry no ties already — a `limit` builds one without, a
  `with_ties` sets the mode it is given (with a binding declaration or without one), a
  `from` says by its `limit:` and `with_ties:` clauses, and every other stage passes it on.
  Over anything unread (a variable, a helper call, the query inside a `from`'s binding
  declaration) the stage may be turning ties *off*, and its drop stays.

  The mirror image is out of view. A tie mode that a **later** `limit` replaces
  (`q |> with_ties(true) |> limit(2)`) is dropped although the built query is the same, like
  the first of two `limit` stages: nothing in the stage shows what follows it.
  """

  alias Mutare.Calls
  alias Mutare.Ecto.{Context, StageDrop, Surface}
  alias Mutare.Ecto.AST.FromCall

  @behaviour Mutare.Ecto.SubMutator

  @doc """
  Stage-drop mutations for an `Ecto.Query` clause macro as tags, or `[]`.
  """
  @spec mutations(Macro.t(), Context.t()) :: [Mutare.Ecto.Tag.t()]
  @impl Mutare.Ecto.SubMutator
  def mutations(node, %Context{}) do
    if restates_tie_mode?(node),
      do: [],
      else: StageDrop.mutations(node, Ecto.Query, &Surface.stage_drop_family/1)
  end

  # `with_ties(q, false)` sets what `q`'s limit already has when the stages written beneath it
  # show the limit to carry no ties. A stage has those in view: they are its own first argument.
  defp restates_tie_mode?(node) do
    case Calls.resolved_call_to(node, Ecto.Query) do
      {:ok, :with_ties, [query | _] = args, _rebuild} ->
        turns_ties_off?(args) and ties_off?(query)

      _other ->
        false
    end
  end

  # Whether a `with_ties(query, binding \\ [], mode)` call leaves its limit without ties. The
  # mode is the last argument at either arity; a call at any other arity is not Ecto's, and
  # says nothing.
  defp turns_ties_off?([_query, mode]), do: not FromCall.enables_ties?(mode)
  defp turns_ties_off?([_query, _binding, mode]), do: not FromCall.enables_ties?(mode)
  defp turns_ties_off?(_args), do: false

  # Whether the written query leaves its limit without ties: a `limit` builds it so, a
  # `with_ties` sets it, a `from` says by its clauses (`FromCall.tie_mode/1`), and every other
  # stage keeps what it was given. Anything else proves nothing: a variable, a helper, a
  # schema, and a `from`'s binding declaration (`p in limit(q, 5)`), which core hands over
  # unresolved, so its calls cannot be told from a same-named function.
  defp ties_off?(query) do
    case Calls.resolved_call_to(query, Ecto.Query) do
      {:ok, :limit, _args, _rebuild} ->
        true

      # Every `with_ties` stops here, whatever its arity: it sets the mode, so it must never
      # reach the stages below that pass one on.
      {:ok, :with_ties, args, _rebuild} ->
        turns_ties_off?(args)

      {:ok, :from, _args, _rebuild} ->
        from_ties_off?(FromCall.parse(query))

      {:ok, stage, [upstream | _], _rebuild} ->
        Surface.macro_kind(stage) in [:condition, :join, :clause] and ties_off?(upstream)

      _other ->
        false
    end
  end

  defp from_ties_off?(%FromCall{source: source} = from) do
    case FromCall.tie_mode(from) do
      :off -> true
      :may_tie -> false
      :inherited -> ties_off?(source)
    end
  end

  defp from_ties_off?(nil), do: false
end
