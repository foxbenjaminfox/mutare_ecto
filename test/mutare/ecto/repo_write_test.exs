defmodule Mutare.Ecto.RepoWriteTest do
  use ExUnit.Case, async: true

  import Mutare.Ecto.TestSupport

  # `:persistence` (insert/update/delete → non-persisting `apply_action`) and `:on_conflict`
  # (`:nothing`→`:raise`). Both resolve the call against the configured repo and ride Mutare's
  # ordinary in-place selector; we assert the recorded logical diff and that the metamutant compiles.

  defp persistence(opts \\ []),
    do: [mutators: [{Mutare.Ecto, [repo: MyApp.Repo, families: [:persistence]] ++ opts}]]

  defp on_conflict(opts \\ []),
    do: [mutators: [{Mutare.Ecto, [repo: MyApp.Repo, families: [:on_conflict]] ++ opts}]]

  defmodule ExtendedRepo do
    use Ecto.Repo, otp_app: :mutare_ecto, adapter: Ecto.Adapters.SQLite3

    def insert(cs, _actor, opts), do: insert(cs, opts)
  end

  test "only the Ecto arity of a configured Repo's insert gets write mutations" do
    src = """
    defmodule Accounts do
      alias #{inspect(ExtendedRepo)}, as: Repo
      def create(cs), do: Repo.insert(cs, on_conflict: :nothing)
      def create_as(cs, actor), do: Repo.insert(cs, actor, on_conflict: :nothing)
    end
    """

    opts = [repo: ExtendedRepo]
    assert [first, second] = sites(src, opts)

    assert Enum.all?(
             [first, second],
             &(&1.original_code == "Repo.insert(cs, on_conflict: :nothing)")
           )

    assert Enum.sort([hd(first.variant), hd(second.variant)]) == ["on_conflict", "persistence"]
    assert_compiles(src, opts)
  end

  describe ":persistence — write → apply_action" do
    test "rewrites Repo.insert to apply_action(change(arg), :insert) — the struct-safe form" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def create(cs), do: Repo.insert(cs)
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, persistence())
      assert original =~ "Repo.insert(cs)"
      # Long call → Sourceror may wrap it across lines; assert on the parts.
      assert mutated =~ "Elixir.Ecto.Changeset.apply_action("
      assert mutated =~ "Elixir.Ecto.Changeset.change(cs)"
      assert mutated =~ ":insert"
      assert_compiles(src, persistence())
    end

    test "stamps the configured repo, which apply_action alone would leave nil" do
      # A real write records the Repo on the error changeset (`put_repo_and_action/4`), so the
      # non-persisting stand-in has to as well or it diverges on the *invalid* path — the path the
      # mutation is not about. Alias-proof, like every module reference the plugin emits.
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def create(cs), do: Repo.insert(cs)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, persistence())

      assert mutated =~
               "Elixir.Map.replace!(Elixir.Ecto.Changeset.change(cs), :repo, Elixir.MyApp.Repo)"
    end

    test "the stamped repo follows the configured repo:, not the written alias" do
      src = """
      defmodule Accounts do
        alias MyApp.PgRepo, as: Repo
        def create(cs), do: Repo.insert(cs)
      end
      """

      opts = [mutators: [{Mutare.Ecto, repo: MyApp.PgRepo, families: [:persistence]}]]
      assert [{_o, mutated}] = ecto_diffs(src, opts)
      assert mutated =~ ":repo, Elixir.MyApp.PgRepo"
    end

    test "with several repos configured, the stamp is the repo the write resolved to" do
      # A `repo:` list is one instance, so the stamp cannot come from "the configured repo" — it
      # has to be whichever listed repo *this* call is on (`Mutare.Ecto.RepoCall.resolve/2`).
      src = """
      defmodule Accounts do
        def create(cs), do: MyApp.Repo.insert(cs)
        def mirror(cs), do: MyApp.PgRepo.insert(cs)
      end
      """

      opts = [
        mutators: [{Mutare.Ecto, repo: [MyApp.Repo, MyApp.PgRepo], families: [:persistence]}]
      ]

      mutated = src |> ecto_diffs(opts) |> Enum.map(&elem(&1, 1))
      assert length(mutated) == 2
      assert Enum.any?(mutated, &(&1 =~ ":repo, Elixir.MyApp.Repo)"))
      assert Enum.any?(mutated, &(&1 =~ ":repo, Elixir.MyApp.PgRepo)"))
      assert_compiles(src, opts)
    end

    test "maps the bang twin to apply_action! and the action to the write" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def save!(cs), do: Repo.update!(cs)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, persistence())
      assert mutated =~ "apply_action!("
      assert mutated =~ ":update"
    end

    test "delete maps to apply_action(:delete)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def remove(record), do: Repo.delete(record)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, persistence())
      assert mutated =~ "apply_action("
      assert mutated =~ "Elixir.Ecto.Changeset.change(record)"
      assert mutated =~ ":delete"
    end

    test "insert_or_update reads its action at runtime, as Ecto does" do
      # The one write whose action is not fixed: Ecto routes it on the changeset data's state, so
      # a hard-coded atom would mis-stamp `changeset.action` on the error path (`:insert` where the
      # baseline said `:update`) and kill the mutant with tests that never persist anything.
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert_or_update(cs)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, persistence())
      assert mutated =~ "Elixir.Kernel.then("
      assert mutated =~ "fn changeset ->"
      assert mutated =~ "Elixir.Kernel.==(Elixir.Ecto.get_meta(changeset.data, :state), :loaded)"
      assert mutated =~ "do: :update"
      assert mutated =~ "else: :insert"
      assert_compiles(src, persistence())
    end

    test "the bang twin of insert_or_update keeps the same runtime action, through apply_action!" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert!(cs), do: cs |> Repo.insert_or_update!()
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, persistence())
      assert mutated =~ "Elixir.Ecto.Changeset.apply_action!("
      assert mutated =~ "Elixir.Kernel.==(Elixir.Ecto.get_meta(changeset.data, :state), :loaded)"
      assert_compiles(src, persistence())
    end

    test "insert_or_update compiles when the caller excludes Kernel.==/2" do
      src = """
      defmodule Accounts do
        import Kernel, except: [==: 2]
        def upsert(cs), do: MyApp.Repo.insert_or_update(cs)
      end
      """

      assert [_] = ecto_diffs(src, persistence())
      assert_compiles(src, persistence())
    end

    test "the piped form gets the same nested chain, diffed over the pipe" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def create!(cs), do: cs |> Repo.insert!()
      end
      """

      assert [{"cs |> Repo.insert!()", mutated}] = ecto_diffs(src, persistence())

      assert mutated ==
               "Elixir.Ecto.Changeset.apply_action!(Elixir.Map.replace!(Elixir.Ecto.Changeset.change(cs), :repo, Elixir.MyApp.Repo),\n:insert)"

      assert_compiles(src, persistence())
    end

    test "leaves insert_all alone (bulk write, no changeset)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def bulk(rows), do: Repo.insert_all("users", rows)
      end
      """

      assert ecto_diffs(src, persistence()) == []
    end

    test "does not fire on a non-repo call of the same name" do
      src = """
      defmodule Accounts do
        def create(cs), do: Other.insert(cs)
      end
      """

      assert ecto_diffs(src, persistence()) == []
    end
  end

  describe ":on_conflict — :nothing → :raise" do
    test "flips an explicit on_conflict: :nothing, naming no target in place of the written one" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo

        def upsert(cs),
          do: Repo.insert(cs, returning: true, on_conflict: :nothing, conflict_target: :email)
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, on_conflict())
      assert original =~ "on_conflict: :nothing"
      assert mutated =~ "on_conflict: :raise"
      # `:raise` forbids a conflict target (Ecto raises `ArgumentError` on the combination
      # before any SQL), so the written one is replaced by `[]` — keeping it would make the
      # mutant crash on *every* insert instead of on the conflict path.
      assert mutated =~ "on_conflict: :raise, conflict_target: []"
      refute mutated =~ ":email"
      # …while an unrelated opt survives the rebuild untouched.
      assert mutated =~ "returning: true"
      # The changeset stays the *first* argument — the rebuild reassembles `init ++ [swapped]`,
      # not the reverse (which would emit `insert([on_conflict: …], cs)`, a malformed call).
      assert mutated =~ "insert(cs,"
    end

    test "fires on the bang twin and in the piped form" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert!(cs), do: cs |> Repo.insert!(on_conflict: :nothing)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, on_conflict())
      assert mutated =~ "on_conflict: :raise"
    end

    test "flips an explicit on_conflict: :raise to :nothing (the reverse swap)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert(cs, on_conflict: :raise)
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, on_conflict())
      assert original =~ "on_conflict: :raise"
      assert mutated =~ "on_conflict: :nothing"
    end

    test "flips on_conflict: :replace_all to :nothing, keeping the conflict_target" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert(cs, on_conflict: :replace_all, conflict_target: :email)
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, on_conflict())
      assert original =~ "on_conflict: :replace_all"
      assert mutated =~ "on_conflict: :nothing"
      # `:nothing` accepts a target, and the target still *arbitrates* (a conflict on another
      # unique constraint raises either way), so the author's arbiter is preserved.
      assert mutated =~ "conflict_target: :email"
    end

    test "fires on bulk insert_all (the other write that takes on_conflict)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def bulk(rows), do: Repo.insert_all("users", rows, on_conflict: :nothing)
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, on_conflict())
      assert original =~ "on_conflict: :nothing"
      assert mutated =~ "on_conflict: :raise"
      # The schema/entries args stay first — only the trailing opts pair flips.
      assert mutated =~ ~s(insert_all("users", rows,)
    end

    test "the target is cleared whatever its value's shape (a list target on insert_all)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo

        def bulk(rows) do
          Repo.insert_all("users", rows, on_conflict: :nothing, conflict_target: [:email, :org_id])
        end
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, on_conflict())
      assert mutated =~ ~s|rows, on_conflict: :raise, conflict_target: [])|
    end

    test "names no target where none is written, and once where two are" do
      # A target may also come from the changeset's `repo_opts` or the Repo's defaults, which
      # only a pair written at the call overrides.
      for {options, mutated_options} <- [
            {"on_conflict: :nothing", "on_conflict: :raise, conflict_target: []"},
            {"conflict_target: :email, on_conflict: :nothing, conflict_target: :name",
             "on_conflict: :raise, conflict_target: []"}
          ] do
        src = """
        defmodule Accounts do
          alias MyApp.Repo
          def upsert(cs), do: Repo.insert(cs, #{options})
        end
        """

        assert [{_o, mutated}] = ecto_diffs(src, on_conflict())
        assert mutated == "Repo.insert(cs, #{mutated_options})"
        assert_compiles(src, on_conflict())
      end
    end

    test "swaps each source to exactly one distinct target (no reverse/extra mutants)" do
      # `:nothing` yields only `:raise` — not also a `:replace_all` mutant — and `:replace_all` is a
      # swap source only, so it never appears as a *target* anywhere (the target-less-crash guard).
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert(cs, on_conflict: :nothing)
      end
      """

      assert [{_o, mutated}] = ecto_diffs(src, on_conflict())
      assert mutated =~ "on_conflict: :raise"
      refute mutated =~ "on_conflict: :replace_all"
    end

    test "fires on an explicitly bracketed opts list, exactly as on the bare keyword form" do
      # Sourceror wraps a written `[...]` in a `__block__`, so the swap must read the list through
      # the normalized parser rather than a bare-list gate — both spellings are the same call.
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert(cs, [on_conflict: :nothing, conflict_target: :email])
      end
      """

      assert [{original, mutated}] = ecto_diffs(src, on_conflict())
      assert original =~ "on_conflict: :nothing"
      assert mutated =~ "on_conflict: :raise, conflict_target: []"
      assert_compiles(src, on_conflict())
    end

    test "leaves a non-atom on_conflict alone (e.g. a {:replace, fields} tuple)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def upsert(cs), do: Repo.insert(cs, on_conflict: {:replace, [:name]})
      end
      """

      assert ecto_diffs(src, on_conflict()) == []
    end

    test "a later on_conflict cannot override the effective option or drop its target" do
      src = """
      defmodule Accounts do
        def upsert(cs) do
          MyApp.Repo.insert(cs,
            on_conflict: {:replace, [:name]},
            on_conflict: :nothing,
            conflict_target: :email
          )
        end
      end
      """

      assert ecto_diffs(src, on_conflict()) == []
    end

    test "does not fire on update (no on_conflict option there)" do
      src = """
      defmodule Accounts do
        alias MyApp.Repo
        def save(cs), do: Repo.update(cs, on_conflict: :nothing)
      end
      """

      assert ecto_diffs(src, on_conflict()) == []
    end
  end

  describe "totality + gate precision (direct mutations/2)" do
    defp write_mutations(code) do
      Mutare.Ecto.RepoWrite.mutations(Sourceror.parse_string!(code), context())
    end

    test "a degenerate zero-arg write yields no mutant, never a crash" do
      assert write_mutations("MyApp.Repo.insert()") == []
    end

    test "a custom insert_all/4 gets no on_conflict mutation" do
      assert write_mutations("MyApp.Repo.insert_all(actor, schema, rows, on_conflict: :nothing)") ==
               []
    end

    test "the on_conflict swap keys off the on_conflict option, not any :nothing-valued pair" do
      # A non-on_conflict option that happens to be valued `:nothing` must not be flipped to
      # `:raise` — the gate is the *key*, not merely the value.
      muts = write_mutations("MyApp.Repo.insert(cs, log: :nothing)")
      refute Enum.any?(muts, &(&1.family == :on_conflict))
    end
  end
end
