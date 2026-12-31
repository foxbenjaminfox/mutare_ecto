defmodule Mutare.Ecto.Host.Routing do
  @moduledoc """
  Classifies arguments of registered query macros for `c:Mutare.CallRouting.route_arguments/1`.
  Core follows these routes; `Mutare.Ecto.Host` supplies the targets at `:hosted` positions.

  ## Query sources

  A query source is the normalized call's first argument (`Mutare.Ecto.AST.QueryCall`). Its
  shape determines its treatment, for both `from` and composable `where`/`join`/`limit` stages:

    * A schema alias or atom, table-name string (including interpolation), or `{"table", Schema}` pair
      stays `:raw`. Replacing a table/schema name makes a broken query.
    * An `in` binding declaration stays `:raw`. It is syntax the macro consumes, not an Elixir
      expression. This also withholds mutations inside its queryable (`p in build(n + 1)`);
      the host separately reads the declaration through `Mutare.Ecto.Host.Bindings`.
    * A `fragment(...)` source stays `:raw`: its template and arguments are SQL syntax.
    * A `values(rows, types)` source stays `:raw`: its row keys and declared SQL types
      describe the source's structure and must agree.
    * Every other source routes `:expression`: a variable, function call, nested `from`, or
      upstream pipeline. Core keeps its mutations reachable through the enclosing query stage.

  No shape guess locates the source: at classification the arguments are the written syntax,
  before core resolves the calls inside them, so a source is read by its shape alone.

  ## Query data

    * **`from`** routes its clause list per pair. Expression conditions (`where`/`having`/`on`)
      route `:hosted`; keyword-shorthand conditions route their scalar and pinned values
      `:interpolated`. Literal `limit:`/`offset:` values route `:hosted` for the pin-only bound
      bumps, pinned ones `:interpolated`. An `update:` routes by operation and field (see
      "Pinned values"). Other clause values stay raw for the whole-`from` producers.
      `Mutare.Ecto.AST.FromCall` locates the clauses and reads the source. A binding declaration
      routed `:raw` reaches the macro intact in each whole-call mutant branch, piped or not.
    * **Composable conditions** locate their condition through `Mutare.Ecto.Host.Condition`.
      A predicate routes `:hosted`; a keyword shorthand routes per pair, exactly as in `from`.
      Written binding lists stay raw.
    * **Plain clauses** (`select`/`order_by`/…) keep their data raw. A literal-integer bound
      (`limit`/`offset`) instead routes `:hosted`, using `Mutare.Ecto.Bound`'s literal-only
      guard, and a pinned one `:interpolated`. An `update` routes as in `from`, and
      `with_cte` routes a pinned `as:` query `:interpolated`.
    * **`join`** routes its trailing options per pair: `on:` uses the condition classification,
      while `as:`/`prefix:`/`hints:` stay raw.

  A shorthand routes scalar values through `^` interpolation because Ecto rejects a bare
  selector `case` there. Keys, nil values (`IS NULL`, never `= nil`) and compound values stay
  raw. Those scalar mutants belong to core's producing family, not `:ecto`.
  `Mutare.Ecto.Host.Condition` decides whether a value is a predicate or shorthand once, so
  the host and classifier agree even when a sibling position causes the whole call to be hosted.

  ## Pinned values

  A bound (`limit: ^(page_size + 1)`), a keyword-shorthand value (`where: [age: ^(min + 1)]`)
  or an update field value (`update: [set: [views: ^(n + 1)]]`) routes `:interpolated` when
  the value itself is a `^` pin. Core analyzes the interior as Elixir and leaves the written
  `^` in place. Each family produces the same mutants as it would if the expression were
  bound to a variable first. For example, `limit: ^5` gets core's integer mutants while a
  written `limit: 5` gets the `:bound` bump.

  An update routes through two keyword lists. The operation (`set`, `inc`, `push` or `pull`)
  and field names stay raw. Core descends only into pins that occupy the whole field value.
  This lets `Mutare.Ecto.Dynamic` handle a `dynamic` built there. A written literal, a SQL
  expression such as `p.views + ^n` and a list containing an explicit tuple pair all stay raw.

  These value positions need no protection from `Mutare.Ecto.Island.Policy`. A pin whose
  value Ecto reads as structure (`update: ^instructions`, `set: ^fields`, `order_by: ^…`)
  would need that policy, which only `Mutare.Ecto.Island` applies. A pin inside a larger
  expression (`select: %{v: ^(min * 2)}`) is beyond the reach of the route. Both stay raw.

  In a `from`, a pinned bound that a later occurrence of its key overrides stays raw
  (`limit: ^(a + 1), limit: 5`): Ecto never puts it in the query, so its mutants would be
  equivalent (`Mutare.Ecto.AST.FromCall.effective_clause?/2`). No host stands behind
  `:interpolated` to decline it, as one does behind an overridden literal's `:hosted`, so the
  classifier withholds the route itself. A bound overridden across a pipe is out of view and
  stays mutated.

  Inside a subquery written inline in a condition core follows no route: the region is hosted.
  `Mutare.Ecto.Subquery` hands an inline `from`'s pinned bound to core as an island instead,
  and asks this classifier which bounds those are, so the two share one reading of the rule.

  `:hosted` permits the host to consider a position; it does not promise the host will weave
  it. Declaration and receiving-clause constraints remain `Mutare.Ecto.StaticCondition`'s.
  Whole nodes are still offered to the plugin's mutators regardless of their argument routes.

  `dynamic` and `is_named_binding` register `:raw` instead of using this classifier
  (`Mutare.Ecto.Surface.macro_registrations/0`): neither threads a query. A free-standing
  `dynamic` is still offered whole to `Mutare.Ecto.Dynamic`.
  """

  alias Mutare.Ecto.{Bound, Surface}
  alias Mutare.Ecto.AST.{FromCall, KeywordList}
  alias Mutare.Ecto.Host.Condition
  alias Mutare.CallRouting.{ArgumentRoutes, Call}

  @doc """
  Route the call's arguments — the source, wherever the call was written, is argument 0.
  """
  @spec route_arguments(Call.t()) :: ArgumentRoutes.t()
  def route_arguments(%Call{name: name, arguments: args} = call),
    do: ArgumentRoutes.new(call, treatments(name, args, &Call.resolved_module(call, &1)))

  @doc """
  Per-argument treatments for a registered query macro, over the call's complete argument list
  (a piped source included, at position 0). Returns `[]` for a name the plugin doesn't route.

  `resolve` reads a module name in the arguments through the call site's aliases and the module
  `__MODULE__` names there (`Mutare.CallRouting.Call.resolved_module/2`); the default knows none.
  """
  @spec treatments(atom(), [Macro.t()], resolver()) :: [Mutare.CallRouting.treatment()]
  def treatments(name, args, resolve \\ fn _name -> :error end)

  def treatments(:from, args, resolve) do
    clause_treatment =
      case FromCall.parse_args(args) do
        {source, %KeywordList{} = clauses} ->
          {:keyword, clause_treatments(clauses, source_types(source, resolve), resolve)}

        nil ->
          :raw
      end

    case args do
      [source | rest] ->
        [source_treatment(source) | List.duplicate(clause_treatment, length(rest))]

      [] ->
        []
    end
  end

  def treatments(macro, args, resolve),
    do: route_macro(Surface.macro_kind(macro), macro, args, resolve)

  @typedoc "Reads a module name through the call site's aliases and enclosing module."
  @type resolver :: (Macro.t() -> {:ok, module()} | :error)

  defp route_macro(:condition, _name, args, resolve) do
    # The threaded query (the first argument) is an ordinary expression; its own data positions
    # stay raw. The condition/shorthand overlay then marks what the host/core own.
    base = query_threading_route(args)

    case Condition.locate(:condition, args) do
      # A condition, with its declaration written (`where(q, [u], cond)`) or omitted
      # (`where(q, as(:post).x > 1)`). One whose declaration the plugin cannot interpret routes
      # `:hosted` too and the host declines it — hostability is the host's call, as for a
      # non-hostable `on:`.
      %Condition{index: index} -> List.replace_at(base, index, :hosted)
      # keyword-shorthand form (`where(q, col: v)` / `where(q, [p], col: v)`) — route the trailing
      # keyword list per-pair.
      nil -> shorthand_route(args, base, source_types(List.first(args), resolve))
    end
  end

  defp route_macro(:join, _name, args, resolve) do
    args
    |> query_threading_route()
    |> route_join_options(args, resolve)
  end

  defp route_macro(:clause, name, [_, _ | _] = args, _resolve) do
    # A bound, an update and a CTE each carry their routable data in the last argument.
    base = query_threading_route(args)
    value = List.last(args)

    cond do
      Surface.bound?(name) and Bound.literal?(value) -> route_last(base, :hosted)
      Surface.bound?(name) and pin?(value) -> route_last(base, :interpolated)
      name == :update -> route_last(base, update_treatment(value))
      name == :with_cte -> route_last(base, keyword_treatment(value, &cte_option_treatment/1))
      true -> base
    end
  end

  defp route_macro(:clause, _name, args, _resolve), do: query_threading_route(args)

  # Raw registrations bypass this classifier; direct calls and unknown names yield no routes.
  defp route_macro(:dynamic, _name, _args, _resolve), do: []
  defp route_macro(:raw, _name, _args, _resolve), do: []
  defp route_macro(nil, _name, _args, _resolve), do: []

  # Both keyword levels are structural. Only a field's value can be a parameter.
  defp update_treatment(updates), do: keyword_treatment(updates, &update_op_treatment/1)

  defp update_op_treatment(%KeywordList.Entry{key: op, value: fields})
       when op in [:set, :inc, :push, :pull],
       do: keyword_treatment(fields, &pinned_value_treatment/1)

  defp update_op_treatment(_entry), do: :raw

  defp keyword_treatment(node, classify) do
    case KeywordList.nonempty(node) do
      %KeywordList{entries: entries} -> {:keyword, Enum.map(entries, classify)}
      nil -> :raw
    end
  end

  # `with_cte(query, name, as: ^cte)`'s options route per pair: a **pinned** `as:` value is an
  # Elixir expression computing the CTE's query — routed `:interpolated`, so Mutare mutates it
  # where it is written exactly as it does the same query bound to a variable beforehand
  # (`popular = from(…); … |> with_cte("popular", as: ^popular)`).
  # An `as:` written as SQL (`fragment("…")`) and every other option (`materialized:`,
  # `operation:`) stay raw.
  defp cte_option_treatment(%KeywordList.Entry{key: :as} = entry),
    do: pinned_value_treatment(entry)

  defp cte_option_treatment(_entry), do: :raw

  defp pinned_value_treatment(%KeywordList.Entry{value: value}),
    do: if(pin?(value), do: :interpolated, else: :raw)

  # A value that is itself a `^` pin, the one shape core's `:interpolated` descends rather than
  # pins.
  defp pin?(value), do: match?({:^, _meta, [_interior]}, value)

  # The first argument is the source and the remainder stay raw until the
  # condition/bound/options overlay. Registered :any arities include the empty form.
  defp query_threading_route([]), do: []

  defp query_threading_route([queryable | rest]),
    do: [source_treatment(queryable) | List.duplicate(:raw, length(rest))]

  # A query source: an ordinary expression — a variable, a `from(…)`, a nested
  # pipe, a function call, a conditional — whose upstream mutations core reaches by descending
  # it (a bare variable routes `:expression` harmlessly: core finds no candidates on it), unless
  # it is a structural queryable, which stays raw.
  @doc false
  @spec source_treatment(Macro.t()) :: :raw | :expression
  def source_treatment({:in, _meta, [_bindings, _queryable]}), do: :raw
  def source_treatment({:fragment, _meta, args}) when is_list(args), do: :raw
  def source_treatment({:values, _meta, [_rows, _types]}), do: :raw

  def source_treatment(node),
    do: if(structural_queryable?(node), do: :raw, else: :expression)

  # An `Ecto.Queryable` written as a table/schema *name* rather than computed: a schema alias
  # (`Post` — core's `:alias` family would swap it for a nonexistent module), a table-name string
  # (`"posts"`, plain or interpolated — core's `:string` family would name a nonexistent table),
  # or the `{"table", Schema}` pair. Read through Sourceror's literal wrapper: a string/tuple
  # literal is block-wrapped, an alias is not.
  defp structural_queryable?(node) do
    case Mutare.AST.unwrap_literal(node) do
      {:__aliases__, _meta, _segments} -> true
      module when is_atom(module) and module not in [nil, true, false] -> true
      {_table, _schema} -> true
      value -> is_binary(value) or Mutare.AST.string_binary?(value)
    end
  end

  # A standalone `join/4,5`'s trailing options list (`on:`, plus the DSL data keys `as:`/`prefix:`/
  # `hints:`) routes **per-pair**, exactly as the `from` form's clause list does: only the `on:`
  # value carries a condition, and it routes by shape through the same `condition_treatment/1` —
  # `:hosted` for an expression condition (nested `:hosted` is delivered to `host/2` like any
  # other), per-pair `{:keyword, …}` for the keyword shorthand (`on: [views: 5]`), whose scalar
  # values core then mutates `^`-pinned. Routing the whole list `:hosted` instead would leave a
  # shorthand `on:` unmutated in every family: the host's catalog reads SQL conditions, not keyword
  # pairs, so it produces nothing there, while the `:hosted` mark keeps core out.
  #
  # Hostability is *not* re-decided here — a non-hostable `on:` (a multi-`on:` or `assoc` join,
  # `Mutare.Ecto.Host.JoinOn`) still routes `:hosted` and the host declines it, as in the `from`
  # form. A trailing argument that is no keyword list (`join(q, :inner, [u], p in Post)`) keeps the
  # base routing.
  defp route_join_options(routing, args, resolve) do
    # The joined queryable precedes the options: `join(q, :inner, [p], c in Comment, on: …)`.
    types = source_types(Enum.at(args, -2), resolve)

    case args |> List.last() |> KeywordList.nonempty() do
      %KeywordList{entries: entries} ->
        route_last(routing, {:keyword, Enum.map(entries, &join_option_treatment(&1, types))})

      nil ->
        routing
    end
  end

  # One join option's treatment: `on:` is the condition (routed by shape); every other option names
  # DSL data (`as: :post`, `prefix: "x"`, `hints:`) and stays raw.
  defp join_option_treatment(entry, types) do
    if entry.key == :on, do: condition_treatment(entry.value, types), else: :raw
  end

  # Overlay `treatment` on the trailing argument's slot. Every overlay the classifier places
  # outside a condition position sits last — the bound value, the join options, the shorthand
  # pairs — and `routes` carries one slot per argument, so the last slot is that argument's.
  defp route_last(routes, treatment), do: List.replace_at(routes, -1, treatment)

  # === keyword-shorthand routing =============================================

  # No predicate located → maybe a keyword filter, written with or without a binding list before
  # it (`where(q, col: v)` / `where(q, [p], col: v)`). Route the trailing argument
  # `{:keyword, value_treatments}` so core mutates each scalar value `^`-pinned, leaving keys and
  # nil/compound values alone. Anything else trailing (a lone binding list, `[]`) → default.
  defp shorthand_route(args, default, types) do
    case args |> List.last() |> Condition.shape() do
      {:keyword_filter, pairs} -> route_last(default, {:keyword, pair_treatments(pairs, types)})
      :pairless_list -> default
      # Reached only by an arity the macro does not have — an argless call (`List.last([])` is
      # `nil`, which is no list), a lone `where(q)`: a trailing predicate at a real arity is what
      # `Condition.locate/2` would have located.
      {:predicate, _kind} -> default
    end
  end

  # A `from`'s clause list, one treatment per clause: a `where`/`having` clause routes by its
  # condition value (below); a bound clause (`limit:`/`offset:`) routes `:hosted` iff its value
  # is a literal integer (the pin-only bound bump) and `:interpolated` iff it is a pin that
  # reaches the query. An update routes per operation and field. Other clauses stay raw.
  #
  # A keyword filter's columns belong to the source (`where:`/`having:`), or to the join the
  # `on:` follows, and are typed by it (`source_types/2`).
  defp clause_treatments(%KeywordList{entries: entries} = clauses, source_types, resolve) do
    entries
    |> Enum.with_index()
    |> Enum.map_reduce(source_types, fn {entry, index}, types ->
      types =
        if Surface.from_clause?(entry.key, :join_binding),
          do: source_types(entry.value, resolve),
          else: types

      column_types = if entry.key == :on, do: types, else: source_types
      {clause_treatment(entry, column_types, pinned_bound?(clauses, index)), types}
    end)
    |> elem(0)
  end

  defp clause_treatment(entry, types, pinned?) do
    cond do
      Surface.from_clause?(entry.key, :hosted) -> condition_treatment(entry.value, types)
      # Even a wrongly-`:hosted` entry weaves nothing: `Bound.literal?/1` is `Bound.tags/1`
      # non-emptiness, so a pin/expression bound that slipped through yields an empty target
      # list, and a hostable non-bound key is re-gated by `Surface` on the host side. An
      # *overridden* bound (`limit: 5, limit: 10`'s `5`) likewise routes `:hosted` by shape and
      # is declined by the host (`FromCall.effective_clause?/2`) — like a non-hostable `on:`,
      # hostability is not re-decided here.
      # mutare:ignore[logical] equivalent — see above
      Surface.bound?(entry.key) and Bound.literal?(entry.value) -> :hosted
      pinned? -> :interpolated
      entry.key == :update -> update_treatment(entry.value)
      true -> :raw
    end
  end

  # Whether the clause at `index` of a `from`'s clause list is a pinned bound whose interior is
  # core's (moduledoc "Pinned values"): a `limit:`/`offset:` whose value *is* a `^` pin, at an
  # occurrence that reaches the query (`Mutare.Ecto.AST.FromCall.effective_clause?/2`).
  #
  # The classifier routes by it, and `Mutare.Ecto.Subquery` asks it for an inline `from`, where
  # no route is followed: one reading of the rule, so the two spellings cannot drift apart.
  @doc false
  @spec pinned_bound?(KeywordList.t(), non_neg_integer()) :: boolean()
  def pinned_bound?(%KeywordList{entries: entries} = clauses, index) do
    %KeywordList.Entry{key: key, value: value} = Enum.fetch!(entries, index)
    Surface.bound?(key) and pin?(value) and FromCall.effective_clause?(clauses, index)
  end

  # The treatment for one condition value, wherever a condition is written as a keyword value — a
  # `from` clause (`where:`/`having:`/`on:`) or a standalone `join`'s `on:` option — by the
  # classification the host itself reads (`Mutare.Ecto.Host.Condition.shape/1`), so the two can
  # never disagree about who owns a position: a predicate — a top-level interpolation
  # `where: ^cond` included, whose interior the host sub-contracts to core (`Mutare.Ecto.Island`)
  # — is `:hosted`; a keyword filter (`where: [active: true]`, `on: [views: 5]`) routes its pairs
  # individually; a list with no pair to route (`where: []`) is left raw.
  defp condition_treatment(value, types) do
    case Condition.shape(value) do
      {:predicate, _kind} -> :hosted
      {:keyword_filter, pairs} -> {:keyword, pair_treatments(pairs, types)}
      :pairless_list -> :raw
    end
  end

  # The written-shorthand application of the condition-position keyword rule: a pair's **key
  # names a column** (left raw by the per-pair routing itself), only its value routes. The same
  # rule's *pin-side* application — a keyword filter interior a pin computes, where no call
  # shape exists to route — lives in `Mutare.Ecto.Island.subcontracted/4`'s key-set guard.
  defp pair_treatments(%KeywordList{entries: entries}, types) do
    Enum.map(entries, &pair_treatment(&1.key, &1.value, types))
  end

  # The treatment for one shorthand pair's *value*: a scalar literal (string, number, boolean — but
  # not `nil`) is routed `:interpolated`: core's literal families mutate it, delivered through `^`
  # interpolation (the query position needs the pin). A `nil` (an `IS NULL` predicate, never
  # `= nil`) and any compound value are left raw (`:raw`) — interpolation routing of a written
  # value is scalar-only, since a compound value would mutate nested nodes where a bare selector
  # still poisons. A value that is already a pin routes `:interpolated` whatever its interior
  # and its column's type: core descends it as Elixir, and Ecto casts it as it did before
  # (moduledoc "Pinned values").
  #
  # Interpolation changes how Ecto converts the value, though. The planner only `dump/1`s a
  # written literal through the column's type, but `cast/1`s a parameter first, and a custom
  # type's `cast/1` may change a value its `dump/1` accepts (a type that downcases), so the
  # baseline would bind another value than the one written. So a pair whose column's type is
  # known not to be one of the primitive types below stays raw, and its value unmutated. For
  # those types, `cast/1` leaves every literal `dump/1` accepts unchanged; `:binary_id` is not
  # among them (`Ecto.UUID.cast/1` downcases). A column whose type cannot be read is still
  # interpolated, a known limitation. `source_types/2` says which sources are read; the rest
  # are a variable, a module attribute, a helper call, `with_named_binding/3`, a subquery over
  # anything but a named schema, and an `assoc/2` join.
  @literal_types [:any, :id, :integer, :float, :boolean, :string, :binary, :decimal]

  defp pair_treatment(key, value, types) do
    if pin?(value) or (scalar_literal?(value) and literal_typed?(types, key)),
      do: :interpolated,
      else: :raw
  end

  defp literal_typed?({:schema, schema}, key),
    do: schema.__schema__(:type, key) in [nil | @literal_types]

  defp literal_typed?(_schemaless_or_unknown, _key), do: true

  # How a queryable types its columns, as far as its written name tells: `{:schema, module}`
  # (a schema module, resolved through the call site's aliases and enclosing module, or written
  # as an atom), `:schemaless` (a table name, whose keyword values Ecto types `:any`), or
  # `:unknown`. Which module `__MODULE__` names, and where it names none, is
  # `Mutare.CallRouting.Call.resolved_module/2`'s rule; a name it cannot resolve is unknown.
  defp source_types({:in, _meta, [_binding, queryable]}, resolve),
    do: source_types(queryable, resolve)

  defp source_types(queryable, resolve) do
    case Mutare.AST.unwrap_literal(queryable) do
      {_table, schema} ->
        source_types(schema, resolve)

      table when is_binary(table) ->
        :schemaless

      {:|>, _, [source, {head, _, args}]} when is_list(args) ->
        threaded_types(head, [source | args], resolve)

      {head, _, [_source | _] = args} = node ->
        with nil <- named_schema(node, resolve), do: threaded_types(head, args, resolve)

      node ->
        named_schema(node, resolve) || :unknown
    end
  end

  # A schema named where it is used: an alias or `__MODULE__` (read through the call site),
  # or a module written as an atom (`:"Elixir.MyApp.Post"`), which names itself.
  defp named_schema({:__aliases__, _meta, _segments} = name, resolve),
    do: schema_types(resolve.(name))

  defp named_schema({:__MODULE__, _meta, context} = name, resolve) when is_atom(context),
    do: schema_types(resolve.(name))

  defp named_schema(module, _resolve) when is_atom(module) and module not in [nil, true, false],
    do: schema_types({:ok, module})

  defp named_schema(_node, _resolve), do: nil

  # A call that keeps its first argument's source keeps that source's schema: a query stage,
  # or one of the `Ecto.Query` functions that only strip or reorder what a query already has.
  # `subquery` keeps it only over a schema named in place: a subquery's columns are its
  # query's selection, which a `select` anywhere beneath it changes. `with_named_binding/3`
  # is not followed, since its function argument may build any query.
  #
  # Nested calls have no resolution metadata yet. For an unqualified call, matching the Ecto
  # name conservatively withholds a pin on a custom column. A qualified call must name
  # Ecto.Query.
  @source_keeping_functions [
    exclude: 2,
    first: 1,
    first: 2,
    last: 1,
    last: 2,
    reverse_order: 1,
    put_query_prefix: 2,
    recursive_ctes: 2
  ]

  defp threaded_types({:., _, [module, name]}, args, resolve) when is_atom(name) do
    if resolve.(module) == {:ok, Ecto.Query},
      do: threaded_types(name, args, resolve),
      else: :unknown
  end

  defp threaded_types(:subquery, [source | options], resolve) when length(options) <= 1,
    do: named_schema(Mutare.AST.unwrap_literal(source), resolve) || :unknown

  defp threaded_types(name, [source | _] = args, resolve) when is_atom(name) do
    if Surface.macro_kind(name) in [:from, :condition, :join, :clause] or
         {name, length(args)} in @source_keeping_functions,
       do: source_types(source, resolve),
       else: :unknown
  end

  defp threaded_types(_head, _args, _resolve), do: :unknown

  defp schema_types({:ok, module}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 2),
      do: {:schema, module},
      else: :unknown
  end

  defp schema_types(:error), do: :unknown

  # A scalar literal, excluding `nil` — an atom, but an `IS NULL`, not core's to pin. `true`/`false`
  # are atoms too and *are* pinnable. `literal_value/1` reads the value through Sourceror's wrapper
  # (and a bare scalar) and yields only numbers, binaries, and atoms — its own clauses admit
  # nothing else — so once `nil` is out, every hit is a pinnable scalar. (Spelling the kinds out
  # again is what Elixir 1.20's type checker flags as a test that always succeeds.)
  defp scalar_literal?(value) do
    case Mutare.AST.literal_value(value) do
      {:ok, nil} -> false
      {:ok, _scalar} -> true
      :error -> false
    end
  end
end
