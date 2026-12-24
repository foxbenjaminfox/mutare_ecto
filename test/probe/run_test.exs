Code.require_file("harness.exs", __DIR__)

if System.get_env("PROBE_FIX") do
  defmodule ProbeRunTest do
    use ExUnit.Case, async: false
    @repos if System.get_env("PROBE_PG"), do: [MyApp.Repo, MyApp.PgRepo], else: [MyApp.Repo]
    setup_all do
      for r <- @repos, do: Mutare.Ecto.SemanticHarness.start_repo!(r)
      :ok
    end

    @tag timeout: :infinity
    test "probe" do
      {fixtures, _} = Code.eval_file(System.get_env("PROBE_FIX"))
      out = System.get_env("PROBE_OUT")

      for r <- @repos do
        Probe.run(r, fixtures, out <> "." <> (r |> Module.split() |> List.last()), &Probe.sets/1)
      end
    end
  end
end
