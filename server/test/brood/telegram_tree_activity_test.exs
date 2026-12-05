defmodule Brood.Server.TelegramTreeActivityTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Telegram.{Bot, Client, Store}

  defmodule TreeAgents do
    def subscribe(subscriber) do
      send(subscriber, {:conversation_event, snapshot_event()})
      :ok
    end

    def snapshot(id) do
      case Enum.find(agents(), &(Map.get(&1, :id) == id)) do
        nil -> {:error, "unknown agent"}
        agent -> {:ok, agent}
      end
    end

    defp snapshot_event, do: %{event: "agents.updated", agents: agents()}

    defp agents do
      Agent.get(Process.whereis(:telegram_tree_agents), & &1)
    end
  end

  setup do
    Process.register(self(), :telegram_tree_observer)
    {:ok, agents} = Agent.start_link(fn -> [] end, name: :telegram_tree_agents)

    directory =
      Path.join(
        System.tmp_dir!(),
        "brood-telegram-tree-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      if Process.whereis(:telegram_tree_observer), do: Process.unregister(:telegram_tree_observer)
      # Bots trap exits, so terminate/2 (and in-flight poll tasks) can still write
      # into the state dir while it is being removed. Kill them and wait first.
      kill_bots()
      if Process.alive?(agents), do: Agent.stop(agents)
      remove_directory(directory)
    end)

    %{directory: directory}
  end

  defp kill_bots do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary) || :none],
        {Bot, :init, 1} == Keyword.get(dictionary, :"$initial_call") do
      reference = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^reference, :process, ^pid, _reason} -> :ok
      after
        1_000 -> :ok
      end
    end

    :ok
  end

  defp remove_directory(directory, attempts \\ 20) do
    case File.rm_rf(directory) do
      {:ok, _} ->
        :ok

      {:error, _reason, _path} when attempts > 1 ->
        Process.sleep(10)
        remove_directory(directory, attempts - 1)

      {:error, _reason, _path} ->
        :ok
    end
  end

  test "only nested descendants contribute to aggregate typing and stale timers stay inert", %{
    directory: directory
  } do
    agents = [
      summary("bound", nil),
      summary("child", "bound"),
      summary("grandchild", "child"),
      summary("sibling", nil)
    ]

    Agent.update(:telegram_tree_agents, fn _ -> agents end)
    bot = start_bound_bot(directory)
    await_topology(bot, 4)

    send(bot, event("sibling", "run.started"))
    refute_receive {:telegram_tree_request, "sendChatAction", _}, 40

    send(bot, event("grandchild", "run.started"))
    assert_receive {:telegram_tree_request, "sendChatAction", _}
    assert %{tree_active: true, typing_timer: {timer_reference, _}} = :sys.get_state(bot)

    send(bot, event("bound", "run.started"))
    send(bot, event("child", "run.started"))

    send(bot, {
      :conversation_event,
      %{agent_id: "bound", event: "assistant.completed", message: %{text: "parent done"}}
    })

    assert_eventually(fn ->
      state = :sys.get_state(bot)
      state.tree_active and MapSet.member?(state.running_ids, "child")
    end)

    send(bot, event("child", "assistant.cancelled"))
    assert :sys.get_state(bot).tree_active

    send(bot, event("grandchild", "assistant.cancelled"))

    assert_eventually(fn ->
      state = :sys.get_state(bot)
      not state.tree_active and state.typing_timer == nil
    end)

    assert_receive {:telegram_tree_request, "sendMessage", %{text: "parent done"}}
    flush_requests()
    send(bot, {:renew_typing, timer_reference})
    refute_receive {:telegram_tree_request, "sendChatAction", _}, 40

    send(bot, {
      :conversation_event,
      %{agent_id: "child", event: "assistant.completed", message: %{text: "child reply"}}
    })

    refute_receive {:telegram_tree_request, "sendMessage", _}, 40
  end

  test "restart snapshot resumes typing for a running nested descendant", %{directory: directory} do
    Agent.update(:telegram_tree_agents, fn _ ->
      [
        summary("bound", nil),
        summary("child", "bound"),
        summary("grandchild", "child", "running")
      ]
    end)

    bot = start_bound_bot(directory)

    assert_receive {:telegram_tree_request, "sendChatAction", %{chat_id: 456}}

    assert_eventually(fn ->
      state = :sys.get_state(bot)
      state.tree_active and MapSet.member?(state.running_ids, "grandchild")
    end)
  end

  defp start_bound_bot(directory) do
    binding_store = Store.new(Path.join(directory, "binding.json"))

    :ok =
      Store.save(binding_store, %{
        "binding" => %{"agent_id" => "bound", "chat_id" => 456, "thread_id" => nil}
      })

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(),
        allowed_user_id: 123,
        state_dir: directory,
        agents: TreeAgents,
        schedule_poll: false,
        typing_interval_ms: 5_000
      )

    bot
  end

  defp summary(id, parent_id, status \\ "idle") do
    %{id: id, parent_id: parent_id, status: status, background_job_count: 0}
  end

  defp event(agent_id, name), do: {:conversation_event, %{agent_id: agent_id, event: name}}

  defp fake_client do
    Client.new(
      token: "test-token",
      request: fn options ->
        method = options[:url] |> String.split("/") |> List.last()

        send(
          Process.whereis(:telegram_tree_observer),
          {:telegram_tree_request, method, options[:form]}
        )

        result =
          if method == "sendMessage", do: %{"message_id" => 101}, else: true

        {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
      end
    )
  end

  defp await_topology(bot, count) do
    assert_eventually(fn -> map_size(:sys.get_state(bot).agent_summaries) == count end)
    flush_requests()
  end

  defp flush_requests do
    receive do
      {:telegram_tree_request, _, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp assert_eventually(callback, attempts \\ 30)

  defp assert_eventually(callback, attempts) when attempts > 0 do
    if callback.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(callback, attempts - 1)
    end
  end

  defp assert_eventually(_callback, 0), do: flunk("condition did not become true")
end
