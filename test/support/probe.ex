defmodule Mutare.Ecto.Probe do
  @moduledoc false
  # The differential probe: an opt-in audit that runs a corpus of query fixtures through the
  # plugin and writes what it sees to a report. Where the semantic suite proves a *chosen*
  # mutant changes the result the way its family predicts, the probe asks three blunt questions
  # of *every* mutant of a fixture, with no expectation written per fixture:
  #
  #   1. Does the instrumented baseline still behave as the uninstrumented query does?
  #   2. Does each mutant build, plan and run, and can a test see it?
  #   3. Does the mutant a Site *reports* — its `mutated_code`, patched into the source at its
  #      range — behave as the mutant the selector *delivers*?
  #
  # It is driven by `test/probe/run_test.exs`, which is inert unless `PROBE_FIX` names a corpus
  # (the runner documents the switches). A corpus is an `.exs` file under `test/probe/corpus/`
  # that evaluates to a list of fixtures: a query body, or `{body, preamble}` where the preamble
  # is module-level code the body needs (an attribute, a helper, a query macro). `source/2`
  # wraps each in the module the probe compiles.
  #
  # ## The report
  #
  # One block per fixture, headed by its body, with a line per mutator set and per finding, and a
  # tally at the end. The findings, and which of them fail the run:
  #
  #   * `INVALID-FIXTURE` (**fails**) — the fixture does not compile uninstrumented. That is an
  #     error in the corpus, on every engine, so it is never left to rot as a skipped fixture.
  #   * `NATIVE-BREAKS` — the uninstrumented query does not build, plan or run on this engine
  #     (`ilike` or a lateral join on SQLite). The baselines are still compared, but no mutant is
  #     probed: with nothing running there is nothing for one to differ from.
  #   * `METAMUTANT-FAIL` (**fails**) — transforming the fixture, or compiling the metamutant,
  #     raised: the single build is poisoned.
  #   * `BASELINE-DIFF` (**fails**) — the instrumented baseline and the uninstrumented query
  #     disagree (see `agree?/2`).
  #   * `BREAKS` — a mutant stops being a query. Expected of a stage drop or a binding reorder
  #     that removes something the rest of the query needs (`Mutare.Ecto.ClauseDrop`), and of a
  #     mutant only one engine rejects; reported because nothing but a run tells which they are.
  #   * `UNOBSERVED` — a mutant reaches the baseline's statement, parameters and result: an
  #     equivalent mutant, or one in code the fixture never runs (an `else` branch).
  #   * `PATCH-MISMATCH` — the reported mutant and the delivered one disagree.
  #   * `PATCH-UNCOMPILABLE` — the delivered mutant runs, but the source patched as reported
  #     does not compile: the Site's `mutated_code` is not the code of a working mutant.
  #
  # A mutant that changes only the result — a preload's query, a key of the selected map — and
  # leaves the main statement alone is observed, and so is not reported: the statement is a
  # proxy for "a test can tell", and the rows are the thing itself. `verbose: true` lists every
  # observed mutant with the statement it reached.
  #
  # ## The mutator sets
  #
  # Each fixture is instrumented twice: under the plugin alone (`ecto`, every family), and under
  # the plugin beside all of core's mutators (`all`), which adds the pin interiors the plugin
  # sub-contracts to core and the Elixir around the query. Under `all` two kinds of Site are
  # left unprobed: the plugin's own, each already probed under `ecto` (the `all` baseline still
  # covers how they compose with core's), and `:return_value`'s, which replace what the
  # fixture's function returns with a constant — no longer a query, so it breaks at build every
  # time and says nothing about the plugin.

  alias Mutare.Ecto.SemanticHarness, as: H
  alias Mutare.Ecto.TestSupport

  @typedoc "A query body, or a body with the module-level code it needs."
  @type fixture :: String.t() | {body :: String.t(), preamble :: String.t()}

  @type kind ::
          :invalid_fixture
          | :native_breaks
          | :metamutant_fail
          | :baseline_diff
          | :breaks
          | :unobserved
          | :observed
          | :patch_mismatch
          | :patch_uncompilable
          | :sites

  @typep finding :: {kind(), line :: String.t()}

  @tags %{
    invalid_fixture: "INVALID-FIXTURE",
    native_breaks: "NATIVE-BREAKS",
    metamutant_fail: "METAMUTANT-FAIL",
    baseline_diff: "BASELINE-DIFF",
    breaks: "BREAKS",
    unobserved: "UNOBSERVED",
    observed: "ok",
    patch_mismatch: "PATCH-MISMATCH",
    patch_uncompilable: "PATCH-UNCOMPILABLE"
  }

  # Printed in this order in the tally. `:sites` is a per-set count line, not a finding.
  @tallied [
    :invalid_fixture,
    :native_breaks,
    :metamutant_fail,
    :baseline_diff,
    :patch_mismatch,
    :patch_uncompilable,
    :breaks,
    :unobserved,
    :observed
  ]

  @doc "The findings that fail a run: a broken corpus, a poisoned build, a changed baseline."
  @spec defects() :: [kind()]
  def defects, do: [:invalid_fixture, :metamutant_fail, :baseline_diff]

  @doc "The module a fixture is compiled as: `q/0` returns the query `body` builds."
  @spec source(String.t(), String.t()) :: String.t()
  def source(body, preamble \\ "") do
    """
    defmodule Q do
      import Ecto.Query
      alias MyApp.{Post, User, Label}
      #{preamble}
      def q do
        #{body}
      end
    end
    """
  end

  @doc """
  Probe every fixture against `repo`, writing the report to `out`, and return how many findings
  of each kind there were.

  The report is appended a fixture at a time, so a run that crashes keeps what it had found.
  `verbose: true` also lists each observed mutant.
  """
  @spec run(module(), [fixture()], Path.t(), keyword()) :: %{kind() => non_neg_integer()}
  def run(repo, fixtures, out, opts \\ []) do
    verbose? = Keyword.get(opts, :verbose, false)
    File.write!(out, "")

    tally =
      fixtures
      |> Enum.flat_map(fn fixture ->
        {body, preamble} = split(fixture)
        findings = probe(repo, source(body, preamble))
        append(out, ["\n=== #{body}" | lines(findings, verbose?)])
        findings
      end)
      |> Enum.frequencies_by(fn {kind, _line} -> kind end)

    append(out, ["\n=== tally", "  fixtures: #{length(fixtures)}" | tally_lines(tally)])
    tally
  end

  defp split({body, preamble}), do: {body, preamble}
  defp split(body) when is_binary(body), do: {body, ""}

  defp append(out, lines), do: File.write!(out, Enum.map(lines, &[&1, "\n"]), [:append])

  defp lines(findings, verbose?) do
    for {kind, line} <- findings, verbose? or kind != :observed, do: line
  end

  defp tally_lines(tally) do
    for kind <- @tallied, count = Map.get(tally, kind, 0), count > 0 do
      "  #{@tags[kind]}: #{count}"
    end
  end

  @spec probe(module(), String.t()) :: [finding()]
  defp probe(repo, source) do
    case compiling(fn -> TestSupport.compile_native(source) end) do
      {:error, message} ->
        [finding(:invalid_fixture, nil, message)]

      {:ok, native} ->
        natively = H.observation(repo, 0, &native.q/0)

        native_finding(natively) ++
          Enum.flat_map(sets(repo), &probe_set(repo, source, natively, &1))
    end
  end

  defp native_finding({:runs, _sql, _params, _result}), do: []

  defp native_finding({:breaks, stage, message}),
    do: [finding(:native_breaks, nil, "at #{stage}: #{brief(message, 160)}")]

  defp sets(repo) do
    plugin = {Mutare.Ecto, repo: repo, families: :all}
    [{"ecto", [plugin]}, {"all", [:builtins, plugin]}]
  end

  defp probe_set(repo, source, natively, {set, mutators}) do
    case compiling(fn -> instrument(source, mutators) end) do
      {:error, message} ->
        [finding(:metamutant_fail, set, message)]

      {:ok, {module, sites}} ->
        baseline = H.observation(repo, 0, &module.q/0)

        [{:sites, "  [#{set}] #{length(sites)} sites"}] ++
          baseline_finding(set, natively, baseline) ++
          Enum.flat_map(probed(set, natively, sites), fn site ->
            probe_site(repo, source, set, module, baseline, site)
          end)
    end
  end

  defp instrument(source, mutators) do
    {modules, sites} =
      Mutare.Test.compile_metamutant(source, TestSupport.mutators(mutators: mutators))

    {List.last(modules), sites}
  end

  defp baseline_finding(set, natively, baseline) do
    if agree?(natively, baseline) do
      []
    else
      [
        finding(
          :baseline_diff,
          set,
          "\n     native:       #{show(natively)}\n     instrumented: #{show(baseline)}"
        )
      ]
    end
  end

  # No mutant is probed where the query does not run natively; see the moduledoc for the two
  # kinds of Site `all` leaves out.
  defp probed(_set, {:breaks, _stage, _message}, _sites), do: []
  defp probed("ecto", _natively, sites), do: sites

  defp probed("all", _natively, sites),
    do: Enum.reject(sites, &(&1.mutator in [:ecto, :return_value]))

  defp probe_site(repo, source, set, module, baseline, site) do
    mutant = H.observation(repo, site.id, &module.q/0)

    diff =
      "#{site.mutator}/#{inspect(site.variant)} `#{site.original_code}` → `#{site.mutated_code}`"

    patch_finding(repo, source, set, site, mutant, diff) ++ [verdict(set, baseline, mutant, diff)]
  end

  defp verdict(set, _baseline, {:breaks, _stage, _message} = mutant, diff),
    do: finding(:breaks, set, "#{diff}\n       #{show(mutant)}")

  defp verdict(set, baseline, baseline, diff), do: finding(:unobserved, set, diff)

  defp verdict(set, _baseline, {:runs, sql, params, _result}, diff),
    do: finding(:observed, set, "#{diff}\n       #{sql} #{inspect(params)}")

  # A deletion has no replacement text to patch in, so only a replacement is compared with the
  # source patched as it is reported.
  defp patch_finding(repo, source, set, %{operation: :replace, range: range} = site, mutant, diff)
       when not is_nil(range) do
    patched = TestSupport.patched_source(source, site)

    case compiling(fn -> TestSupport.compile_native(patched) end) do
      {:ok, module} -> patch_mismatch(set, H.observation(repo, 0, &module.q/0), mutant, diff)
      {:error, message} -> patch_uncompilable(set, message, mutant, diff)
    end
  end

  defp patch_finding(_repo, _source, _set, _site, _mutant, _diff), do: []

  defp patch_mismatch(set, patched, mutant, diff) do
    if agree?(patched, mutant) do
      []
    else
      [
        finding(
          :patch_mismatch,
          set,
          "#{diff}\n     patched: #{show(patched)}\n     mutant:  #{show(mutant)}"
        )
      ]
    end
  end

  # A reported mutant that does not compile is only a finding where the delivered one runs: a
  # mutant that breaks either way is already reported as `BREAKS`.
  defp patch_uncompilable(set, message, {:runs, _sql, _params, _result} = mutant, diff) do
    [
      finding(
        :patch_uncompilable,
        set,
        "#{diff}\n     #{message}\n     mutant runs: #{show(mutant)}"
      )
    ]
  end

  defp patch_uncompilable(_set, _message, {:breaks, _stage, _reason}, _diff), do: []

  # Two observations agree when both run to the same result, or both break. The statement is
  # not compared: a weave moves a value from the SQL into its parameters at baseline too. Nor
  # is the stage of a break: Ecto builds a woven clause on its dynamic path, which raises when
  # the query is built for what the static path leaves to the planner
  # (`Mutare.Ecto.StaticCondition`), so one failure may surface a stage earlier.
  defp agree?({:runs, _, _, result}, {:runs, _, _, result}), do: true
  defp agree?({:breaks, _, _}, {:breaks, _, _}), do: true
  defp agree?(_one, _other), do: false

  # Run `fun`, which compiles source, as `{:ok, value} | {:error, message}`. The failure is the
  # datum here, so it is caught rather than left to crash the run. A module that fails to
  # compile raises only "errors have been logged", so the message is read from the compiler's
  # diagnostics where there are any.
  defp compiling(fun) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, fun.()}
        rescue
          error -> {:error, Exception.message(error)}
        end
      end)

    with {:error, message} <- result do
      errors = for %{severity: :error, message: message} <- diagnostics, do: message
      {:error, errors |> Enum.join("; ") |> fallback(message) |> brief(300)}
    end
  end

  defp fallback("", message), do: message
  defp fallback(errors, _message), do: errors

  defp finding(kind, set, detail),
    do: {kind, "  #{prefix(set)}#{@tags[kind]} #{detail}"}

  defp prefix(nil), do: ""
  defp prefix(set), do: "[#{set}] "

  defp show({:runs, sql, params, result}),
    do: "runs #{sql} #{inspect(params)} => #{inspect(result, limit: 30)}"

  defp show({:breaks, stage, message}), do: "breaks at #{stage}: #{brief(message, 160)}"

  defp brief(message, length), do: message |> String.slice(0, length) |> String.trim()
end
