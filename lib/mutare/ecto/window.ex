defmodule Mutare.Ecto.Window do
  @moduledoc false
  # The grammar inside over/2, shared by the fragment and value-expression walks.
  # Option/direction keys and shorthand columns are structure; expression operands remain
  # walkable. A pin in a window description computes structure, not a scalar parameter.
  # The window's function is Ecto's only if `Ecto.Query.WindowAPI` names it: Ecto expands any
  # other call there (`Mutare.Ecto.Walk.expanded_argument?/2`), so `over(coalesce(a, b))` is an
  # author macro, neither mutated nor entered.
  #
  # ## Counts that start at one
  #
  # `ntile`'s bucket count and `nth_value`'s row number start at one, and the engine rejects
  # the query that asks for less. `count_guard/1` is the whole rule, and both producers of a
  # query mutant ask it: the walk every catalog is read through (`Mutare.Ecto.Walk.mutants/4`)
  # and the relay of a pin's interior from core (`Mutare.Ecto.Island`). It reads only what is
  # written: integer literals under the arithmetic operators, pinned or not. A count that a
  # variable, a column or a call takes part in is not a constant, so every mutant of it stands.
  #
  # A count is read where Ecto reads one: in the function of an `over`, outside a pin. The
  # count itself may be pinned (`over(ntile(^2))`), but an `ntile(1)` written inside a pin's
  # interior is a call to somebody's Elixir function. A query built inside a pin has its own
  # walk, and so its own guard.

  alias Mutare.Ecto.{AST, Walk}

  @type role :: :value | :ordering | :structural

  @doc """
  A check for the mutants of `original`: whether `mutated` leaves every written constant in an
  `ntile` bucket count and an `nth_value` row number at one or more, where `original` has it
  so. A mutant elsewhere passes, as does one of an `original` that counts nothing.
  """
  @spec count_guard(Macro.t()) :: (Macro.t() -> boolean())
  def count_guard(original) do
    case counts(original) do
      [] ->
        fn _mutated -> true end

      written ->
        allowed = Enum.count(written, &below_one?/1)
        fn mutated -> mutated |> counts() |> Enum.count(&below_one?/1) <= allowed end
    end
  end

  defp counts(ast) do
    {_ast, counts} =
      Macro.prewalk(ast, [], fn
        {:^, _meta, [_interior]}, counts -> {:pin, counts}
        {:over, _meta, [function | _window]} = node, counts -> {node, count(function) ++ counts}
        node, counts -> {node, counts}
      end)

    counts
  end

  defp count({:ntile, _meta, [count]}), do: [count]
  defp count({:nth_value, _meta, [_value, row]}), do: [row]
  defp count(_function), do: []

  defp below_one?(count) do
    case constant(count, :sql) do
      nil -> false
      value -> value < 1
    end
  end

  # The integer a written expression is on every row, or `nil`. A pin's interior is Elixir,
  # where `/` yields a float. In SQL `/` over integers is read as truncating division (MySQL
  # keeps the fraction, and a quotient is below one under both readings or under neither); a
  # zero divisor is the engine's to answer.
  defp constant({:^, _meta, [interior]}, :sql), do: constant(interior, :elixir)

  defp constant({:-, _meta, [operand]}, side),
    do: with(value when is_integer(value) <- constant(operand, side), do: -value)

  defp constant({op, _meta, [left, right]}, side) when op in [:+, :-, :*, :/] do
    with left when is_integer(left) <- constant(left, side),
         right when is_integer(right) <- constant(right, side),
         do: apply_operator(op, left, right, side)
  end

  defp constant(node, _side), do: AST.int_value(node)

  defp apply_operator(:+, left, right, _side), do: left + right
  defp apply_operator(:-, left, right, _side), do: left - right
  defp apply_operator(:*, left, right, _side), do: left * right
  defp apply_operator(:/, left, right, :sql) when right != 0, do: div(left, right)
  defp apply_operator(:/, _left, _right, _side), do: nil

  @spec children(Macro.t(), ctx, (role(), ctx -> ctx)) :: [Walk.child(ctx)] when ctx: var
  # `over/1` has no options: its function alone, under the window's own context.
  def children({form, meta, [_expression]} = node, ctx, _refine),
    do: function(node, ctx, &{form, meta, [&1]})

  def children({form, meta, [expression, options]} = node, ctx, refine) do
    expression_children = function(node, ctx, &{form, meta, [&1, options]})

    options_children =
      case AST.unwrap_list(options) do
        nil ->
          [{options, :structural, & &1}]

        list ->
          for {entry, index} <- Enum.with_index(list),
              {key, value} <- [AST.unwrap_pair(entry)],
              {child, role, rebuild} <- option(AST.atom_value(key), value) do
            {child, role,
             &AST.rewrap_list(
               options,
               List.replace_at(list, index, AST.rewrap_pair(entry, {key, rebuild.(&1)}))
             )}
          end
      end

    expression_children ++
      Enum.map(options_children, fn {child, role, rebuild} ->
        {child, refine.(role, ctx), &{form, meta, [expression, rebuild.(&1)]}}
      end)
  end

  defp function({_form, _meta, [expression | _options]} = node, ctx, rebuild) do
    if Walk.expanded_argument?(node, 0),
      do: [],
      else: [{expression, ctx, rebuild}]
  end

  defp option(:order_by, value), do: fields(value, :ordering)
  defp option(:partition_by, value), do: fields(value, :value)
  defp option(:frame, value), do: [{value, :value, & &1}]

  # An enclosing author macro can consume an `over` with options outside Ecto's grammar.
  defp option(_unknown, _value), do: []

  defp fields(value, position) do
    case AST.unwrap_list(value) do
      nil ->
        field(value, position)

      list ->
        for {entry, index} <- Enum.with_index(list),
            {child, role, rebuild} <- field(entry, position),
            do: {child, role, &AST.rewrap_list(value, List.replace_at(list, index, rebuild.(&1)))}
    end
  end

  # A sort entry is a bare term or a `direction => term` pair, written as a keyword element or
  # an explicit tuple.
  defp field(entry, :ordering) do
    case AST.unwrap_pair(entry) do
      {key, value} ->
        direction_children(key, value, entry) ++
          Enum.map(field_term(value, :ordering), fn {child, role, rebuild} ->
            {child, role, &AST.rewrap_pair(entry, {key, rebuild.(&1)})}
          end)

      nil ->
        field_term(entry, :ordering)
    end
  end

  defp field(value, position), do: field_term(value, position)

  # A pinned direction (`{^direction, p.id}`, which Ecto takes) computes structure.
  defp direction_children({:^, _meta, [_interior]} = key, value, entry),
    do: [{key, :structural, &AST.rewrap_pair(entry, {&1, value})}]

  defp direction_children(_key, _value, _entry), do: []

  defp field_term({:^, _, _} = value, _position), do: [{value, :structural, & &1}]

  defp field_term(value, position) do
    role =
      if AST.atom_value(value) != nil,
        do: :structural,
        else: position

    [{value, role, & &1}]
  end
end
