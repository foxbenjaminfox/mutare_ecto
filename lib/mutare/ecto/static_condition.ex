defmodule Mutare.Ecto.StaticCondition do
  @moduledoc """
  The condition the host cannot weave, and its whole-call delivery.

  The host delivers a hosted condition's mutants by weaving: the condition becomes a
  `^`-pinned `dynamic/2` that re-declares the condition's bindings (`Mutare.Ecto.Host`). Some
  conditions cannot take that form, though each is valid as written.

  **A subquery in a `having`.** Weaving changes how Ecto builds the clause — from the
  compile-time filter builder to the runtime dynamic path — and the two do not accept the same
  expressions:

      from p in "posts",
        group_by: p.user_id,
        having: count(p.id) > subquery(from t in "thresholds", select: max(t.value))

  Written statically this is valid; as `having: ^dynamic([p], …)` Ecto raises "subqueries are
  not allowed in `having` expressions". It raises when the query is **built**, not when the
  module compiles, and it raises on the woven *original* branch as readily as on a mutant — so
  weaving it would break the unmutated code path of every test that reaches the function.

  **A binding declaration the plugin cannot re-declare** — a computed index (`[{p, index}]`) or
  an interpolated name that calls a function (`[{^name(), p}]`), each of which a re-declaration
  would evaluate a second time (`Mutare.Ecto.Host.Bindings`). The woven `dynamic/2` has no
  faithful binding list to carry, and an empty one would leave the condition's variables
  unbound. A condition that is itself a `^` pin is the exception: it is woven pin-only, with no
  `dynamic/2` and so no bindings (`Mutare.Ecto.Host.Target`'s root-pin rule), whatever the
  declaration.

  **Repeated explicit `on:` predicates.** Ecto combines these before escaping the join's
  condition, so each written predicate must be rebuilt statically. A sole explicit predicate
  on an association join can weave: Ecto attaches association constraints later, in planning.

  **A filter that is, or may become, the literal `true`.** Before Ecto 3.14.3, Ecto's runtime
  filter path discards a `where`/`having` condition that expands to `true`, whatever its operator
  (`Ecto.Query.Builder.Filter.apply/3`); the static build keeps it. (From 3.14.3 the runtime
  path keeps a `true` that an `or_` filter is combined with, and this rule only rebuilds what
  could have been woven.) Alone the discard loses nothing, but
  `where: false, or_where: true` becomes `where: false`, and `where: true, or_where: p.x > 1`
  becomes `where: p.x > 1`. A woven branch that is the literal `true` is lost the same way,
  whether it is the original (baseline rows change) or a mutant (`or_where: coalesce(true, x)`
  → `true` delivers another query than it reports). So a filter condition is rebuilt when it,
  or a mutant of the plugin's own catalog, is the literal `true`, read through the `filter/1`
  that Ecto's escape erases (`filter(true)`). A pin's mutants cannot be:
  they keep the pin. A join's `on:` keeps a `true` on both paths.

  **An overridden bound that holds a pin.** Of `limit: ^a, limit: 5` only the `5` reaches the
  query (`Mutare.Ecto.AST.FromCall.effective_clause?/2`), and while the `from` is built at
  compile time Ecto replaces the first limit before anything evaluates `a`. A woven condition
  makes the `from` runtime from where it stands: a limit written after it is applied at runtime,
  its pin evaluated, and one written before it is still in the query when the condition's
  builder is called. So a condition is rebuilt when a pinned occurrence of a last-wins key is
  overridden after it, wherever that occurrence stands.

  **A condition typed by its clause.** The static builder escapes a condition as `:boolean`, the
  dynamic one as `:any`, and the type reaches whatever the condition passes it on to:
  `coalesce`'s operands, arithmetic operands, a unary minus. A pin there is cast by that type
  (`where: coalesce(^"true", false)` binds `true` statically and the string `"true"` in a
  dynamic, which SQLite reads as false), and a non-boolean literal there is tagged with it. So a
  condition is rebuilt when a pin or a non-boolean literal takes the condition's own type, in the
  condition or in a catalog mutant of it. A root pin is exempt: it is woven pin-only, never into
  a `dynamic/2`, and Ecto builds it at runtime natively too.

  **A fragment splice.** `fragment("? IN (?)", p.id, splice(^values))` writes one placeholder per
  list element, each naming the one parameter the list is (`Ecto.Query.Builder.splice!/2`). The
  static planner binds the list's elements once; the dynamic path appends the parameter at each
  placeholder, so a woven `values = [1, 2]` binds four values to two placeholders and the
  baseline fails. So a condition that splices is rebuilt.

  **A call Ecto can only be expanding** (`Mutare.Ecto.Walk.opaque_call?/2`): an author macro,
  registered or not, or a module attribute. Its expansion is escaped with the condition, and the
  source does not show it: `member_sql(p.id, ^values)` may expand to the splice above, and
  `over_threshold(p)` to a subquery the `having` rejects in a dynamic. So a condition holding one
  is rebuilt, whatever the expansion turns out to be. A pin's interior and a subquery wrapper's
  argument (`exists(from …)`) are not read: Ecto evaluates both as Elixir, apart from the
  condition's escape, so a call there expands the same way on either path. An ignore directive
  leaves delivery intact; it is not a baseline-safety switch.

  ## The rule

  `delivery/5` applies the configured policy, rebuilds a filter that is or may become the literal
  `true`, a condition before the override of a pinned bound, a condition typed by its clause, one that splices and one holding a call Ecto can
  only be expanding (above), then `delivery/4` decides from the receiving
  clause, the expression, its predicate kind, and the declaration it is read under. A condition is **rebuilt** when the
  expression carries a subquery (`Mutare.Ecto.Subquery.present?/1`) that the clause rejects in a
  dynamic (`Mutare.Ecto.Surface.dynamic_subqueries?/1` — everything but `where`/`or_where`), or when
  it is not a `:root_pin` and its declaration does not read (`t:Mutare.Ecto.Host.Bindings.result/0`
  is `:error`); every other condition is **woven**. Both the host and `mutations/2` enumerate the
  same conditions (`Mutare.Ecto.Host.Condition`) and ask `delivery/5` of each, so each condition is
  delivered once: woven, or rebuilt here.

  Only a **predicate** is either's, and `Mutare.Ecto.Host.Condition` locates nothing else
  (`Mutare.Ecto.Host.Condition.shape/1`). A keyword filter carries a subquery as readily
  (`having: [score: subquery(…)]` — Ecto's filter builder accumulates a pair value's), and sits
  under an unread declaration as readily, but the weave would carry nothing for it — its pairs
  are routed to core one by one — so neither is this module's rebuild, which would otherwise
  read the list as a predicate and rename its column keys.

  ## Delivery

  Hosting is a delivery optimization, not a semantic category. The mutants are the ones the
  weave would have carried — the plugin's own catalog (`Mutare.Ecto.Host.Catalog.own_catalog/2`)
  and the `^`-pin interiors sub-contracted to core (`Mutare.Ecto.Island`) — each delivered as
  the **whole call** rebuilt around one mutated condition, through Mutare's ordinary in-place
  selector (the delivery `Mutare.Ecto.Dynamic` and `Mutare.Ecto.Query` use). Every selector
  branch is then a statically built clause under the written declaration, which Ecto accepts. A
  catalog mutant still reports at the expression it changed (`Mutare.Ecto.Walk` anchors it); a
  pin-interior mutant reports at the whole call, as it does from `Mutare.Ecto.Dynamic`. The
  `families:` filter and equivalence notes apply as on any `mutate/2` path.

  The subquery rule follows Ecto's current behaviour without depending on it: were a later Ecto
  to accept the dynamic form, this delivery would remain valid, only more verbose than the weave.
  """

  alias Mutare.Ecto.{AST, Context, Island, Subquery, Surface, Tag, Walk}
  alias Mutare.Ecto.AST.{FromCall, KeywordList, QueryCall}
  alias Mutare.Ecto.AST.KeywordList.Entry
  alias Mutare.Ecto.Host.{Bindings, Catalog, Condition, JoinOn}

  @behaviour Mutare.Ecto.SubMutator

  @filters [:where, :or_where, :having, :or_having]

  @typedoc """
  The clause receiving a condition (`Mutare.Ecto.Host.JoinOn.receiver/0`), or, as
  `{:static_from, receiver}`, one in a `from` whose other clauses the runtime path would
  build differently (`from_receiver/3`).
  """
  @type receiver :: JoinOn.receiver() | {:static_from, JoinOn.receiver()}

  @doc """
  The receiver of the condition at `index` of a `from`'s `clauses`. A `from` is built
  statically only up to its first runtime clause, and a woven condition is one: every clause
  after it is applied at runtime, where Ecto's filter builder discards a filter that is the
  literal `true` (see "A filter that is, or may become, the literal `true`"). So a condition
  followed by a filter that is, or may expand to, the literal `true` (or `[]`, which Ecto
  escapes to it) is rebuilt. So is one that a pinned bound is overridden after (see "An
  overridden bound that holds a pin").
  """
  @spec from_receiver(atom(), KeywordList.t(), non_neg_integer()) :: receiver()
  def from_receiver(key, %KeywordList{entries: entries} = clauses, index) do
    receiver = JoinOn.from_receiver(key, clauses, index)

    if entries |> Enum.drop(index + 1) |> Enum.any?(&discarded_at_runtime?/1) or
         evaluates_overridden_pin?(entries, index),
       do: {:static_from, receiver},
       else: receiver
  end

  # Whether a pinned occurrence of a last-wins key, before or after the condition at `index`,
  # is overridden by an occurrence after it.
  defp evaluates_overridden_pin?(entries, index) do
    entries
    |> Enum.with_index()
    |> Enum.any?(fn {%Entry{key: key, value: value}, at} ->
      Surface.last_wins?(key) and pinned?(value) and
        entries |> Enum.drop(max(at, index) + 1) |> Enum.any?(&(&1.key == key))
    end)
  end

  defp pinned?(value) do
    {_value, found?} =
      Macro.prewalk(value, false, fn
        {:^, _meta, [_interior]} = node, _found? -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  defp discarded_at_runtime?(%Entry{key: key, value: value}),
    do: key in @filters and (may_expand_to_true?(escaped(value)) or AST.unwrap_list(value) == [])

  @typedoc "How one hosted condition's mutants are delivered — see `delivery/4`."
  @type delivery :: {:woven, bindings :: [Macro.t()]} | :rebuilt

  @doc """
  How the host delivers `condition`, a predicate of `kind` (`Mutare.Ecto.Host.Condition.shape/1`)
  received by `clause` (a condition macro's name, a `from` clause key, or `:on`) under the
  declaration `bindings` reads as: `{:woven, list}`, carrying the binding list the woven
  `dynamic/2` re-declares (none for a `:root_pin`, which is woven without one), or `:rebuilt`, by
  `mutations/2` — see "The rule" in the moduledoc.
  """
  @spec delivery(receiver(), Macro.t(), Condition.predicate_kind(), Bindings.result()) ::
          delivery()
  def delivery({:on, :combined}, _condition, _kind, _bindings), do: :rebuilt
  def delivery({:static_from, _receiver}, _condition, _kind, _bindings), do: :rebuilt

  def delivery(clause, condition, kind, bindings) do
    if weavable?(clause, condition), do: woven(kind, bindings), else: :rebuilt
  end

  @doc "Apply the configured delivery policy before considering automatic hosting."
  @spec delivery(
          receiver(),
          Macro.t(),
          Condition.predicate_kind(),
          Bindings.result(),
          Mutare.Ecto.Config.t()
        ) :: delivery()
  def delivery(_clause, _condition, _kind, _bindings, %{condition_delivery: :static}),
    do: :rebuilt

  def delivery({:static_from, _receiver}, _condition, _kind, _bindings, _config), do: :rebuilt

  def delivery(clause, condition, kind, bindings, %{condition_delivery: :auto} = config) do
    # A root pin is woven pin-only, as it is built natively: Ecto's runtime path either way.
    originals = if kind == :root_pin, do: [], else: [condition]
    branches = originals ++ for(tag <- Catalog.own_catalog(condition, config), do: tag.node)

    if escapes_unseen?(condition) or Enum.any?(branches, &static_only?(clause, &1)),
      do: :rebuilt,
      else: delivery(clause, condition, kind, bindings)
  end

  # Whether escaping `condition` meets a splice, written or brought by a call Ecto can only be
  # expanding, or anything else such a call may bring (see "A fragment splice" and "A call Ecto
  # can only be expanding"). A catalog mutant keeps the original's splices and calls, so the
  # original alone is read.
  defp escapes_unseen?(condition) do
    escaped = escaped_part(condition)
    splices?(escaped) or Walk.contains_opaque_call?(escaped)
  end

  # The part of `condition` Ecto escapes with it: a pin's interior and a subquery wrapper's
  # argument are Elixir, evaluated apart from the escape, and are pruned. The pin and the
  # wrapper stay, since a parent reads its operand's form (`type(^n, :integer)` is Ecto's,
  # `Walk.typable?/1`, where `type(:pin, :integer)` would be an expansion).
  defp escaped_part(condition) do
    Macro.prewalk(condition, fn
      {:^, meta, [_interior]} ->
        {:^, meta, [:pruned]}

      {head, meta, [_argument]} = node ->
        if Subquery.wrapper?(node), do: {head, meta, [:pruned]}, else: node

      node ->
        node
    end)
  end

  defp splices?(escaped) do
    {_escaped, found?} =
      Macro.prewalk(escaped, false, fn
        {:splice, _meta, [_value]} = node, _found? -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  # A branch the runtime path would build differently from the static one (see "A filter that
  # is, or may become, the literal `true`" and "A condition typed by its clause").
  defp static_only?(clause, branch) do
    (clause in @filters and may_expand_to_true?(escaped(branch))) or clause_typed?(branch)
  end

  # Ecto's escape erases `filter/1` (`filter(true)` is `true`), so it cannot hide a `true`.
  defp escaped({:filter, _meta, [expression]}), do: escaped(expression)
  defp escaped(expression), do: expression

  # An author macro, or any call Ecto can only be expanding, may expand to `true`.
  defp may_expand_to_true?(branch),
    do: Mutare.AST.literal_value(branch) == {:ok, true} or Walk.opaque_call?(branch)

  # Whether a pin or a non-boolean literal takes the condition's own type: it is the condition,
  # or reached from it only through forms that pass their expected type on to their operands
  # (`Ecto.Query.Builder.escape/5`): `coalesce`'s and arithmetic's operands, a unary minus's,
  # `filter`'s aggregate (not its condition), `count(x, :distinct)`'s `x`, and a window's
  # function. `and`/`or`/`not`, the comparisons and the other calls fix their operands' types
  # instead, and so stop the descent.
  defp clause_typed?({:^, _meta, [_interior]}), do: true

  defp clause_typed?({:coalesce, _meta, [left, right]}),
    do: clause_typed?(left) or clause_typed?(right)

  # Ecto escapes `filter/1,2` only; any other arity is a call it expands.
  defp clause_typed?({:filter, _meta, [aggregate]}), do: clause_typed?(aggregate)
  defp clause_typed?({:filter, _meta, [aggregate, _condition]}), do: clause_typed?(aggregate)

  # A window's function is read in its own grammar: any other call there is expanded.
  defp clause_typed?({:over, _meta, [function | _window]} = node) do
    if Walk.window?(node),
      do: Walk.expanded_argument?(node, 0) or clause_typed?(function),
      else: Walk.opaque_call?(node)
  end

  defp clause_typed?({:count, _meta, [argument, modifier]} = node) do
    if Mutare.AST.literal_value(modifier) == {:ok, :distinct},
      do: clause_typed?(argument),
      else: Walk.opaque_call?(node)
  end

  defp clause_typed?({:-, _meta, [operand]}), do: clause_typed?(operand)

  # Ecto escapes a string or word-list sigil as a literal, typed like any other.
  defp clause_typed?({sigil, _meta, [_contents, _modifiers]})
       when sigil in [:sigil_s, :sigil_S, :sigil_w, :sigil_W],
       do: true

  defp clause_typed?({op, _meta, [left, right]}) when op in [:+, :-, :*, :/],
    do: clause_typed?(left) or clause_typed?(right)

  defp clause_typed?(node) do
    case Mutare.AST.literal_value(node) do
      {:ok, value} -> not is_boolean(value) and value != nil
      # An author macro, or any call Ecto can only be expanding, may expand to either.
      _expression -> Walk.opaque_call?(node)
    end
  end

  # A root pin's weave re-declares nothing, so its declaration is never read.
  defp woven(:root_pin, _bindings), do: {:woven, []}
  defp woven(:expression, {:ok, list}), do: {:woven, list}
  defp woven(:expression, :error), do: :rebuilt

  @doc """
  The half of `delivery/4` read off the clause and the expression alone: whether `clause`
  accepts `condition` as a `^`-pinned `dynamic/2` — false only for a subquery in a clause that
  rejects a dynamic one.
  """
  @spec weavable?(atom(), Macro.t()) :: boolean()
  def weavable?(clause, condition),
    do: Surface.dynamic_subqueries?(clause) or not Subquery.present?(condition)

  @doc """
  Every single-point mutant of each hosted condition in `call` that `delivery/4` rebuilds, as
  the **whole call** rebuilt around the mutated condition — a condition macro
  (`having(q, [p], …)`, direct or piped), a standalone `join`'s `on:`, or a `from`'s keyword
  clauses. `[]` for a call with no such condition, which is nearly every call.
  """
  @spec mutations(QueryCall.t(), Context.t()) :: [
          Mutare.Ecto.SubMutator.tagged() | Mutare.Mutator.Mutation.t()
        ]
  @impl Mutare.Ecto.SubMutator
  def mutations(%QueryCall{name: :from} = call, context) do
    case FromCall.parse(call) do
      %FromCall{source: source, clauses: clauses} = from ->
        conditions = Condition.from_indices(clauses)

        KeywordList.flat_map(clauses, fn %Entry{key: key, value: condition}, index ->
          case Map.fetch(conditions, index) do
            {:ok, kind} ->
              bindings = Bindings.from(source, Bindings.visible_to(clauses, index))

              rebuilt(
                from_receiver(key, clauses, index),
                condition,
                kind,
                bindings,
                context,
                fn mutated ->
                  from |> FromCall.replace_clause(index, mutated) |> FromCall.to_ast()
                end
              )

            :error ->
              []
          end
        end)

      nil ->
        []
    end
  end

  # `Mutare.Ecto.Dispatcher` calls this for the `:from`, `:condition`, and `:join` kinds only.
  def mutations(%QueryCall{name: macro, args: args} = call, context) do
    case Surface.macro_kind(macro) do
      :condition ->
        condition_mutations(call, Condition.locate(:condition, args), context)

      :join ->
        Enum.flat_map(Condition.locate_on(args), &join_mutations(call, &1, context))
    end
  end

  defp condition_mutations(%QueryCall{name: macro} = call, %Condition{} = located, context) do
    %Condition{node: condition, index: index, kind: kind, declaration: declaration} = located
    bindings = Bindings.declarations(declaration)
    rebuilt(macro, condition, kind, bindings, context, &QueryCall.replace_arg(call, index, &1))
  end

  defp condition_mutations(_call, nil, _context), do: []

  defp join_mutations(
         %QueryCall{args: args} = call,
         {condition, kind, arg_index, pair_index},
         context
       ) do
    options = args |> Enum.at(arg_index) |> KeywordList.parse()

    rebuilt(
      JoinOn.standalone_receiver(args),
      condition,
      kind,
      Bindings.join(args),
      context,
      fn mutated ->
        options = KeywordList.put_value(options, pair_index, mutated)
        QueryCall.replace_arg(call, arg_index, KeywordList.to_ast(options))
      end
    )
  end

  # The weave's own mutant set (`Mutare.Ecto.Host.Catalog.mutants/2`'s two halves), each
  # delivered through `rebuild` instead — for a predicate the host leaves to this module, and
  # only for one.
  defp rebuilt(clause, condition, kind, bindings, %Context{config: config} = context, rebuild) do
    case delivery(clause, condition, kind, bindings, config) do
      {:woven, _bindings} ->
        []

      :rebuilt ->
        own = for tag <- Catalog.own_catalog(condition, config), do: Tag.map_node(tag, rebuild)

        # mutare:ignore[operand_swap] equivalent — two independent mutant lists, consumed as a set
        own ++ Island.subcontracted(condition, :condition, context, rebuild)
    end
  end
end
