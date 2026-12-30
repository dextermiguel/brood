defmodule Brood.Server.ManualTurnsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore, ManualTurns}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "manual-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    File.mkdir!(dir)
    old = System.fetch_env!("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", dir)

    on_exit(fn ->
      Application.delete_env(:brood_server, :manual_turns)
      System.put_env("BROOD_STATE_DIR", old)
      File.rm_rf!(dir)
    end)

    ManualTurns.install!(:new)
    :ok = AgentMetadata.create("lead")
    {:ok, server: boot(), dir: dir}
  end

  defp boot do
    test = self()

    {:ok, pid} =
      Conversation.start_link(
        name: nil,
        register?: false,
        agent_id: "lead",
        inference: fn _ ->
          send(test, :unexpected_start)
          {:error, "unexpected"}
        end
      )

    pid
  end

  defp settle(pid, attempts \\ 150)
  defp settle(_, 0), do: flunk("did not settle")

  defp settle(pid, n) do
    if Conversation.snapshot(pid).status != "idle" do
      Process.sleep(15)
      settle(pid, n - 1)
    end
  end

  test "two late reports wait across restart and reach one authorized input", %{server: server} do
    test = self()
    assert {:ok, _} = Conversation.deliver("child-a", "first result", 4, server)
    assert {:ok, [a]} = ManualTurns.snapshot(server)
    assert {:ok, _} = Conversation.deliver("child-b", "second result", 3, server)
    assert {:ok, [^a, b]} = ManualTurns.snapshot(server)
    refute_receive :unexpected_start

    assert {:error, _} =
             ManualTurns.run(server, [a], ManualTurns.release(), fn _, _ -> flunk("stale") end)

    GenServer.stop(server)
    Application.delete_env(:brood_server, :manual_turns)
    assert catch_error(ManualTurns.controller!())
    ManualTurns.install!(:recover)
    pid = boot()
    send(pid, :resume_inbox)
    assert {:ok, [^a, ^b]} = ManualTurns.snapshot(pid)
    refute_receive :unexpected_start

    turn = fn messages, drain ->
      send(test, {:observed, Enum.map(messages, & &1.text), drain.()})
      {:ok, "both checked"}
    end

    assert :started = ManualTurns.run(pid, [a, b], ManualTurns.release(), turn)
    assert_receive {:observed, input, []}

    assert Enum.filter(input, &String.starts_with?(&1, "[from:")) == [
             "[from: child-a]\n\nfirst result",
             "[from: child-b]\n\nsecond result"
           ]

    settle(pid)
    assert {:ok, []} = ManualTurns.snapshot(pid)
    assert {:error, _} = ManualTurns.run(pid, [a, b], ManualTurns.release(), turn)
    assert {:ok, %{inbox: []}} = ConversationStore.load_with_context("lead")
    refute_receive {:observed, _, _}
    refute_receive :unexpected_start
  end

  test "only the controller can consume peer work and unrelated lanes stay queued", %{server: pid} do
    {:ok, _} = Conversation.submit("user work", pid)
    {:ok, _} = Conversation.deliver("background", "notice", 3, pid)
    {:ok, _} = Conversation.enqueue("another", "assignment", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)

    assert {:error, _} =
             Task.async(fn ->
               GenServer.call(pid, {:manual_run, [item], make_ref(), make_ref()})
             end)
             |> Task.await()

    assert {:error, _} = Conversation.send_queued_now(item.id, pid)
    assert {:error, _} = Conversation.remove_from_queue(item.id, pid)

    assert :started =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ -> {:ok, "done"} end)

    settle(pid)
    {:ok, ctx} = ConversationStore.load_with_context("lead")
    assert Enum.map(ctx.inbox, & &1.sender) == ["user", "background"]
    refute_receive :unexpected_start
  end

  test "reports during work survive tool drains and settlement", %{server: pid} do
    owner = self()
    {:ok, _} = Conversation.enqueue("boss", "task", 4, pid)
    {:ok, [work]} = ManualTurns.snapshot(pid)

    turn = fn _, drain ->
      send(owner, {:running, self()})

      receive do
        :finish -> send(owner, {:drained, drain.()})
      after
        2_000 -> flunk("missing finish")
      end

      {:ok, "settled"}
    end

    assert :started = ManualTurns.run(pid, [work], ManualTurns.release(), turn)
    assert_receive {:running, task}
    {:ok, _} = Conversation.deliver("child", "later", 2, pid)
    assert {:ok, [item]} = ManualTurns.snapshot(pid)
    assert {:error, _} = ManualTurns.run(pid, [item], ManualTurns.release(), turn)
    send(task, :finish)
    assert_receive {:drained, []}
    settle(pid)
    assert {:ok, [^item]} = ManualTurns.snapshot(pid)
    refute_receive :unexpected_start
  end

  test "a release is quiet and an old approval cannot cross a pause", %{server: pid} do
    owner = self()

    call = fn _, _ ->
      send(owner, :invoked)
      {:ok, "done"}
    end

    {:ok, _} = Conversation.enqueue("boss", "make decision", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    old = ManualTurns.release()
    :ok = ManualTurns.pause()
    assert {:error, :held} = ManualTurns.run(pid, [item], old, call)
    fresh = ManualTurns.release()
    assert {:error, :held} = ManualTurns.run(pid, [item], old, call)
    refute_receive :invoked
    assert :started = ManualTurns.run(pid, [item], fresh, call)
    assert_receive :invoked
    settle(pid)
    refute_receive :invoked
  end

  test "a torn journal never starts the provider", %{server: pid} do
    {:ok, _} = Conversation.enqueue("boss", "assigned", 2, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    File.write!(ConversationStore.path("lead"), "{", [:append])

    assert {:error, :reconcile} =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ ->
               flunk("torn journal")
             end)

    assert {:ok, [^item]} = ManualTurns.snapshot(pid)
  end

  test "a controller lost before authorization denies the waiting task" do
    owner = self()
    ref = make_ref()

    controller =
      spawn(fn ->
        receive do
          {:manual_ready, ^ref, pid} -> send(owner, {:waiting, pid})
        end
      end)

    task = Task.async(fn -> ManualTurns.inference(controller, ref).([], fn -> [] end) end)
    assert_receive {:waiting, _}
    assert {:error, _} = Task.await(task)
  end

  test "ordinary provider recovery cannot start an unapproved retry", %{server: pid} do
    owner = self()
    {:ok, _} = Conversation.enqueue("boss", "assigned", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)

    assert :started =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ ->
               send(owner, :invocation)
               {:error, "HTTP 400"}
             end)

    assert_receive :invocation
    settle(pid)
    assert {:ok, messages} = ConversationStore.load("lead")

    assert Enum.any?(messages, fn m ->
             m.role == "system" and String.contains?(m.text, "HTTP 400")
           end)

    refute_receive :unexpected_start
    refute_receive :invocation
  end

  test "replayed reports survive a worker that arrives before the deferred delivery is settled",
       %{server: pid} do
    {:ok, _} = Conversation.enqueue("first", "a", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)

    {:ok, _} =
      Registry.register(
        Brood.Server.AgentRegistry,
        {:inflight_delivery, pid, make_ref()},
        "second"
      )

    assert {:error, :reconcile} =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ -> flunk("too soon") end)

    assert {:ok, [^item]} = ManualTurns.snapshot(pid)
  end

  test "uncertain dispatch revokes the permission for the entire VM", %{server: pid} do
    {:ok, _} = Conversation.enqueue("boss", "pending", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    permission = ManualTurns.release()
    provider = fn _, _ -> flunk("unapproved") end

    assert :uncertain =
             ManualTurns.run(:missing_conversation_for_test, [item], permission, provider)

    assert {:error, :held} = ManualTurns.run(pid, [item], permission, provider)
    assert {:ok, [^item]} = ManualTurns.snapshot(pid)
  end

  test "unreadable metadata prevents committing a pending report", %{server: pid} do
    {:ok, _} = Conversation.enqueue("boss", "waiting", 2, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    File.write!(AgentMetadata.path("lead"), "{")

    assert {:error, :reconcile} =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ ->
               flunk("unapproved")
             end)

    assert {:ok, [^item]} = ManualTurns.snapshot(pid)
  end
end
