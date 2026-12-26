# The differential probe's runner (`Mutare.Ecto.Probe` documents what is probed and how to read
# the report). Inert under a plain `mix test`: the test module is defined only when `PROBE_FIX`
# names a corpus, so a run costs nothing unless asked for.
#
#     PROBE_FIX=test/probe/corpus/clauses.exs PROBE_OUT=/tmp/probe mix test test/probe/run_test.exs
#
#   * `PROBE_FIX` — the corpus file to probe (one of `test/probe/corpus/*.exs`).
#   * `PROBE_OUT` — the report path; each engine writes `<PROBE_OUT>.<Repo module>`
#     (`.Repo` for SQLite, `.PgRepo` for Postgres).
#   * `PROBE_PG` — when on, also probe `MyApp.PgRepo` against a running server, configured
#     by the `PG*` variables as the semantic suite is.
#   * `PROBE_V` — when on, list every observed mutant with the statement it reached.
#
# A switch is on when set to `1`, `true`, `yes` or `on` (`SemanticHarness.flag?/1`).
#
# The run fails on the findings `Mutare.Ecto.Probe.defects/0` names; every other finding is in
# the report alone. A corpus takes minutes per engine, which is why none of this runs in CI.
if corpus = System.get_env("PROBE_FIX") do
  defmodule Mutare.Ecto.ProbeRunTest do
    use ExUnit.Case, async: false

    alias Mutare.Ecto.Probe
    alias Mutare.Ecto.SemanticHarness

    @corpus corpus
    @out System.fetch_env!("PROBE_OUT")
    @repos if SemanticHarness.flag?("PROBE_PG"),
             do: [MyApp.Repo, MyApp.PgRepo],
             else: [MyApp.Repo]
    @verbose SemanticHarness.flag?("PROBE_V")

    setup_all do
      Enum.each(@repos, &SemanticHarness.start_repo!/1)
    end

    @tag timeout: :infinity
    test "the corpus probes without a defect" do
      {fixtures, _bindings} = Code.eval_file(@corpus)

      defects =
        for repo <- @repos,
            report = "#{@out}.#{repo |> Module.split() |> List.last()}",
            {kind, count} <- Probe.run(repo, fixtures, report, verbose: @verbose),
            kind in Probe.defects(),
            do: {report, kind, count}

      assert defects == [], "the probe found defects; see the reports"
    end
  end
end
