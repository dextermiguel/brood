defmodule Brood.Server.Conversation.MessagesTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Conversation.Messages

  test "Muse replays canonical history even when its continuation cache only has the latest turn" do
    history = [
      %{role: "user", text: "Disable the verification observer"},
      %{role: "assistant", text: "I will configure it for provider calls"},
      %{role: "user", text: "What is that feature called?"}
    ]

    expected = Enum.flat_map(history, &Messages.input_items/1)

    for cached <- [[], Messages.input_items(List.last(history))],
        previous_provider <- ["muse_code", "codex"] do
      state = %{
        settings: %{provider: "muse_code", model: "muse-spark-1.3"},
        context_provider: previous_provider,
        context_model: "muse-spark-1.3",
        metadata: %{},
        input: cached,
        messages: history
      }

      assert Messages.provider_input(state) == expected
    end
  end

  test "replayable keeps only provider roles" do
    msgs = [
      %{role: "user", text: "hi"},
      %{role: "system", text: "note"},
      %{role: "assistant", text: "yo"},
      %{role: "tool", tool: "elixir_repl", status: "ok", call_id: "c1", code: "1", output: "1"}
    ]

    roles = Enum.map(Messages.replayable(msgs), & &1.role)
    assert roles == ["user", "assistant", "tool"]
  end

  test "input_items renders tool records as native tool call and output pair" do
    tool = %{
      role: "tool",
      tool: "elixir_repl",
      status: "ok",
      call_id: "c1",
      code: "1+1",
      output: "2"
    }

    [call, output] = Messages.input_items(tool)
    assert call.type == "function_call"
    assert call.call_id == "c1"
    assert call.name == "elixir_repl"
    assert call.arguments =~ "1+1"

    assert output.type == "function_call_output"
    assert output.call_id == "c1"
    assert output.output == "2"
  end

  test "input_item maps assistant/user content types" do
    a = Messages.input_item(%{role: "assistant", text: "hi"})
    assert hd(a.content).type == "output_text"

    u = Messages.input_item(%{role: "user", text: "hey"})
    assert hd(u.content).type == "input_text"
  end

  test "goal_snapshot defaults blank fields" do
    assert Messages.goal_snapshot(%{}) == %{
             goal: "",
             goal_status: "none",
             goal_turns: 0
           }
  end

  test "compatible_provider_session? requires matching claude_code cursor" do
    msgs = [%{role: "user", text: "a"}, %{role: "assistant", text: "b"}]

    good = %{
      settings: %{provider: "claude_code", model: "m"},
      provider_session: %{
        provider: "claude_code",
        model: "m",
        session_id: "s",
        cursor: 1
      },
      messages: msgs
    }

    assert Messages.compatible_provider_session?(good)

    refute Messages.compatible_provider_session?(%{
             good
             | provider_session: %{good.provider_session | cursor: 99}
           })

    refute Messages.compatible_provider_session?(%{settings: %{provider: "xai", model: "g"}})

    codex_good = %{
      settings: %{provider: "codex", model: "gpt-5.6-sol"},
      provider_session: %{
        provider: "codex",
        model: "gpt-5.6-sol",
        session_id: "thread-123",
        cursor: 1,
        version: Brood.Server.Codex.session_version(),
        cwd: Brood.Server.Codex.sandbox_dir()
      },
      metadata: %{},
      messages: msgs
    }

    assert Messages.compatible_provider_session?(codex_good)
    assert length(Messages.provider_input(codex_good)) == 1

    codex_legacy =
      update_in(codex_good, [:provider_session], &Map.delete(&1, :version))

    refute Messages.compatible_provider_session?(codex_legacy)
    assert length(Messages.provider_input(codex_legacy)) == 2

    codex_relocated =
      put_in(codex_good, [:provider_session, :cwd], "/different/state/codex-sandbox")

    refute Messages.compatible_provider_session?(codex_relocated)
    assert length(Messages.provider_input(codex_relocated)) == 2
  end
end
