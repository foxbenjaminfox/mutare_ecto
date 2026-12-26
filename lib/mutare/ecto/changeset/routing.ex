defmodule Mutare.Ecto.Changeset.Routing do
  @moduledoc """
  The per-argument routing classifier for the `Ecto.Changeset` pipeline stages the plugin mutates
  (`Mutare.Ecto.Changeset.stages/0` — every validator, constraint, and Repo-time hook it can
  drop) — the changeset counterpart of the query classifier `Mutare.Ecto.Host.Routing`. Nothing
  here is hosted; the classifier only holds back from core's families the positions where a
  core swap would be a **crash, not a mutant**, so a run that lists the plugin next to `:builtins`
  reports no crasher in a changeset stage. The test of each pin is Ecto's own handling of the
  swapped value:

    * A **written field atom** in the field position (`validate_length(cs, :name, …)`,
      `unique_constraint(cs, :email)`) names a column — structural, like `field/2`'s name in a
      query — and routes `:raw`. Core's atom family would swap it for `:mutare`, an unknown field
      Ecto raises on. Anything else in that slot — a field *list*
      (`validate_required(cs, [:name, :email])`), a variable, a `prepare_changes` function — routes
      `:expression`, so a list stays reachable for core's list families.
    * The **option keys** of `validate_number` route per-pair `{:keyword, …}`, which leaves every
      key raw while the values stay `:expression`. Ecto rejects unsupported options
      (`ArgumentError: unknown option`), so a swapped key raises — every written key is raw, no
      key set is consulted. The bound literal keeps core's off-by-one mutants, and
      `Mutare.Ecto.ValidationBoundary` swaps strict and non-strict keys.
    * `validate_length`'s keys are **not** held back: Ecto reads `count:`/`is:`/`min:`/`max:` and
      ignores anything else, so core's `min:` → `mutare:` is a live mutant — that one bound gone,
      the call otherwise intact — a more specific mutation than the whole-call `:validation_drop`.
      Only a **written mode atom** in its `count:` value (`:graphemes`/`:codepoints`/`:bytes`) is
      held back, by a keyed refinement (`[:expression, count: :raw]`): `:mutare` is no mode, and
      Ecto's mode dispatch has no clause for it on a string field (a `CaseClauseError`). A
      computed value stays `:expression`, so core can mutate how the mode is selected.
    * A constraint's written **`match:` mode** routes like `count:`. Ecto raises on an unknown
      mode when registering the constraint, even if no write ever violates it. Most constraints
      infer a name, so their option keys stay mutable. **`check_constraint` requires `name:`**.
      Core's per-pair route holds all its option keys raw together while leaving the name and
      message values mutable.
    * Options written with an **explicit pair** (`[{:name, :x}, {:match, :suffix}]`, or one
      mixed with keyword pairs) are the same options to Ecto, but core's per-pair and keyed
      routes address only a list written entirely in keyword syntax. Where a pair written in
      such a list is one the keyword spelling would hold back (any option of `validate_number`
      or `check_constraint`, a written mode atom elsewhere), the whole list routes `:raw`, and
      its values are then not mutated either. That holds whatever else the list contains (a
      pair under a computed key, a variable). A list built at runtime (`[name: :x] ++ rest`,
      a cons) is an expression and stays core's.

  The field position is the second argument in both spellings: core hands a pipe stage over as
  the direct call it is sugar for, so `cs |> validate_length(:name, …)` is classified as
  `validate_length(cs, :name, …)`, with the changeset at position 0 (routed `:expression`, so
  the upstream pipeline stays mutable).
  """

  alias Mutare.CallRouting.{ArgumentRoutes, Call}
  alias Mutare.Ecto.AST
  alias Mutare.Ecto.AST.KeywordList

  @raw_key_stages [:validate_number, :check_constraint]

  @mode_keys %{
    validate_length: :count,
    check_constraint: :match,
    unique_constraint: :match,
    foreign_key_constraint: :match,
    assoc_constraint: :match,
    no_assoc_constraint: :match,
    exclusion_constraint: :match
  }

  # The field slot: the argument after the changeset.
  @field_index 1

  @doc """
  `c:Mutare.CallRouting.route_arguments/1` for a `:routing`-registered `Ecto.Changeset` stage:
  the per-argument `treatments/2` classification, wrapped as `ArgumentRoutes`.
  """
  @spec route_arguments(Call.t()) :: ArgumentRoutes.t()
  def route_arguments(%Call{name: name, arguments: args} = call),
    do: ArgumentRoutes.new(call, treatments(name, args))

  @doc """
  Per-argument treatment for a changeset stage `name` with arguments `args` (the piped
  changeset included, at position 0): every position `:expression`, except a written field atom
  in the field position, the option keys of `validate_number` and `check_constraint`,
  written mode atoms (`validate_length`'s `count:` and constraints' `match:`), and a whole
  option list that holds either under an explicit pair.
  """
  @spec treatments(atom(), [Macro.t()]) :: [Mutare.CallRouting.treatment()]
  def treatments(name, args) do
    args
    |> Enum.map(fn _arg -> :expression end)
    |> route_field(args)
    |> route_options(name, args)
  end

  # A written atom in the field slot is a column name, `:raw`; anything else keeps `:expression`.
  defp route_field(routes, args) do
    case Enum.at(args, @field_index) do
      nil ->
        routes

      node ->
        if AST.atom_value(node), do: List.replace_at(routes, @field_index, :raw), else: routes
    end
  end

  defp route_options(routes, name, [_, _, opts])
       when name in @raw_key_stages or is_map_key(@mode_keys, name) do
    case KeywordList.nonempty(opts) do
      %KeywordList{entries: entries} ->
        List.replace_at(routes, -1, option_route(name, entries))

      nil ->
        if holds_explicit_pair?(name, opts), do: List.replace_at(routes, -1, :raw), else: routes
    end
  end

  defp route_options(routes, _name, _args), do: routes

  # A written list with an explicit pair in it (`[{:name, :x}, match: :suffix]`) is the same
  # options to Ecto, but core's per-pair routes address only the all-keyword spelling. So
  # where a pair written in such a list is one the keyword spelling would hold back, the list
  # is held back whole, whatever its other elements are. A `|` tail builds the list at
  # runtime, as `++` does, so that list stays an expression.
  defp holds_explicit_pair?(name, opts) do
    elements = AST.unwrap_list(opts) || []
    pairs = for element <- elements, pair = AST.keyed_pair(element), do: pair

    not Enum.any?(elements, &match?({:|, _meta, [_head, _tail]}, &1)) and
      if name in @raw_key_stages,
        do: pairs != [],
        else: Enum.any?(pairs, fn {key, value} -> written_mode?(key, value, @mode_keys[name]) end)
  end

  defp option_route(name, entries) when name in @raw_key_stages do
    treatments =
      Enum.map(entries, fn entry ->
        if written_mode?(entry.key, entry.value, @mode_keys[name]),
          do: :raw,
          else: :expression
      end)

    {:keyword, treatments}
  end

  defp option_route(name, entries) do
    mode = Map.fetch!(@mode_keys, name)

    if Enum.any?(entries, &written_mode?(&1.key, &1.value, mode)),
      do: [:expression, {mode, :raw}],
      else: :expression
  end

  defp written_mode?(mode, value, mode), do: AST.atom_value(value) != nil
  defp written_mode?(_key, _value, _mode), do: false
end
