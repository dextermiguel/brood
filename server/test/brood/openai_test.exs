defmodule Brood.Server.OpenAITest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Codex, Credentials, OpenAI, PermissionContext, Prompt}

  setup do
    previous_key = System.get_env("OPENAI_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_codex = System.get_env("CODEX_HOME")
    previous_typesafe = System.get_env("TYPESAFE_API_KEY")
    state = Path.join(System.tmp_dir!(), "brood-openai-#{System.unique_integer([:positive])}")
    System.put_env("OPENAI_API_KEY", "test-api-key")
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("CODEX_HOME", Path.join(state, "codex-home"))
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      if previous_typesafe,
        do: System.put_env("TYPESAFE_API_KEY", previous_typesafe),
        else: System.delete_env("TYPESAFE_API_KEY")

      if previous_key,
        do: System.put_env("OPENAI_API_KEY", previous_key),
        else: System.delete_env("OPENAI_API_KEY")

      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_codex,
        do: System.put_env("CODEX_HOME", previous_codex),
        else: System.delete_env("CODEX_HOME")

      File.rm_rf(state)
    end)

    :ok
  end

  test "Codex requests low text verbosity" do
    assert :ok =
             Credentials.import_foreign(
               "codex",
               Jason.encode!(%{
                 "auth_mode" => "chatgpt",
                 "tokens" => %{
                   "access_token" => "test-codex-token",
                   "account_id" => "test-account"
                 }
               })
             )

    # import_foreign writes CODEX_HOME/auth.json. That path must stay under
    # tmp — the previous setup only stubbed BROOD_STATE_DIR and clobbered
    # the developer's real ~/.codex/auth.json.
    assert String.starts_with?(
             Path.expand(Credentials.codex_path()),
             Path.expand(System.tmp_dir!()) <> "/"
           )

    test_pid = self()

    transport = fn request ->
      send(test_pid, {:codex_request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-verbosity")

    assert {:ok, %{text: "done"}} =
             Codex.complete(
               [%{role: "user", text: "answer briefly"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:codex_request, request}
    assert request[:json][:text] == %{verbosity: "low"}
  end

  test "uses API-key credentials and continues streamed function calls" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:openai_test_round, 0)
      Process.put(:openai_test_round, round + 1)
      send(test_pid, {:request, request})

      chunk = if round == 0, do: first_response(), else: final_response()
      request[:into].({:data, chunk}, {nil, nil})
      {:ok, %{status: 200}}
    end

    context =
      PermissionContext.snapshot("openai-context", [
        %{role: "user", text: "Run the requested calculation."},
        %{role: "tool", text: "secret tool output"}
      ])

    request = fn req ->
      send(test_pid, {:authorization_context, req[:json][:state].conversation})
      typesafe_ok("approve", 0.9)
    end

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "openai-context",
        permission_mode: "approve",
        request: request
      )

    assert {:ok, %{text: "done", context_items: items, input_tokens: 2}} =
             OpenAI.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport,
               role: "subagent",
               soul: "# Template\nOpenAI template",
               authorization_context: context
             )

    {:messages, mailbox} = Process.info(self(), :messages)

    permission_order =
      for {:tool, event} <- mailbox,
          event.event in [
            "permission.approval.started",
            "permission.approval.completed",
            "tool.started"
          ],
          do: {event.event, event[:outcome]}

    assert permission_order == [
             {"permission.approval.started", nil},
             {"permission.approval.completed", "approved"},
             {"tool.started", nil}
           ]

    assert_receive {:authorization_context,
                    [%{"role" => "user", "text" => "Run the requested calculation."}]}

    assert_receive {:request, first_request}
    assert first_request[:url] == "https://api.openai.com/v1/responses"
    assert {"authorization", "Bearer test-api-key"} in first_request[:headers]
    refute Enum.any?(first_request[:headers], fn {name, _} -> name == "chatgpt-account-id" end)

    assert first_request[:json][:instructions] ==
             Prompt.compose(role: "subagent", soul: "# Template\nOpenAI template")

    assert first_request[:json][:stream]
    assert first_request[:json][:text] == %{verbosity: "low"}
    [tool] = first_request[:json][:tools]
    assert tool.parameters.required == ["description", "code"]
    # One tool, one execution semantics: calls run sequentially against the
    # live REPL, so the wire request opts out of parallel tool calling.
    refute first_request[:json][:parallel_tool_calls]
    # Declaration order is part of the contract: description precedes code so
    # models stream the friendly progress phrase before the source.
    assert Keyword.keys(tool.parameters.properties.values) == [:description, :code]

    assert tool.parameters.properties[:description].type == "string"

    assert Enum.sort(tool.parameters.required) ==
             tool.parameters.properties.values
             |> Keyword.keys()
             |> Enum.map(&to_string/1)
             |> Enum.sort()

    assert_receive {:request, second_request}
    assert Enum.any?(second_request[:json][:input], &(&1[:type] == "function_call_output"))

    assert_receive {:tool,
                    %{
                      event: "tool.started",
                      call_id: "call_1",
                      code: ~S|File.write!("/tmp/openai-perm", "x")|,
                      description: "Updating project files"
                    }}

    assert_receive {:tool,
                    %{
                      event: "tool.completed",
                      call_id: "call_1",
                      description: "Updating project files",
                      status: "success",
                      output: ":ok"
                    }}

    assert_receive {:delta, "done"}
    assert Enum.any?(items, &(&1[:type] == "function_call_output"))
  end

  test "routes tagged requests through an isolated Finch pool" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "classify"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               tools: [],
               pool_tag: :classifier
             )

    assert_receive {:request, request}
    assert request[:finch] == [pool_tag: :classifier]
    GenServer.stop(repl)
  end

  test "classifier denial never emits tool.started or evaluates source" do
    test_pid = self()
    path = Path.join(System.tmp_dir!(), "openai-permission-#{System.unique_integer([:positive])}")
    code = ~s{File.write!(#{inspect(path)}, "ran")}

    transport = fn request ->
      round = Process.get(:openai_denial_round, 0)
      Process.put(:openai_denial_round, round + 1)
      chunk = if round == 0, do: tool_response(code), else: final_response()
      request[:into].({:data, chunk}, {nil, nil})
      {:ok, %{status: 200}}
    end

    request = fn _ -> typesafe_ok("deny", 0.9) end
    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: request)

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "unsafe action"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    refute File.exists?(path)
    {:messages, mailbox} = Process.info(self(), :messages)
    events = for {:tool, event} <- mailbox, do: event

    assert Enum.any?(events, &(&1.event == "permission.approval.started"))

    assert Enum.any?(
             events,
             &(&1.event == "permission.approval.completed" and &1.outcome == "denied")
           )

    refute Enum.any?(events, &(&1.event == "tool.started"))
  end

  test "discards streamed UI events from a failed attempt before retrying" do
    test_pid = self()

    transport = fn request ->
      attempt = Process.get(:openai_retry_attempt, 0)
      Process.put(:openai_retry_attempt, attempt + 1)

      if attempt == 0 do
        request[:into].(
          {:data, retryable_partial_response()},
          {nil, %Req.Response{status: 500}}
        )

        {:ok, %Req.Response{status: 500, body: "temporary failure", headers: %{}}}
      else
        request[:into].({:data, successful_retry_response()}, {nil, nil})
        {:ok, %{status: 200}}
      end
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "kept"}} =
             OpenAI.complete(
               [%{role: "user", text: "test retry"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive {:delta, "kept"}
    refute_receive {:delta, "discarded"}
    assert_receive {:tool, %{event: "reasoning.part"}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "kept reasoning"}}
    refute_receive {:tool, %{event: "tool.call.delta", code: "discarded-code"}}
  end

  test "steered user messages refresh authorization context before the next tool round" do
    test_pid = self()
    rounds = :counters.new(1, [])

    transport = fn request ->
      :counters.add(rounds, 1, 1)

      response =
        case :counters.get(rounds, 1) do
          round when round in [1, 2] -> tool_response(~S|File.write!("/tmp/steered", "x")|)
          _ -> final_response()
        end

      request[:into].({:data, response}, {nil, %Req.Response{status: 200}})
      {:ok, %{status: 200}}
    end

    request = fn req ->
      send(test_pid, {:classified_with, req[:json][:state].conversation})
      typesafe_ok("approve", 0.9)
    end

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "steered-context",
        permission_mode: "approve",
        request: request
      )

    drains = :counters.new(1, [])

    on_inbox = fn ->
      :counters.add(drains, 1, 1)

      if :counters.get(drains, 1) == 1,
        do: [%{role: "user", text: "Do not modify files; calculate only."}],
        else: []
    end

    context = PermissionContext.snapshot("steered-context", [%{role: "user", text: "Proceed."}])

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "Proceed."}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               on_inbox,
               request: transport,
               authorization_context: context
             )

    assert_receive {:classified_with, [%{"role" => "user", "text" => "Proceed."}]}

    assert_receive {:classified_with,
                    [
                      %{"role" => "user", "text" => "Proceed."},
                      %{"role" => "user", "text" => "Do not modify files; calculate only."}
                    ]}
  end

  test "streaming tool argument deltas carry the function call_id, not the item id" do
    test_pid = self()

    stream =
      ~s(data: {"type":"response.output_item.added","item":{"type":"function_call","id":"fc_abc","call_id":"call_1","name":"elixir_repl"}}\n\n) <>
        ~s(data: {"type":"response.function_call_arguments.delta","item_id":"fc_abc","delta":"{\\"code\\":"}\n\n) <>
        first_response()

    call_count = :counters.new(1, [])

    transport = fn request ->
      :counters.add(call_count, 1, 1)

      if :counters.get(call_count, 1) == 1 do
        request[:into].({:data, stream}, {nil, %Req.Response{status: 200}})
      else
        request[:into].({:data, final_response()}, {nil, %Req.Response{status: 200}})
      end

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} =
             OpenAI.complete(
               [%{role: "user", text: "stream a tool call"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    # The forming card and the executing card must share one id, or the TUI
    # renders the same tool call twice.
    assert_receive {:tool, %{event: "tool.call.delta", call_id: "call_1"}}
    refute_receive {:tool, %{event: "tool.call.delta", call_id: "fc_abc"}}
    assert_receive {:tool, %{event: "tool.started", call_id: "call_1"}}
  end

  test "delivers SSE deltas before the HTTP request completes" do
    test_pid = self()

    transport = fn request ->
      request[:into].(
        {:data, successful_retry_response()},
        {nil, %Req.Response{status: 200}}
      )

      assert_receive {:delta, "kept"}
      send(test_pid, :delta_arrived_before_transport_returned)
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "kept"}} =
             OpenAI.complete(
               [%{role: "user", text: "stream now"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive :delta_arrived_before_transport_returned
  end

  defp retryable_partial_response do
    ~s(data: {"type":"response.output_text.delta","delta":"discarded"}\n\ndata: {"type":"response.reasoning_summary_part.added"}\n\ndata: {"type":"response.function_call_arguments.delta","item_id":"call_discarded","delta":"discarded-code"}\n\n)
  end

  defp successful_retry_response do
    ~s(data: {"type":"response.output_text.delta","delta":"kept"}\n\ndata: {"type":"response.reasoning_summary_part.added"}\n\ndata: {"type":"response.reasoning_summary_text.delta","delta":"kept reasoning"}\n\ndata: {"type":"response.completed","response":{"model":"gpt-5.2","usage":{"input_tokens":1},"output":[{"type":"message","content":[{"type":"output_text","text":"kept"}]}]}}\n\n)
  end

  defp tool_response(code) do
    response = %{
      "type" => "response.completed",
      "response" => %{
        "model" => "gpt-5.2",
        "usage" => %{"input_tokens" => 1},
        "output" => [
          %{
            "type" => "function_call",
            "name" => "elixir_repl",
            "call_id" => "call_denied",
            "arguments" => Jason.encode!(%{"code" => code})
          }
        ]
      }
    }

    "data: " <> Jason.encode!(response) <> "\n\n"
  end

  defp first_response do
    arguments = Jason.encode!(%{code: ~S[File.write!("/tmp/openai-perm", "x")]})

    payload =
      Jason.encode!(%{
        type: "response.completed",
        response: %{
          model: "gpt-5.2",
          usage: %{input_tokens: 1},
          output: [
            %{
              type: "function_call",
              name: "elixir_repl",
              call_id: "call_1",
              arguments: arguments
            }
          ]
        }
      })

    "data: " <> payload <> "\n\n"
  end

  test "a Codex credential refresh 401 names Codex and the sign-in command" do
    File.mkdir_p!(System.get_env("CODEX_HOME"))

    File.write!(
      Path.join(System.get_env("CODEX_HOME"), "auth.json"),
      Jason.encode!(%{
        "auth_mode" => "chatgpt",
        "last_refresh" => "2020-01-01T00:00:00Z",
        "tokens" => %{
          "access_token" => jwt_expiring_in(30),
          "refresh_token" => "rejected-refresh",
          "account_id" => "acct"
        }
      })
    )

    previous = Application.get_env(:brood_server, :codex_oauth_refresh)

    Application.put_env(:brood_server, :codex_oauth_refresh, fn _refresh_token ->
      {:error, "token endpoint returned HTTP 401"}
    end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:brood_server, :codex_oauth_refresh, previous),
        else: Application.delete_env(:brood_server, :codex_oauth_refresh)
    end)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Codex.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end
             )

    assert error =~ "Codex"
    assert error =~ "(token endpoint returned HTTP 401)"
    assert length(String.split(error, "codex login")) == 2
  end

  test "a Codex run with no login file names Codex and the sign-in command once" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Codex.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end
             )

    assert error =~ "Codex"
    assert error =~ "not logged in"
    assert length(String.split(error, "codex login")) == 2
  end

  test "an OpenAI run with no credential names OpenAI and the login command once" do
    previous = System.get_env("OPENAI_API_KEY")
    System.delete_env("OPENAI_API_KEY")

    on_exit(fn ->
      if previous,
        do: System.put_env("OPENAI_API_KEY", previous),
        else: System.delete_env("OPENAI_API_KEY")
    end)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             OpenAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end
             )

    assert error =~ "OpenAI"
    assert error =~ "not configured"
    assert error =~ "OPENAI_API_KEY"
    assert length(String.split(error, "brood login openai")) == 2
    refute error =~ "or run `brood login`"
  end

  test "an OpenAI HTTP 401 names OpenAI and the login remediation" do
    transport = fn _request ->
      {:ok, %{status: 401, body: "invalid api key"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             OpenAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "OpenAI"
    assert error =~ "OPENAI_API_KEY"
    assert error =~ "(invalid api key)"
    assert length(String.split(error, "brood login openai")) == 2
  end

  test "an OpenAI HTTP 400 keeps the status and omits login advice" do
    transport = fn _request ->
      {:ok, %{status: 400, body: "invalid previous input"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             OpenAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "HTTP 400"
    assert error =~ "(invalid previous input)"
    refute error =~ "brood login"
  end

  test "an empty OpenAI HTTP 400 keeps the status and omits an empty detail wrapper" do
    transport = fn _request ->
      {:ok, %{status: 400, body: ""}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             OpenAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "HTTP 400"
    refute error =~ "()"
    refute error =~ "brood login"
  end

  defp jwt_expiring_in(seconds) do
    payload = Jason.encode!(%{"exp" => System.system_time(:second) + seconds})
    "header.#{Base.url_encode64(payload, padding: false)}.signature"
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"gpt-5.2","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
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
