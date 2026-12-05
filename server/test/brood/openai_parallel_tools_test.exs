defmodule Brood.Server.OpenAIParallelToolsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, OpenAI}

  setup do
    previous_key = System.get_env("OPENAI_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_typesafe = System.get_env("TYPESAFE_API_KEY")
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    state =
      Path.join(System.tmp_dir!(), "brood-parallel-tools-#{System.unique_integer([:positive])}")

    System.put_env("OPENAI_API_KEY", "test-api-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_typesafe,
        do: System.put_env("TYPESAFE_API_KEY", previous_typesafe),
        else: System.delete_env("TYPESAFE_API_KEY")

      if previous_key,
        do: System.put_env("OPENAI_API_KEY", previous_key),
        else: System.delete_env("OPENAI_API_KEY")

      System.put_env(
        "BROOD_STATE_DIR",
        previous_state || Application.fetch_env!(:brood_server, :test_state_dir)
      )

      File.rm_rf(state)
    end)

    log = Path.join(System.tmp_dir!(), "parallel-log-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(log) end)
    %{log: log}
  end

  defp two_call_round(codes) do
    calls =
      for {code, index} <- Enum.with_index(codes, 1) do
        %{
          "type" => "function_call",
          "name" => "elixir_repl",
          "call_id" => "call_#{index}",
          "arguments" => Jason.encode!(%{"code" => code, "description" => "Step #{index}"})
        }
      end

    payload = %{
      "type" => "response.completed",
      "response" => %{
        "model" => "gpt-5.2",
        "usage" => %{"input_tokens" => 1},
        "output" => calls
      }
    }

    "data: " <> Jason.encode!(payload) <> "\n\n"
  end

  defp final_response do
    ~s(data: {"type":"response.completed","response":{"model":"gpt-5.2","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
  end

  defp transport(first) do
    counter = :counters.new(1, [])

    fn request ->
      :counters.add(counter, 1, 1)
      chunk = if :counters.get(counter, 1) == 1, do: first, else: final_response()
      request[:into].({:data, chunk}, {nil, %Req.Response{status: 200}})
      {:ok, %{status: 200}}
    end
  end

  defp append(log, entry), do: File.write!(log, entry <> "\n", [:append])

  test "both calls in a round are classified before either one evaluates", %{log: log} do
    codes =
      for step <- ["one", "two"],
          do: ~s|File.write!(#{inspect(log)}, "ran:#{step}\\n", [:append])|

    request = fn req ->
      source = req[:json][:state].elixir
      step = if String.contains?(source, "one"), do: "one", else: "two"
      append(log, "entered:" <> step)
      Process.sleep(120)
      append(log, "verdict:" <> step)
      typesafe_ok("approve", 0.9)
    end

    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: request)

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "do both"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport(two_call_round(codes))
             )

    entries = log |> File.read!() |> String.split("\n", trim: true)

    # Both inspections are in flight before either verdict lands (serial
    # review would interleave entered/verdict per call), and no call
    # evaluates until the whole round has been reviewed.
    assert Enum.sort(Enum.take(entries, 2)) == ["entered:one", "entered:two"]
    assert Enum.sort(Enum.slice(entries, 2, 2)) == ["verdict:one", "verdict:two"]
    assert Enum.drop(entries, 4) == ["ran:one", "ran:two"]
    GenServer.stop(repl)
  end

  # A REPL that dies before its round is reviewed used to take the whole
  # inference task down with it; the round must degrade to tool errors.
  test "a dead REPL session fails the round's calls instead of the run" do
    {:ok, repl} = AgentRepl.start_link(permission_mode: "allow_all")
    GenServer.stop(repl)

    test_pid = self()

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "do both"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport(two_call_round(["1 + 1", "2 + 2"]))
             )

    {:messages, mailbox} = Process.info(self(), :messages)
    events = for {:tool, event} <- mailbox, do: event
    completions = Enum.filter(events, &(&1.event == "tool.completed"))

    assert length(completions) == 2
    assert Enum.all?(completions, &(&1.status == "failure"))
  end

  test "a denied call never evaluates while its approved sibling still runs", %{log: log} do
    codes = [
      ~s|File.write!(#{inspect(log)}, "ran:safe\\n", [:append])|,
      ~s|File.write!(#{inspect(log)}, "ran:unsafe\\n", [:append])|
    ]

    request = fn req ->
      source = req[:json][:state].elixir

      if String.contains?(source, "unsafe"),
        do: typesafe_ok("deny", 0.9),
        else: typesafe_ok("approve", 0.9)
    end

    test_pid = self()
    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: request)

    assert {:ok, %{text: "done", context_items: items}} =
             OpenAI.complete(
               [%{role: "user", text: "do both"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport(two_call_round(codes))
             )

    assert File.read!(log) |> String.split("\n", trim: true) == ["ran:safe"]

    # The model still receives one output per call, in provider order.
    outputs = for item <- items, item[:type] == "function_call_output", do: item
    assert [%{call_id: "call_1"}, %{call_id: "call_2", output: denial}] = outputs
    assert denial =~ "denied"
    assert denial =~ "rejected"

    {:messages, mailbox} = Process.info(self(), :messages)
    events = for {:tool, event} <- mailbox, do: event

    assert Enum.any?(events, &(&1.event == "tool.started" and &1.call_id == "call_1"))
    refute Enum.any?(events, &(&1.event == "tool.started" and &1.call_id == "call_2"))

    assert Enum.any?(
             events,
             &(&1.event == "tool.completed" and &1.call_id == "call_2" and &1.status == "failure")
           )

    GenServer.stop(repl)
  end

  defp typesafe_ok(choice, confidence) do
    {:ok,
     %{
       status: 200,
       body: %{
         "answers" => %{
           "decision" => %{
             "type" => "choice",
             "choice" => choice,
             "confidence" => confidence,
             "probabilities" => %{choice => confidence}
           },
           "reason" => %{
             "type" => "choice",
             "choice" => "unrelated",
             "confidence" => 0.9,
             "probabilities" => %{"unrelated" => 0.9}
           }
         }
       }
     }}
  end
end
