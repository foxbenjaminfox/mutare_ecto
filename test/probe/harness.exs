defmodule Probe do
  require Ecto.Query
  alias Mutare.Ecto.SemanticHarness, as: H
  alias Mutare.Ecto.TestSupport

  def source(body, pre \\ "") do
    """
    defmodule Q do
      import Ecto.Query
      alias MyApp.{Post, User, Label, Account}
      #{pre}
      def q do
        #{body}
      end
    end
    """
  end

  def outcome(repo, id, fun) do
    H.activate(id, fn ->
      with {:ok, query} <- attempt(:build, fun),
           {:ok, {sql, params}} <-
             attempt(:plan, fn -> Ecto.Adapters.SQL.to_sql(op(query), repo, query) end),
           {:ok, rows} <- attempt(:run, fn -> run(repo, query) end) do
        {:runs, sql, params, rows}
      end
    end)
  end

  defp op(%Ecto.Query{updates: [_ | _]}), do: :update_all
  defp op(_), do: :all

  defp run(repo, %Ecto.Query{updates: [_ | _]} = q) do
    {:error, r} =
      repo.transaction(fn ->
        {n, ret} = repo.update_all(q, [])

        users =
          repo.all(
            Ecto.Query.from(u in "users",
              select: {u.id, u.age, u.score, u.name, u.active},
              order_by: u.id
            )
          )

        repo.rollback({n, ret, users})
      end)

    r
  end

  defp run(repo, q), do: repo.all(q)

  defp attempt(stage, fun) do
    {:ok, fun.()}
  rescue
    e -> {:breaks, stage, Exception.message(e) |> String.slice(0, 160)}
  catch
    k, v -> {:breaks, stage, inspect({k, v}) |> String.slice(0, 160)}
  end

  def run(repo, fixtures, out, mutator_sets) do
    File.write!(out, "")
    log = fn s -> File.write!(out, s <> "\n", [:append]) end

    for {body, pre} <-
          Enum.map(fixtures, fn
            {b, p} -> {b, p}
            b -> {b, ""}
          end) do
      src = source(body, pre)
      log.("\n=== #{body}")

      native =
        try do
          {:ok, TestSupport.compile_native(src)}
        rescue
          e -> {:error, Exception.message(e) |> String.slice(0, 200)}
        end

      case native do
        {:error, m} ->
          log.("  NATIVE-COMPILE-FAIL #{m}")

        {:ok, nat} ->
          nout = outcome(repo, 0, &nat.q/0)
          if elem(nout, 0) != :runs, do: log.("  NATIVE #{inspect(nout)}")

          for {tag, muts} <- mutator_sets.(repo) do
            try do
              {mods, sites} =
                Mutare.Test.compile_metamutant(src, TestSupport.mutators(mutators: muts))

              mod = List.last(mods)
              base = outcome(repo, 0, &mod.q/0)
              log.("  [#{tag}] #{length(sites)} sites")

              if norm(base) != norm(nout),
                do:
                  log.(
                    "  [#{tag}] BASELINE-DIFF\n     native: #{inspect(nout, limit: 30)}\n     instr:  #{inspect(base, limit: 30)}"
                  )

              sites =
                if tag == "all",
                  do: Enum.reject(sites, &(&1.mutator in [:ecto, :return_value])),
                  else: sites

              sites = if elem(nout, 0) == :breaks, do: [], else: sites

              for s <- sites do
                o = outcome(repo, s.id, &mod.q/0)

                d =
                  "#{s.mutator}/#{inspect(s.variant)} `#{s.original_code}` → `#{s.mutated_code}`"

                if s.operation == :replace and s.range != nil do
                  patched =
                    Sourceror.patch_string(src, [%{range: s.range, change: s.mutated_code}])

                  try do
                    pm = TestSupport.compile_native(patched)
                    po = outcome(repo, 0, &pm.q/0)

                    if norm(po) != norm(o),
                      do:
                        log.(
                          "  [#{tag}] PATCH-MISMATCH #{d}\n     patched: #{inspect(po, limit: 30)}\n     mutant:  #{inspect(o, limit: 30)}"
                        )
                  rescue
                    e ->
                      if elem(o, 0) == :runs,
                        do:
                          log.(
                            "  [#{tag}] PATCH-NOCOMPILE #{d}\n     #{Exception.message(e) |> String.slice(0, 200)}\n     mutant runs: #{inspect(o, limit: 20)}"
                          )
                  end
                end

                cond do
                  elem(o, 0) == :breaks ->
                    log.("  [#{tag}] BREAKS #{d}\n       #{inspect(o)}")

                  o == base ->
                    log.("  [#{tag}] SAME-STMT #{d}")

                  elem(base, 0) == :runs and Tuple.delete_at(o, 3) == Tuple.delete_at(base, 3) ->
                    log.("  [#{tag}] SAME-SQL-DIFF-ROWS?? #{d}")

                  true ->
                    if System.get_env("PROBE_V"),
                      do: log.("  [#{tag}] ok #{d}\n       #{elem(o, 1)} #{inspect(elem(o, 2))}")
                end
              end
            rescue
              e ->
                log.("  [#{tag}] METAMUTANT-FAIL #{Exception.message(e) |> String.slice(0, 600)}")
            end
          end
      end
    end
  end

  def norm({:runs, _sql, _params, rows}), do: {:runs, rows}
  def norm({:breaks, stage, _}), do: {:breaks, stage}

  def sets(repo) do
    [
      {"ecto", [{Mutare.Ecto, repo: repo, families: :all}]},
      {"all", [:all, {Mutare.Ecto, repo: repo, families: :all}]}
    ]
  end
end
