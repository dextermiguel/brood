defmodule Brood.Server.Provider.TerminationTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.{Loop, Termination}

  # A spec whose settling round reports whatever the caller hands back, so a
  # test can drive a real terminating signal through the shared loop and watch
  # what the loop does about it.
  defp spec(round_fun, counter, inputs) do
    %{
      request: fn input ->
        Agent.update(counter, &(&1 + 1))
        Agent.update(inputs, &(&1 ++ [input]))
        {:ok, round_fun.()}
      end,
      tool_calls: fn _round -> [] end,
      final_text: fn
        {:fail, termination} -> {:error, termination}
        {:fail_partial, termination, _partial} -> {:error, termination}
        {:ok, text} -> {:ok, text}
      end,
      final_items: fn
        {:ok, text} -> [%{role: "assistant", text: text}]
        _ -> []
      end,
      round_text: fn
        {:fail_partial, _termination, partial} -> partial
        _ -> ""
      end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _round -> %{} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn messages -> messages end,
      on_tool: fn _event -> :ok end,
      on_inbox: fn -> [] end
    }
  end

  defp run(round_fun, opts \\ []) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    {:ok, inputs} = Agent.start_link(fn -> [] end)
    result = Loop.run(spec(round_fun, counter, inputs), [%{role: "user", text: "go"}], opts)
    {result, Agent.get(counter, & &1)}
  end

  defp run_with_inputs(round_fun, opts \\ []) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    {:ok, inputs} = Agent.start_link(fn -> [] end)
    result = Loop.run(spec(round_fun, counter, inputs), [%{role: "user", text: "go"}], opts)
    {result, Agent.get(counter, & &1), Agent.get(inputs, & &1)}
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

    test "content filter and context overflow settle immediately without recovery" do
      for signal <- ["content_filter", "model_context_window_exceeded"] do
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

  describe "guided max_tokens recovery" do
    test "sends a steered second request and succeeds when the model recovers" do
      cap = Termination.normalize("Google AI Studio", "MAX_TOKENS")
      {:ok, rounds} = Agent.start_link(fn -> 0 end)

      round_fun = fn ->
        case Agent.get_and_update(rounds, &{&1, &1 + 1}) do
          0 -> {:fail, cap}
          _ -> {:ok, "recovered compact answer"}
        end
      end

      assert {{:ok, %{text: "recovered compact answer", next_input: next_input}}, 2,
              [first_input, second_input]} = run_with_inputs(round_fun)

      # Guided recovery must send a different, steered payload rather than
      # repeating the identical request, while keeping next_input clean.
      assert length(second_input) == length(first_input) + 1
      assert second_input != first_input
      assert Enum.take(second_input, length(first_input)) == first_input
      assert List.last(second_input).role == "user"

      assert next_input == [
               %{role: "user", text: "go"},
               %{role: "assistant", text: "recovered compact answer"}
             ]
    end

    test "stops at exactly two requests on persistent cap and preserves the native token" do
      for {provider, signal} <- [
            {"Google AI Studio", "MAX_TOKENS"},
            {"Anthropic", "max_tokens"},
            {"OpenAI", "max_output_tokens"},
            {"Z.AI", "length"}
          ] do
        cap = Termination.normalize(provider, signal)

        assert {{:error, reason}, 2} = run(fn -> {:fail, cap} end)
        assert reason =~ provider
        assert reason =~ signal
      end
    end

    test "a token cap is never laundered into silence by allow_empty_final?" do
      cap = Termination.normalize("OpenAI", "max_output_tokens")

      assert {{:error, reason}, 2} = run(fn -> {:fail, cap} end, allow_empty_final?: true)
      assert reason =~ "max_output_tokens"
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
            {"Z.AI", "length", :max_tokens},
            {"Google AI Studio", "MAX_TOKENS", :max_tokens},
            {"Claude Code", "error_max_turns", :error},
            {"Claude Code", "error_during_execution", :error}
          ] do
        termination = Termination.normalize(provider, signal)
        assert %Termination{kind: ^expected} = termination
        refute Termination.retryable?(termination)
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
