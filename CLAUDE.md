# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.
It is a **map, not a manual**: each rule below is stated once, in the module that owns it, and
only pointed at from here (see [Conventions and gotchas](#conventions-and-gotchas), last bullet).

## What this is

`mutare_ecto` is a mutation-testing plugin for [Ecto](https://hexdocs.pm/ecto), implemented as a
custom [Mutare](../mutare) mutator. It mutates the Ecto surface an app writes — `Repo` calls,
changeset pipelines, and the `from`/query DSL.

Its load-bearing design rule: **reuse none of Mutare's built-in mutation logic inside a query
fragment** (core reasons in Elixir's semantics, not SQL's) while reusing **all** of Mutare's
plumbing. The SQL half is `Mutare.Ecto.Fragment`'s; the `^`-pin half is `Mutare.Ecto.Island`'s.

## Commands

```bash
mix test                                     # full suite (compiles deps + this app first)
mix test test/mutare/ecto/query_test.exs     # one file
mix test test/mutare/ecto/query_test.exs:42  # one test by line
mix test test/mutare/ecto/semantic_test.exs  # the only DB-backed file (SQLite by default)
MUTARE_TEST_POSTGRES=1 mix test              # also run the semantic suite against Postgres
PROBE_FIX=test/probe/corpus/clauses.exs PROBE_OUT=/tmp/probe mix test test/probe/run_test.exs
                                             # the differential probe over one corpus (opt-in)
mix format                                   # format (.formatter.exs)
mix check                                    # quality gate: format-check + credo + dialyzer
mix docs                                     # ExDoc → doc/ (gitignored)
mix deps.get                                 # fetch deps
```

`mix test` compiles everything, so there is no separate build step. Only that one file touches
a DB — its two suites, semantic and spelling, each boot the Repo in `setup_all` (via
`Mutare.Ecto.SemanticHarness.start_repo!/1`), so every **other** test run stays DB-free and the
driver NIF cost is isolated to those modules. The differential probe (`test/probe/run_test.exs`)
also boots a Repo, but defines no test unless `PROBE_FIX` is set.

### The semantic suite's engines (SQLite always, Postgres opt-in)

- The DB-backed suite lives in a `use`-able template (`Mutare.Ecto.SemanticCases`) that the entry
  file (`semantic_test.exs`) instantiates **once per enabled engine** — one test module per
  engine, each with its own `@repo` — so a single `mix test` covers one engine or two.
- SQLite (`MyApp.Repo` / `ecto_sqlite3`, a self-contained temp file) is always on and is the
  default. `MUTARE_TEST_POSTGRES=1` generates a *second* module (`…SemanticTest.Postgres`) that
  runs the identical fixtures against `MyApp.PgRepo` (`postgrex`) and a running server.
- Two engines need two Repo **modules** because Ecto bakes a Repo's adapter in at compile time
  (`put_dynamic_repo` switches connections, not adapters). Both modules compile unconditionally;
  the Postgres one stays inert unless its test module is generated.
- The switch is read at the test file's compile time — and test `.exs` files recompile every run —
  so flipping the var takes effect immediately, no forced rebuild.
- Postgres connection config comes from the standard `PG*` env vars
  (`PGHOST`/`PGPORT`/`PGUSER`/`PGPASSWORD`/`PGDATABASE`, with local defaults; the harness
  `storage_up`s the database if missing). The fixture tables live in a schema of the harness's
  own (`mutare_ecto_fixtures`), so the seed's drops cannot reach a table of the database's.
- CI runs Postgres on the whole **`ecto` version matrix** (every supported Ecto line), so any
  change in Ecto's Postgres-only handling is caught; the elixir/otp `test` sweep stays
  SQLite-only (the non-semantic tests never touch a DB).

### `mix check` — the static-analysis gate

An alias (`aliases/0` in `mix.exs`) that runs three steps in order, aborting on the first failure:

1. `mix format --check-formatted` — fails if any file isn't formatted (does not rewrite).
2. `mix credo` — lint via [Credo]; config in `.credo.exs` (`mix credo.gen.config` default).
3. `mix dialyzer` — discrepancy/type analysis via [Dialyxir] (the Mix wrapper over Erlang's
   Dialyzer).

Both tools are `only: :dev, runtime: false` deps, never shipped or fetched by test jobs.
Dialyzer's PLTs live in `priv/plts/` (gitignored, set via the `dialyzer:` key in `mix.exs`) so
they can be cached rather than rebuilt every run — the **first** `mix dialyzer` builds the PLT and
takes a few minutes; subsequent runs are fast. `mix check` runs in the default (`:dev`) env, so it
analyzes `lib/`, not the test-only fixtures.

[Credo]: https://github.com/rrrene/credo
[Dialyxir]: https://github.com/jeremyjh/dialyxir

## The `mutare` dependency and the `../mutare` checkout

`mix.exs` targets `{:mutare, "~> 0.6.3"}`, with direct-call pipe delivery, public region
resolution (`Mutare.Analyze.resolve/2`), core-owned rerouting of rebuilt calls,
`__MODULE__` resolution in a routed call's arguments, and `context.earlier_instances`.
The lockfile pins the published core package.
The sibling `../mutare` checkout is where to read core callback contracts. To develop against
unreleased core, temporarily use `{:mutare, path: "../mutare"}` and restore the published
dependency before committing. When a task seems to need core machinery that doesn't exist yet,
extending `../mutare` is an **option**, not the default — **consult the user before
adding anything to core** (the alternatives: a plugin-side approach, or narrowing the task).
Core seams that have gone that route after such a decision:

- the selector host (`Mutare.Mutator.MacroHost`) and `:routing`/`:hosted` call routing;
- `{:keyword, …}` per-pair routing and `:interpolated` in-place delivery;
- the `Site` `note` channel;
- the plugin-config toolkit (`c:Mutare.Mutator.init/1` + `use Mutare.Mutator.Families`);
- `:mutators` threaded into a registered macro's whole-call `mutate/2` offer — the island
  sub-contract seam over the run's full spec set, with a nested host's targets lowered to
  whole-call rebuilds in collect (NOTES "Inner `from` inside a pin interior: whole-call rewrites only, no condition swaps");
- `c:Mutare.Mutator.finalize/2`, run by core on both delivery paths;
- `c:Mutare.Mutator.required_modules/0`, the environment guard;
- `Mutare.AST.numeric_alternatives/3`, the off-by-one/zero table the literal arms share with core;
- `Mutare.CallRouting.Call.resolved_module/2`, a classifier's read of a module name in the
  call's arguments through the call site's aliases and the module `__MODULE__` names there (the
  keyword-pair column types);
- `context.earlier_instances`, the entries of the plugin listed before the one being called,
  which the first-entry rule reads (`Mutare.Ecto.Config`).

Core's public test surface for plugins is `Mutare.Test`, wrapped here by
`Mutare.Ecto.TestSupport` (threads the plugin's default mutators, forwards every other option).
The suites also use core's `observe_mutant/3` flip-and-compare and the shipped
`Mutare.Test.RoutingExtension` for foreign-routing composition.

**Deployment requirement:** Mutare must run **as a dependency of the app under test** so Ecto and
the app's schemas are on the BEAM code path (that is what lets `use`-expansion expand
`use Ecto.Schema` and the host build valid `dynamic` calls). External-source operation is
unsupported: `required_modules/0` declares the Ecto surface and core aborts with a
`Mutare.EnvironmentError` at startup when it is missing. Beyond that guard, unresolved target-app
modules can still make routing incomplete or invalid.

**CI's `ecto` job** is a compatibility matrix that runs the complete suite against **every
supported Ecto minor line** — from the declared minimum (`3.12`, floor-pinned) through each line
up to the latest published release — by overriding `ECTO_REQUIREMENT`, `ECTO_SQL_REQUIREMENT`, and
`ECTO_SQLITE3_REQUIREMENT` per matrix entry (the SQL/SQLite drivers are pinned to the matching
line because their versions track Ecto's). A final entry builds against the **development tip** of
Ecto via `ECTO_GIT_BRANCH` (which makes `mix.exs` swap to git checkouts of `ecto`/`ecto_sql`); it
is `continue-on-error: true`, so upstream breakage warns without failing the run. `MIX_LOCKFILE`
gives each entry its own isolated generated lockfile; normal local commands continue to use
`mix.lock`. When a new Ecto minor is published, add a matrix entry in
`.github/workflows/ci.yml`.

## Architecture

`Mutare.Ecto` (`lib/mutare/ecto.ex`) is a thin `Mutare.Mutator` front that also implements core's
two adapter behaviours, `Mutare.CallRouting` and `Mutare.Mutator.MacroHost`. Every callback
delegates: `init/1` → `Mutare.Ecto.Config` (options parsed once, delivered as `context.config`);
`call_routes/0`/`hosted_macros/0` are derived from `Mutare.Ecto.Surface` (query macros) and
`Mutare.Ecto.Changeset.stages/0` (changeset stages); `route_arguments/1` →
`Mutare.Ecto.Host.Routing` for an `Ecto.Query` call and `Mutare.Ecto.Changeset.Routing` for an
`Ecto.Changeset` one; `host/2` → `Mutare.Ecto.Host`; `mutate/2` → `Mutare.Ecto.Dispatcher`
(tags → `Mutare.Ecto.Tag.to_mutations/2`); `finalize/2` → `Mutare.Ecto.Equivalence` (the one
filter + note funnel). `call_routes/0` also routes `apply_action`'s action atom `:raw`, which
holds it back from every core family
(NOTES "`apply_action`'s action atom: pinned against core's value families, never mutated").
Each core→plugin boundary — `Dispatcher`, `Host.host/2`, `finalize/2` — unpacks core's context
**once** into the plugin-owned `%Mutare.Ecto.Context{}` (`Mutare.Ecto.Context`), the one reader of
core's map; every producer inside sees only that struct.

### The three delivery buckets (the spine of the design)

The surface divides by **how a mutation is delivered**, not by what it mutates:

1. **Plain calls** — resolved through `Mutare.Calls`, delivered by Mutare's ordinary in-place
   selector: `RepoAggregate`, `RepoWrite`, `Changeset`, `QueryTerminal`; the whole-`from`
   rewrites (`Query`); the standalone/pipe rewrites (`Clause`, `ClauseDrop`, `BindingReorder`);
   the free-standing `dynamic/1,2`, mutated whole-call where it is built (`Dynamic`); a
   condition the host cannot weave, rebuilt whole-call (`StaticCondition`); and the changeset
   bound swap (`ValidationBoundary`).
2. **Skipped** — `schema`/`embedded_schema` bodies: a mutated field name/type is a broken schema,
   not a mutant.
3. **Hosted DSL** (the heart) — in-fragment `where`/`having`/`on:` mutations, woven behind Ecto's
   `^`/`dynamic` injection because a query clause can't host a runtime `case`; exactly one branch
   bakes into the compiled query per run (`:persistent_term.get(:mutare_active, 0)`). `Host`
   coordinates; `Fragment` is the SQL catalog (`Scalar`/`Aggregate` folded in per node);
   `Island` sub-contracts each `^` pin's interior to core; `Subquery` recurses into an inline
   subquery; `Bound` is the pin-only bound bump.

### Module map (`lib/mutare/ecto/`)

Each row is role + the rule(s) that module is the **home** for.

| Module | Role |
|---|---|
| `ecto.ex` | the `Mutare.Mutator`/`CallRouting`/`MacroHost` front (see Architecture above) and the public configuration doc (`families:`/`dialects:`/`repo:`/`as:`) |
| `dispatcher.ex` | unpacks core's context into `%Context{}`, classifies a node once, and invokes only the relevant sub-mutators |
| `surface.ex` | the one descriptor table for every owned query macro / `from` key (routing kind, capabilities, drop families, last-wins repetition); home of the macro-kind taxonomy and its dispatch-exhaustiveness rule (`macro_kinds/0`) |
| `sub_mutator.ex` | the `mutations(node, %Context{})` behaviour every producer implements |
| `context.ex` | `%Context{config, core, earlier, mutators}`, the plugin's view of core's callback context; home of the unpack-once boundary rule (`new/1` is the only reader of core's map, and the struct is total, so no producer guards a context shape) |
| `resolved.ex` | resolves the call's raw/hosted regions through `Mutare.Analyze.resolve/2` at the dispatcher and host boundaries so the SQL catalogs can identify nested calls and read their routes |
| `tag.ex` | `%Tag{family, node, label, attribution, repo}` — the one shape every producer emits; `to_mutations/2`, the only way a tag becomes a mutation (it drops what an earlier entry takes); home of what the `attribution` field means |
| `host.ex` | selector-host coordinator (bucket 3): a hosted call → `Target`s |
| `host/routing.ex` | `route_arguments/1`, the per-argument classifier; home of the routing rationale (`:hosted`/`:expression`/`:raw`/`:interpolated`/`{:keyword, …}`), of which keyword-pair values interpolate (a column typed so that `cast/1` keeps the literal), and of which pins outside a condition are core's (a value that *is* a pin and a parameter — a bound, a shorthand pair value — routed `:interpolated`, which core descends; an overridden one stays raw) |
| `host/condition.ex` | `shape/1`, the one predicate-versus-keyword-filter classification routing, hosting (the weave and its `StaticCondition` fallback) and the subquery recursion share, reporting a predicate's kind (`:expression` / `:root_pin`) for `Target` to deliver by; `locate/2`, `from_indices/1`, `locate_on/1` — where a host-owned predicate sits, shared by the weave and its fallback; home of the hosted-condition shapes and of the located-by-position rule — a condition's binding declaration is read from its arity-determined slot, never searched for, and is one of *written* / *omitted* / *uninterpretable* |
| `host/bindings.ex` | interprets binding declarations and renders the list a woven `dynamic/2` re-declares, as `{:ok, declarations} \| :error`; home of join placement (the join-slot rule: every join, whether a `from` join clause or the one a standalone `join/4,5` adds, holds one positional slot, an unnamed one re-declaring as `_`; and the `...` anchor rule) and of source-binding discovery |
| `host/catalog.ex` | the own-catalog + island mutants for one hosted condition |
| `host/join_on.ex` | home of join `on:` hostability (a sole explicit on-expression weaves; repeated explicit predicates rebuild, independent of association metadata) |
| `host/target.ex` | the `dynamic`-wrap / `^`-pin / splice transforms core consumes; home of the root-pin rule (a condition that *is* a `^` pin — a `:root_pin` predicate — weaves pin-only over its interior, re-declaring no bindings, so under any declaration) |
| `fragment.ex` | the SQL-semantics catalog for conditions (public family table); home of the SQL side of the ownership rule, the `is_nil` observation rule (beneath it a mutant is pruned only where the per-form NULL rules *know* it keeps the argument's NULL-ness; an unknown form — and every pin — is emitted), and the structural-position registry — which also gives a `^` pin its role (`role/0`: `:value` / `:condition` / `:structural`, reported by `islands/2`) |
| `subquery.ex` | recurses the catalogs into an inline subquery; home of the wrapper observation modes, of what is pruned as equivalent vs. merely not composed yet, and of the interior keyword-filter rule (a pair's value is a catalog root, its key never) |
| `island.ex` | the interpolation-island seam; home of subcontracting to core and relaying producer-attributed mutants (of several plugin entries in a run, the first relays) |
| `island/policy.ex` | the structural role policy: held keyword keys / result literals, whole-interior set comparison and its approximations, and the Ecto-producer exemption |
| `walk.ex` | the one structural walk under every catalog; home of the author-macro rule, node-level attribution, the call-argument slot a node fills (`child_slot/3`), and of what counts as an expansion the source does not show (`opaque_call?/2`), including a call in a slot Ecto validates before escaping (`over`'s function, `type/2`'s operand: `expanded_argument?/2`) and an argument Ecto expands at compile time (a select take's field list, a fragment's template) |
| `window.ex` | shared `over/2` grammar: structural window names, keys, directions and shorthand fields, with traversable value expressions; home of the floor of one under an `ntile` count and an `nth_value` row (`count_guard/1`, asked by `walk.ex` and `island.ex`) |
| `expression_walk.ex` | the value-expression rules over `walk.ex` (the `over/2` `order_by:` refinement) |
| `value_catalog.ex` | capability → catalog dispatch for an in-place clause value, and the ordering-position rule (`position/1`) |
| `ordering.ex` | direction / nulls-placement flips and the implicit-`asc` re-tag; home of the engine-default NULL placement table and of why `order_by` is never dropped |
| `aggregate.ex` / `scalar.ex` | shared per-node catalogs (the aggregate ladder; arithmetic swaps + the coalesce drop); `aggregate.ex` is home of the `count` exclusion and of the ladder's ownership rule (Ecto's `/1` aggregates only, never a same-named author macro); `scalar.ex` of the coalesce drop's grammar guard (withheld where the parent refuses what it wraps) |
| `combination.ex` | the set-operation swap table (`union` deliberately unswapped) |
| `join_type.ex` | the join-kind swap table, keyed by qualifier and read by both spellings (`query.ex` rewrites a `left_join:` key, `clause.ex` a `join(q, :left, …)` qualifier); the direction policy stays `query.ex`'s |
| `bound.ex` | the `:bound` ±1 bump; home of pin-only hosting and the `literal?/1` = `tags/1` agreement |
| `dynamic.ex` | free-standing `dynamic/1,2`; home of its whole-call in-place delivery |
| `static_condition.ex` | the condition the host cannot weave (a subquery in a `having`; a declaration the plugin cannot re-declare; a filter that is, or whose catalog makes it, the literal `true`; a condition before the override of a pinned bound; a condition whose pin or literal takes the clause's `:boolean` type; one that splices, or holds a call Ecto can only be expanding); home of the delivery rule (`delivery/5` — configured policy + receiving clause × expression × predicate kind × declaration, consulted by the host and the fallback alike) and of its whole-call fallback delivery |
| `query.ex` | whole-`from` rewrites; home of the JoinType narrowing rationale and of which `from` keys drop (one the rest of the keyword list cannot need — so never a join, `select:`, `update:` or `windows:`) |
| `clause.ex` | standalone/pipe cousins of `query.ex` |
| `clause_drop.ex` / `changeset.ex` | stage drops (a query clause / a changeset validator or hook) over `stage_drop.ex`; `clause_drop.ex` is home of the one drop withheld as equivalent (a `with_ties(false)` over a limit written without ties); `changeset.ex` is home of the stage table (`stages/0`) the changeset routes derive from |
| `changeset/routing.ex` | the changeset-stage classifier; home of the changeset pins (a written field atom `:raw`; `validate_number`'s option keys raw via `{:keyword, …}`, values `:expression`; a written `validate_length` `count:` mode via a keyed refinement; an option list with an explicit pair `:raw` whole) and of why a field *list* and `validate_length`'s keys are not pinned |
| `validation_boundary.ex` | the `validate_number` strict↔non-strict bound swap; home of the `equal_to`/`not_equal_to` exclusion |
| `stage_drop.ex` | home of pipe-aware stage-drop delivery |
| `binding_reorder.ex` | home of the in-place binding-reorder rule |
| `repo_aggregate.ex` / `repo_write.ex` / `query_terminal.ex` | bucket-1 families; `repo_write.ex` is home of the `on_conflict` swap rules and of the persistence rewrite's error-path parity rule (the mutant restates the write's Repo and action, so it may differ only on a *successful* write) |
| `repo_call.ex` | the resolve-on-the-configured-`repo:` preamble |
| `config.ex` | option parsing into `%Config{}`; home of parse-once / `context.config`, and of the first-entry rule (`taken?/3`: listed more than once, the entries divide the catalog — a family, and for a Repo call a family on that Repo, goes to the first entry that selects it) |
| `equivalence.ex` | home of the equivalence-sensitive set, each family's note, and the `finalize/2` funnel (context-free, over a `%Config{}`) |
| `vocabulary.ex` | the `variant_labels/0` callback; home of vocabulary canonicalisation |
| `ast.ex` | typed literal readers + list unwrap/rewrap; home of "emit through core's `Mutare.AST`, `Elixir.`-prefixed" |
| `ast/query_call.ex` / `ast/from_call.ex` / `ast/binding_list.ex` / `ast/keyword_list.ex` | normalized values that preserve the written form; `FromCall` is home of the empty-clause-list collapse and of the effective-clause rule (a last-wins key's overridden occurrence is never mutated); `BindingList` is home of the declaration-vs-reorderable split (`parse/1` admits any declaration, `[]` included; only `transpositions/1` asks what reorders) |
| `binding.ex` | the binding-entry vocabulary; home of the entry **grammar** (`parse/1`, Ecto's `escape_bind/1` in its order) and of why a computed index / name is read narrower than Ecto reads it |

### Families and configuration

- Every mutation is tagged with an SQL **family**; `Mutare.Ecto.Config` (via
  `use Mutare.Mutator.Families`) holds the canonical `:all` list and the opt-in set.
- The user-facing grammar — `families:` (`:default`/`:all`/list/`{base, except: […]}`),
  `dialects:`, `repo:` (a module or a list), `as:` (per-family and per-repo report naming) — is
  documented once, in
  `Mutare.Ecto`'s moduledoc (and the README).
- The equivalence-sensitive families, each family's `… kill may require …` note, and the
  `finalize/2` funnel that applies the `families:` filter and the note on both delivery paths:
  `Mutare.Ecto.Equivalence`.
- Per-site suppression is `# mutare:ignore[ecto:<family or finer label>]`; the vocabulary is
  assembled by `Mutare.Ecto.variants/0` from every `Mutare.Ecto.Vocabulary` implementer.

## Conventions and gotchas

Each is the conclusion; the canonical statement is in the named module.

- **Never reuse a core mutator inside a query fragment — and never point the SQL catalog at
  Elixir.** The SQL structure/operators/literals are the plugin's (`Mutare.Ecto.Fragment`); a
  `^` pin's interior is ordinary Elixir, sub-contracted to core over the run's full spec set and
  relayed with `producer:` (`Mutare.Ecto.Island`).
- **A pin moves a value out of the SQL, not out of the position it fills.** `field(p, ^:score)`
  still names a column, so an interior is never handed to core as unconstrained data: the walk
  reports each pin's role (`Mutare.Ecto.Fragment`), and `Mutare.Ecto.Island.Policy` holds the
  literals that role makes structure while the logic computing them stays core's. Outside a
  condition only a pin whose role holds nothing may go to core by route, around that policy
  (`Mutare.Ecto.Host.Routing`).
- **A nested author macro may invent its own argument syntax — descend only into `:expression`**
  (or a non-macro node); every other routing is left raw. A reader that concludes something from
  what it did *not* see (no alias read, no aggregate, not `true`) counts any call Ecto may be
  expanding, registered or not, as unknown (`opaque_call?/2`). `Mutare.Ecto.Walk`.
- **A key that admits a condition does not make its value a predicate.** A list literal at a
  condition position is a keyword filter — core's, per pair — and core offers the *whole call* to
  the host once any sibling position is hosted, so every path from a condition value to the
  predicate catalog reads `Mutare.Ecto.Host.Condition.shape/1` first.
- **Binding-reorder is always in-place, never a body rewrite.** `Mutare.Ecto.BindingReorder`
  (a `from` source list reorders at the whole-`from` level, `Mutare.Ecto.Query`).
- **A declaration the plugin cannot read is never an empty one.** A re-declaring consumer
  locates the declaration by position and never weaves on `:error` (the condition is rebuilt
  whole-call instead). The reorder also reads by position so it never swaps a projection.
  `Mutare.Ecto.Host.Condition`, `Mutare.Ecto.Host.Bindings`, `Mutare.Ecto.StaticCondition`,
  `Mutare.Ecto.BindingReorder`.
- **Stay inside the single build.** Any in-query mutation must be `^`-pinned behind the selector —
  a bare `case` in a query position poisons compilation. New query-position families go through
  the host (`Mutare.Ecto.Host`); the pin-only bound bump (`Mutare.Ecto.Bound`) is the precedent.
- **Weaving changes how Ecto builds a clause, and Ecto's dynamic path accepts less than its
  static one.** A weave Ecto rejects still compiles; it raises when the query is *built*, at
  baseline too. The dynamic path also discards a filter that is the literal `true`, even an
  `or_where` (before Ecto 3.14.3), and types a condition `:any` where the static one types it `:boolean`, which
  changes how a pin under `coalesce` is cast. So hostability depends on the receiving clause as well as the expression
  (`Mutare.Ecto.StaticCondition`), and a hosted delivery is proven by building the query under
  every mutant (`TestSupport.assert_builds/3`), not by `assert_compiles/2`.
- **Never `dynamic`-wrap a condition that is itself a `^` pin.** Ecto dispatches a root
  interpolation on its runtime value (keyword filter / boolean / `DynamicExpr`); the wrap demotes
  it to a parameter — in the original branch too, breaking the baseline. `Mutare.Ecto.Host.Target`.
- **Sourceror wraps literals** as `{:__block__, meta, [value]}`: read through `Mutare.Ecto.AST`'s
  readers, emit through core's `Mutare.AST` constructors, never hand-build a block. Emitted module
  references are `Elixir.`-prefixed (alias-proof). `Mutare.Ecto.AST`.
- **Match calls through `Mutare.Calls`**, never `Mutare.Transform.Calls` (core-internal):
  `resolved_call_to/3` for single-module matching, `resolved_call/1` + `module_key/1` for
  table-driven dispatch — never a hand-built `[:Ecto, :Query]` key.
- **Producers stay pure.** They return `%Mutare.Ecto.Tag{}`s; the `families:` filter and the
  equivalence note are applied once, by core, in `finalize/2` on both delivery paths
  (`Mutare.Ecto.Equivalence`). A `producer:`-relayed island mutant bypasses it.
- **An entry yields what an earlier entry takes.** Core runs each `{Mutare.Ecto, …}` entry on
  its own; a tag becomes a mutation only through `Tag.to_mutations/2`, which applies the
  first-entry rule (`Mutare.Ecto.Config`). A Repo-call producer stamps its tags with the Repo
  (`Tag.on_repo/2`), or the rule reads them as belonging to none.
- **A new macro kind must take a real branch in every dispatch** — `macro_kind_parity_test.exs`
  fails until it does. `Mutare.Ecto.Surface.macro_kinds/0`.
- **A spelling gap is declared, never discovered.** A `from` key and a composable stage get
  their capabilities from separate `Surface` keys, so the two can differ. Each difference is a
  row of the README's "Coverage by spelling" table and a test in `Mutare.Ecto.SpellingCases`
  that asserts the gap itself — closing one means editing the descriptor, the table, and the
  test together. `Mutare.Ecto.Surface`.
- **A stage drop may break the query instead of weakening it**, and nothing in view of one
  stage tells which. It raises under its own mutant only — never the single build, which is
  the `from` form's problem. `Mutare.Ecto.ClauseDrop`.
- **One home per rule in the docs.** Mechanics and family rationale → the owning module's doc;
  history ("used to be …") → `NOTES.md` "Design history"; cross-module gotchas → here, as a
  pointer. `NOTES.md` is internal and `CHANGELOG.md` external: a changelog entry stands on its
  own and never points at NOTES. Layering per `../mutare/.claude/skills/editing-docs/SKILL.md`. Public moduledocs are
  hexdocs; only `mix docs` validates their autolinks (a public doc referencing a hidden module
  needs the referencing module in `mix.exs`'s skip-list).

## Tests

- Unit tests (most files) drive `Mutare.transform_string/2` over fixture source strings and assert
  the recorded `Site`s (logical diffs + family names) and that the rendered metamutant compiles.
  Helpers: `Mutare.Ecto.TestSupport` (`diffs`, `ecto_diffs`, `assert_compiles`, `metamutant`).
  Test mutators **default to the Ecto plugin alone** (`{Mutare.Ecto, repo: MyApp.Repo}`), so
  recorded mutations are exactly the plugin's — pass `mutators: [:builtins, …]` to include core's.
- The semantic suite (`Mutare.Ecto.SemanticCases`, instantiated per engine — see
  [the engines section](#the-semantic-suites-engines-sqlite-always-postgres-opt-in)) proves a
  recorded mutant is **live**: it compiles the metamutant, flips `:persistent_term`'s
  `:mutare_active` to a chosen mutant id, runs the query against the seeded `@repo`, and asserts
  the result set changed the way the mutation predicts. The standard shape is core's
  `observe_mutant/3` flip-and-compare (via the harness's `observe/4` — the mutant resolved from a
  Site's logical diff, the baseline run first and pinned); `site_id/2`/`site_by/3` +
  `under/3`/`activate/2` remain for multi-mutant builds, the token-absence drops, and the write
  path.
- The spelling suite (`Mutare.Ecto.SpellingCases`, instantiated per engine from the same entry
  file) asks a different question — *does one query get the same mutants however it is
  written?* — and answers it by normal form, not by rendered diff: a family's capability on a
  fixture is the set of **statements** its mutants reach (`H.outcome/3`: the SQL and params the
  engine is asked to run, or the stage — build, plan, run — at which the query breaks).
  `spellings/2` first checks that the bodies are one query (equal baselines); each test then
  states the reached set as hand-written queries, restating a pin where the delivery pins
  (`limit: ^3`). A gap asserts `MapSet.new()` beside a non-empty sibling under the same family
  name, so a misspelt family cannot pass vacuously.
- The differential probe (`Mutare.Ecto.Probe`, run by `test/probe/run_test.exs`) is an opt-in
  audit, not part of the suite or of CI — a corpus takes minutes per engine. It writes no
  expectation per fixture: for every fixture of a corpus (`test/probe/corpus/*.exs`) it compares
  the instrumented baseline with the uninstrumented query, runs every mutant, and compares each
  reported replacement, patched into the source, with the delivered one. Findings go to a report
  file; only a changed baseline, a metamutant that fails to compile, or a fixture that does not
  compile uninstrumented fails the run. The switches (`PROBE_FIX`, `PROBE_OUT`, `PROBE_PG`,
  `PROBE_V`) are documented in the runner, the report in the module.
- The fixtures and assertions are engine-agnostic: every DB helper takes the Repo module first,
  `H.full_join_supported?/1` runtime-gates the one FULL-JOIN fixture, and aggregate values route
  through `to_number/1` (Postgres hands back `Decimal` where SQLite gives a float). Fixtures:
  `test/support/myapp.ex` (both Repos) and `test/support/myapp/*.ex` (one schema per file — Ecto 3.12 checks association targets at `@after_compile`, so they cannot share a file) and `test/support/seed.ex` (adapter-typed DDL;
  boundary/NULL rows chosen so each family is distinguishable).
- Because `Code.compile_string` is global, Mutare's public test helpers compile fixtures inside
  uniquely named wrapper modules so async tests defining the same module name do not race.
- Mutare's test helpers isolate the active-mutant selector per test-module execution, so
  DB-free runtime tests may be async. A direct transform must first call
  `Mutare.Test.isolate_selector/0` (`TestSupport.sites/2` does); see
  `selector_isolation_test.exs`. The semantic and spelling suites remain serial because they
  share registered Repos and seeded databases.
