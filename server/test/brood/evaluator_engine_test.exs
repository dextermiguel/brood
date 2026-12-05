defmodule Brood.Server.Evaluator.EngineTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Evaluator.Engine

  test "consecutive runs keep bindings from the previous evaluation" do
    env = Code.env_for_eval(file: "brood_agent_repl")

    assert {:ok, 41, binding, env, _declarations, _diagnostics} =
             Engine.run("base = 41", [], env)

    assert {:ok, 42, binding, _env, _declarations, _diagnostics} =
             Engine.run("next_value = base + 1", binding, env)

    assert Keyword.get(binding, :base) == 41
    assert Keyword.get(binding, :next_value) == 42
  end

  test "a later run sees aliases from an earlier run's env" do
    env = Code.env_for_eval(file: "brood_agent_repl")

    assert {:ok, _, binding, env, declarations, _} =
             Engine.run("alias String, as: SavedString", [], env)

    assert "alias String, as: SavedString" in declarations

    assert {:ok, "KEPT", _binding, _env, _declarations, _diagnostics} =
             Engine.run(~S|SavedString.upcase("kept")|, binding, env)
  end

  test "a raised evaluation returns the error without updating bindings" do
    env = Code.env_for_eval(file: "brood_agent_repl")

    assert {:ok, 1, binding, env, _, _} = Engine.run("kept = 1", [], env)

    assert {:error, :runtime_error, message, _diagnostics, stacktrace} =
             Engine.run("1 / 0", binding, env)

    assert is_binary(message)
    assert is_list(stacktrace)
    assert Keyword.get(binding, :kept) == 1
  end

  test "syntax failures are classified separately from runtime failures" do
    env = Code.env_for_eval(file: "brood_agent_repl")

    assert {:error, :compile_error, message, _diagnostics, stacktrace} =
             Engine.run("value = (", [], env)

    assert is_binary(message)
    assert is_list(stacktrace)
  end

  test "merge_eval_file_session lets the file session win on shared names" do
    env = Code.env_for_eval(file: "brood_agent_repl")

    Process.put(:brood_repl_eval_file_session, %{
      binding: [x: 99, y: 2],
      env: env,
      declarations: ["alias Foo"]
    })

    assert {:ok, :done, binding, ^env, declarations} =
             Engine.merge_eval_file_session({:ok, :done, [x: 1, z: 3], env, ["import Bar"]})

    assert Keyword.get(binding, :x) == 99
    assert Keyword.get(binding, :y) == 2
    assert Keyword.get(binding, :z) == 3
    assert declarations == ["import Bar", "alias Foo"]
  end

  test "merge_eval_file_session is a no-op without a stashed session" do
    env = Code.env_for_eval(file: "brood_agent_repl")
    result = {:ok, :ok, [a: 1], env, []}
    assert Engine.merge_eval_file_session(result) == result
  end
end
