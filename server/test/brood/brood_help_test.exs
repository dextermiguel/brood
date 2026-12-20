defmodule Brood.HelpTest do
  use ExUnit.Case, async: false

  @fixture """
  defmodule Brood.HelpTest.Fixture do
    @moduledoc "Fixture."

    @doc "Greets someone. Second sentence stays out of the summary."
    def greet(name, punctuation \\\\ "!"), do: name <> punctuation

    @doc ""
    def blank, do: :ok

    def undocumented(value), do: value

    @doc false
    def internal, do: :ok
  end
  """

  # Compiles the fixture to disk so Code.fetch_docs/1 can read its beam,
  # optionally with the docs chunk disabled as a stripped release would ship.
  defp compile_fixture(context, docs?) do
    dir =
      Path.join(System.tmp_dir!(), "brood-help-#{context}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    source = Path.join(dir, "fixture.ex")
    File.write!(source, @fixture)
    previous = Code.get_compiler_option(:docs)
    Code.put_compiler_option(:docs, docs?)
    :code.purge(Brood.HelpTest.Fixture)
    :code.delete(Brood.HelpTest.Fixture)

    try do
      {:ok, _, _} =
        Kernel.ParallelCompiler.compile_to_path([source], dir, return_diagnostics: true)
    after
      Code.put_compiler_option(:docs, previous)
    end

    :code.add_patha(String.to_charlist(dir))

    on_exit(fn ->
      :code.del_path(String.to_charlist(dir))
      :code.purge(Brood.HelpTest.Fixture)
      :code.delete(Brood.HelpTest.Fixture)
      File.rm_rf(dir)
    end)

    Brood.HelpTest.Fixture
  end

  test "overview omits @doc false, folds default arities, and tolerates blank docs" do
    module = compile_fixture("docs", true)
    overview = Brood.Help.overview(module, [{"Greetings", [:greet]}])

    assert overview =~ "Greetings:\n  greet/1,2 — Greets someone.\n"
    refute overview =~ "Second sentence"
    assert overview =~ ~r/^  blank\/0$/m
    assert overview =~ ~r/^  undocumented\/1$/m
    refute overview =~ "internal"
    assert Brood.Help.lookup(module, :internal) =~ "(no documentation)"
  end

  test "lookup accepts atoms, padded strings, name/arity, and tuples" do
    module = compile_fixture("lookup", true)
    full = Brood.Help.lookup(module, :greet)

    assert full =~ ~s|Brood.HelpTest.Fixture.greet(name, punctuation \\\\ "!")|
    assert full =~ "Second sentence stays out of the summary."
    assert Brood.Help.lookup(module, " greet ") == full
    assert Brood.Help.lookup(module, "greet/1") == full
    assert Brood.Help.lookup(module, {:greet, 2}) == full
    assert {:error, message} = Brood.Help.lookup(module, "greet/3")
    assert message =~ "Brood.HelpTest.Fixture.greet/3"
  end

  test "without a docs chunk the export list still answers" do
    module = compile_fixture("nodocs", false)
    overview = Brood.Help.overview(module, [])

    assert overview =~ ~r/^  greet\/1,2$/m
    assert overview =~ ~r/^  internal\/0$/m
    assert Brood.Help.lookup(module, {:greet, 2}) =~ "(no documentation)"
  end

  test "help/0 lists each public Brood export once with its arities" do
    overview = Brood.help()
    {:docs_v1, _, _, _, _, _, entries} = Code.fetch_docs(Brood)

    for {{:function, name, _arity}, _, _, doc, _} <- entries, doc != :hidden do
      assert overview =~ ~r/^  #{name}\/[\d,]+( — |$)/m, "missing #{name} in Brood.help()"
    end

    assert length(Regex.scan(~r/^  set_limit\/1,2,3 — /m, overview)) == 1
  end

  test "help/1 resolves Brood functions by atom, string, prefix, and arity" do
    docs = Brood.help(:set_limit)

    assert docs =~ "Brood.set_limit(limit, agent_id \\\\ nil)"
    assert docs =~ "Brood.set_limit(limit, provider, model)"
    assert Brood.help("set_limit") == docs
    assert Brood.help(" Brood.set_limit ") == docs
    assert Brood.help("sh/2") == Brood.help({:sh, 2})
    refute Brood.help({:set_limit, 1}) =~ "Brood.set_limit(limit, provider, model)"
  end

  test "help/1 reports unknown names and arities without raising" do
    assert {:error, message} = Brood.help(:definitely_not_a_brood_function)
    assert message =~ "Brood.definitely_not_a_brood_function"
    assert {:error, _} = Brood.help("never_heard_of_it")
    assert {:error, message} = Brood.help({:set_limit, 9})
    assert message =~ "set_limit/9"
  end
end
