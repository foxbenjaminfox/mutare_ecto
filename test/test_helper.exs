# The semantic-layer tests bring up their own SQLite-backed `MyApp.Repo` in `setup_all`
# (`Mutare.Ecto.SemanticHarness.start_repo!/1`), so the Repo and the exqlite NIF's runtime cost
# only touch that one file. Every other test run stays DB-free.
# Some fixtures need a newer Ecto than the declared minimum (3.12.0) the CI matrix runs:
# `identifier/1` and `constant/1` arrived in 3.13, and before 3.12.5 the planner crashes on a
# `parent_as` in a subquery's `select`. A test that needs one carries `@tag needs_ecto: <requirement>`
# and is excluded where the running Ecto misses it; the exclusion shows in the run's summary, so it
# is never silent. Each requirement a tag uses must be listed below.
{:ok, _} = Application.ensure_all_started(:ecto)
ecto_version = to_string(Application.spec(:ecto, :vsn))

unmet =
  for requirement <- ["~> 3.13", ">= 3.12.5"],
      not Version.match?(ecto_version, requirement),
      do: {:needs_ecto, requirement}

# Core tells an entry of a mutator which entries of its module come before it
# (`context.earlier_instances`) from the release after 0.6.2. Under 0.6.2 the plugin reads them
# off `context.mutators`, which a plain call's context lacks, so a test of the first-entry rule
# on a plain call (`first`/`last`, a Repo call two entries both name) carries
# `@tag needs_core: :earlier_instances`. The probe asks core itself, not its version.
defmodule Mutare.Ecto.CoreProbe do
  @behaviour Mutare.Mutator

  @impl true
  def name, do: :core_probe

  @impl true
  def mutate(_node, context) do
    send(self(), {:core_context, context})
    :skip
  end
end

[] = Mutare.Test.node_mutations("1", Mutare.Ecto.CoreProbe)

core_unmet =
  receive do
    {:core_context, %{earlier_instances: _}} -> []
    {:core_context, _} -> [needs_core: :earlier_instances]
  after
    0 -> raise "the core probe was not called"
  end

ExUnit.configure(exclude: unmet ++ core_unmet)

ExUnit.start()
