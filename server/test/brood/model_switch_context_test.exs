defmodule Brood.Server.ModelSwitchContextTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}
  alias Brood.Server.Provider.Router

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-model-switch-#{System.unique_integer([:positive])}")

    previous =
      Map.take(System.get_env(), [
        "BROOD_STATE_DIR",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "HOME"
      ])

    home = Path.join(state_dir, "home")
    File.mkdir_p!(home)
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("HOME", home)

    Enum.each(
      [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY"
      ],
      &System.delete_env/1
    )

    Router.clear_remembered_limits()

    on_exit(fn ->
      Router.clear_remembered_limits()
      File.rm_rf(state_dir)

      Enum.each(
        [
          "BROOD_STATE_DIR",
          "OPENAI_API_KEY",
          "ANTHROPIC_API_KEY",
          "XAI_API_KEY",
          "OPENROUTER_API_KEY",
          "HOME"
        ],
        &System.delete_env/1
      )

      Enum.each(previous, fn {key, value} -> System.put_env(key, value) end)
    end)

    %{state_dir: state_dir}
  end

  test "context_limit is model-specific" do
    assert Router.context_limit("anthropic", "claude-sonnet-5") == 200_000
    assert Router.context_limit("openrouter", "openai/gpt-5.2") == 128_000
    assert Router.context_limit("openai", "gpt-5.2") == 272_000

    seed =
      Enum.find(Router.known_models(), &(&1.provider == "codex" and &1.model == "gpt-5.6-luna"))

    assert seed != nil
    assert Router.context_limit("codex", "gpt-5.6-luna") == seed.context_limit
    assert seed.context_limit != Router.context_limit("anthropic", "claude-sonnet-5")
  end

  test "switching models updates context_limit and blocks overflow" do
    agent_id = "switch-agent"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ ->
      {:ok, %{text: "done", context_limit: 272_000, input_tokens: 150_000}}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
    assert %{context_limit: 272_000, input_tokens: 150_000} = Conversation.snapshot(conversation)

    # While the openai-native context stands, its measured 150k usage is
    # authoritative: it does not fit openrouter's 128k window.
    assert {:error, reason} =
             Conversation.ensure_context_fits("openrouter", "openai/gpt-5.2", conversation)

    assert reason =~ "128000" or reason =~ "128_000"
    assert reason =~ "150000" or reason =~ "150_000"

    # Fits anthropic (200k)
    assert :ok = Conversation.ensure_context_fits("anthropic", "claude-sonnet-5", conversation)
    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-5"})
    assert :ok = Conversation.reload_settings(conversation)

    # The switch drops the native continuation, so the next run replays the
    # in-memory transcript — and the advertised usage restates from that same
    # memory instead of carrying the old model's measurement forward.
    snapshot = Conversation.snapshot(conversation)
    assert %{provider: "anthropic", model: "claude-sonnet-5", context_limit: 200_000} = snapshot
    assert snapshot.input_tokens < 1_000
  end

  test "completed response preserves selected provider and model context limit" do
    agent_id = "response-context-agent"
    :ok = AgentMetadata.create(agent_id)

    :ok =
      AgentMetadata.update(agent_id, %{
        provider: "openrouter",
        model: "openai/gpt-5.6-terra"
      })

    System.put_env("OPENROUTER_API_KEY", "test-openrouter-key")

    Router.available_models(
      request: fn request ->
        if String.contains?(request[:url], "openrouter.ai") do
          {:ok,
           %{
             status: 200,
             body: %{
               "data" => [
                 %{
                   "id" => "openai/gpt-5.6-terra",
                   "name" => "Terra",
                   "context_length" => 1_050_000,
                   "supported_parameters" => ["tools"],
                   "architecture" => %{"output_modalities" => ["text"]}
                 }
               ]
             }
           }}
        else
          {:ok, %{status: 503, body: "offline"}}
        end
      end
    )

    inference = fn _ ->
      {:ok,
       %{
         text: "done",
         provider: "codex",
         model: "gpt-5.6-terra",
         context_limit: 272_000,
         input_tokens: 10
       }}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    assert %{provider: "openrouter", model: "openai/gpt-5.6-terra", context_limit: 1_050_000} =
             Conversation.snapshot(conversation)
  end

  test "available_models include per-model context_limit" do
    transport = fn _ -> {:ok, %{status: 503, body: "offline"}} end
    models = Router.available_models(request: transport)

    anthropic =
      Enum.find(models, &(&1.provider == "anthropic" and &1.model == "claude-sonnet-5"))

    assert anthropic.context_limit == 200_000

    openrouter =
      Enum.find(models, &(&1.provider == "openrouter" and &1.model == "openai/gpt-5.2"))

    assert openrouter.context_limit == 128_000
  end

  test "a mid-run model switch halts the old-model run and restarts it on the new model" do
    agent_id = "midrun-switch-agent"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    parent = self()

    # First run blocks forever (an in-flight turn pinned to the old model);
    # any run after the switch completes normally.
    {:ok, runs} = Agent.start_link(fn -> 0 end)

    inference = fn messages ->
      run = Agent.get_and_update(runs, &{&1 + 1, &1 + 1})
      send(parent, {:inference, run, self(), messages})

      if run == 1 do
        Process.sleep(:infinity)
      else
        {:ok, %{text: "done on new model"}}
      end
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("long task", conversation)
    assert_receive {:inference, 1, first_pid, _}, 1_000
    first_ref = Process.monitor(first_pid)
    assert Conversation.snapshot(conversation).status == "running"

    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-5"})
    assert :ok = Conversation.reload_settings(conversation)

    # The stuck old-model task is killed, and the turn restarts by replaying
    # the transcript — same user message, new settings.
    assert_receive {:DOWN, ^first_ref, :process, ^first_pid, _}, 1_000
    assert_receive {:inference, 2, _pid, messages}, 1_000
    assert Enum.any?(messages, &(&1.role == "user" and &1.text == "long task"))

    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
    snapshot = Conversation.snapshot(conversation)
    assert %{provider: "anthropic", model: "claude-sonnet-5"} = snapshot
    assert Enum.any?(snapshot.messages, &(&1.text == "done on new model"))
  end

  test "reload_settings without a model change leaves an in-flight run untouched" do
    agent_id = "no-switch-agent"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    parent = self()

    inference = fn messages ->
      send(parent, {:inference, self(), messages})
      receive do: (:finish -> {:ok, %{text: "done"}})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("steady", conversation)
    assert_receive {:inference, first_pid, _}, 1_000

    # A non-model settings change (e.g. permission mode) reloads in place.
    :ok = AgentMetadata.update(agent_id, %{permission_mode: "allow_all"})
    assert :ok = Conversation.reload_settings(conversation)

    refute_receive {:inference, _, _}, 200
    assert Process.alive?(first_pid)
    assert Conversation.snapshot(conversation).status == "running"

    send(first_pid, :finish)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
  end

  defp assert_eventually(check, attempts \\ 40)

  defp assert_eventually(check, attempts) when attempts > 0 do
    if check.() do
      :ok
    else
      Process.sleep(25)
      assert_eventually(check, attempts - 1)
    end
  end

  defp assert_eventually(_check, 0), do: flunk("condition did not become true")
end
