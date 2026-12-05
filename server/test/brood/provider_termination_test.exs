defmodule Brood.Server.Provider.TerminationTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.{Loop, Termination}

  # A spec whose settling round reports whatever the caller hands back, so a
  # test can drive a real terminating signal through the shared loop and watch
  # what the loop does about it.
  defp spec(round_fun, counter) do
    %{
      request: fn _input ->
        Agent.update(counter, &(&1 + 1))
        {:ok, round_fun.()}
      end,
      tool_calls: fn _round -> [] end,
      final_text: fn
        {:fail, termination} -> {:error, termination}
        {:ok, text} -> {:ok, text}
      end,
      final_items: fn _round -> [] end,
      round_text: fn _round -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _round -> %{} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn _messages -> [] end,
      on_tool: fn _event -> :ok end,
      on_inbox: fn -> [] end
    }
  end

  defp run(round_fun, opts \\ []) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    result = Loop.run(spec(round_fun, counter), [], opts)
    {result, Agent.get(counter, & &1)}
  end

  describe "deterministic terminations are not retried" do
    test "a refusal fails the run on the first round and names itself" do
      refusal = Termination.normalize("Anthropic", "refusal")

      assert {{:error, reason}, requests} = run(fn -> {:fail, refusal} end)

      # One request only: re-sending an identical refused payload re-trips the
      # same safeguard, so the loop must not spend a second round on it.
      assert requests == 1
      assert reason =~ "refused"
      assert reason =~ "Anthropic"
      refute reason =~ "returned no text"
    end

    test "content filter, token cap and context overflow all settle immediately" do
      for signal <- ["content_filter", "max_output_tokens", "model_context_window_exceeded"] do
        termination = Termination.normalize("OpenAI", signal)

        assert {{:error, _reason}, requests} = run(fn -> {:fail, termination} end)
        assert requests == 1, "#{signal} should not be retried"
      end
    end

    test "provider-supplied detail survives into the surfaced reason" do
      termination = Termination.normalize("OpenAI", "content_filter", "flagged by output policy")

      assert {{:error, reason}, 1} = run(fn -> {:fail, termination} end)
      assert reason =~ "flagged by output policy"
    end
  end

  describe "unknown-cause empty rounds keep their transient handling" do
    test "an empty round with no native signal is retried once and can recover" do
      empty = Termination.normalize("Codex", nil)
      {:ok, rounds} = Agent.start_link(fn -> 0 end)

      round_fun = fn ->
        case Agent.get_and_update(rounds, &{&1, &1 + 1}) do
          0 -> {:fail, empty}
          _ -> {:ok, "recovered"}
        end
      end

      assert {{:ok, %{text: "recovered"}}, requests} = run(round_fun)
      assert requests == 2
    end

    test "a legacy bare-string reason still behaves as a retryable empty round" do
      {:ok, rounds} = Agent.start_link(fn -> 0 end)

      round_fun = fn ->
        case Agent.get_and_update(rounds, &{&1, &1 + 1}) do
          0 -> {:fail, "Codex returned no text: [\"reasoning\"]"}
          _ -> {:ok, "recovered"}
        end
      end

      assert {{:ok, %{text: "recovered"}}, requests} = run(round_fun)
      assert requests == 2
    end

    test "a hard non-termination error is surfaced verbatim without a retry" do
      assert {{:error, "credentials expired"}, requests} =
               run(fn -> {:fail, "credentials expired"} end)

      assert requests == 1
    end
  end

  describe "silent control turns" do
    test "an empty round may be accepted as silence" do
      empty = Termination.normalize("Anthropic", nil)

      assert {{:ok, %{text: ""}}, 1} = run(fn -> {:fail, empty} end, allow_empty_final?: true)
    end

    test "a refusal is never laundered into silence" do
      refusal = Termination.normalize("Anthropic", "refusal")

      # allow_empty_final? exists so a hop-limited control turn can end without
      # prose. A tripped safeguard is not silence and must still be reported.
      assert {{:error, reason}, 1} = run(fn -> {:fail, refusal} end, allow_empty_final?: true)
      assert reason =~ "refused"
    end
  end

  describe "normalization across provider vocabularies" do
    test "each provider's own token maps onto a shared kind" do
      for {provider, signal, expected} <- [
            {"Anthropic", "refusal", :refusal},
            {"Anthropic", "model_context_window_exceeded", :context_overflow},
            {"Anthropic", "max_tokens", :max_tokens},
            {"OpenAI", "content_filter", :content_filter},
            {"OpenAI", "max_output_tokens", :max_tokens},
            {"Claude Code", "error_max_turns", :error},
            {"Claude Code", "error_during_execution", :error}
          ] do
        assert %Termination{kind: ^expected} = Termination.normalize(provider, signal)
      end
    end

    test "an unrecognised or absent signal degrades to a retryable empty round" do
      assert Termination.retryable?(Termination.normalize("xAI", nil))
      assert Termination.retryable?(Termination.normalize("xAI", "some_future_reason"))
      refute Termination.retryable?(Termination.normalize("xAI", "refusal"))
    end

    test "the raw provider token is preserved for diagnosis" do
      assert %Termination{raw: "refusal"} = Termination.normalize("Anthropic", "refusal")
    end
  end
end
