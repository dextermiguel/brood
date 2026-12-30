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
      Application.delete_env(:brood_server, :manual_delivery_fault)
      System.put_env("BROOD_STATE_DIR", old)
      File.rm_rf!(dir)
    end)

    # The suite has already started its application. Exercise installation
    # in separate VMs below. Seed only this test's conversation fixture here.
    File.write!(Path.join(dir, "manual-turns"), "brood-manual-turns:1\n")
    fixture_owner()
    :ok = AgentMetadata.create("lead")
    {:ok, server: boot(), dir: dir}
  end

  defp fixture_owner do
    Application.put_env(
      :brood_server,
      :manual_turns,
      {System.fetch_env!("BROOD_STATE_DIR"), self(), :held}
    )
  end

  defp boot do
    test = self()

    {:ok, pid} =
      Conversation.start_link(
        name: Brood.Server.AgentWorker.conversation_name("lead"),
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
    fixture_owner()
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

  test "commits keep the original entry time and cancel leaves later receipts held", %{
    server: pid
  } do
    owner = self()
    {:ok, _} = Conversation.enqueue("boss", "first", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    [%{at: arrival}] = :sys.get_state(pid).steer_queue

    assert :started =
             ManualTurns.run(pid, [item], ManualTurns.release(), fn _, _ ->
               send(owner, :running)

               receive do
                 :unexpected -> {:ok, "unexpected"}
               end
             end)

    assert_receive :running
    :ok = ManualTurns.pause()
    {:ok, _} = Conversation.enqueue("child", "second", 3, pid)
    {:ok, [held]} = ManualTurns.snapshot(pid)
    assert {:ok, _} = Conversation.cancel(pid)
    assert {:ok, [^held]} = ManualTurns.snapshot(pid)
    assert {:ok, %{messages: [%{at: ^arrival} | _]}} = ConversationStore.load_with_context("lead")
    refute_receive :unexpected_start
  end

  test "replay retains rich peer input and refuses lossy text delivery", %{server: pid} do
    GenServer.stop(pid)
    {:ok, attachment} = Brood.Server.Attachments.store("fixture", "image/png", "lead")

    item = %{
      id: "peer",
      sender: "child",
      lane: "steer",
      text: "see file",
      hops: 3,
      at: "2025-01-02T03:04:05Z",
      attachments: [attachment],
      mention_context: "extra"
    }

    :ok = ConversationStore.append_inbox(item, "lead")
    pid = boot()
    {:ok, [report]} = ManualTurns.snapshot(pid)
    assert report.attachments == [attachment]
    assert report.mention_context == "extra"

    assert {:error, :reconcile} =
             ManualTurns.run(pid, [report], ManualTurns.release(), fn _, _ ->
               flunk("lossy delivery")
             end)

    assert {:ok, [^item]} = ConversationStore.strict_pending("lead")
    refute_receive :unexpected_start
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

    task =
      Task.async(fn -> ManualTurns.inference(controller, ref, make_ref()).([], fn -> [] end) end)

    assert_receive {:waiting, _}
    assert {:error, _} = Task.await(task)
  end

  test "unexpected callback results leave a durable error without retrying", %{server: pid} do
    owner = self()

    for {result, n} <-
          Enum.with_index(
            [
              :ok,
              {:error, {:http, 500}},
              {:ok, :done},
              {:ok, <<255>>},
              {:ok, "   "},
              {:ok, %{text: "\t"}},
              :raise_error,
              {:error, %{secret: "private detail"}}
            ],
            1
          ) do
      {:ok, _} = Conversation.enqueue("boss", "work", 4, pid)
      {:ok, [work]} = ManualTurns.snapshot(pid)

      assert :started =
               ManualTurns.run(pid, [work], ManualTurns.release(), fn _, _ ->
                 send(owner, :entered)
                 if result == :raise_error, do: raise("private detail"), else: result
               end)

      assert_receive :entered
      settle(pid)
      assert Process.alive?(pid)
      {:ok, messages} = ConversationStore.load("lead")
      errors = Enum.filter(messages, &(&1.role == "system"))
      assert length(errors) == n
      assert String.contains?(List.last(errors).text, "reconcile")
      refute String.contains?(List.last(errors).text, "private detail")
      refute_receive :entered
    end

    refute_receive :unexpected_start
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

  test "failed asynchronous receipt freezes new starts even after receiver replacement", %{
    server: pid
  } do
    owner = self()
    {:ok, _} = Conversation.enqueue("boss", "first", 4, pid)
    {:ok, [work]} = ManualTurns.snapshot(pid)
    permission = ManualTurns.release()

    assert :started =
             ManualTurns.run(pid, [work], permission, fn _, _ ->
               send(owner, {:active, self()})

               receive do
                 :settle -> {:ok, "finished"}
               end
             end)

    assert_receive {:active, task}
    {:ok, _} = Conversation.enqueue("child", "saved", 2, pid)
    {:ok, [saved]} = ManualTurns.snapshot(pid)
    path = AgentMetadata.path("lead")
    old = File.read!(path)
    File.write!(path, "{")
    assert {:ok, :accepted} = Conversation.deliver("other", "unsaved", 3, pid)
    assert_receive {:manual_delivery_failed, "lead", "other", "unsaved", 3, []}, 1000
    File.write!(path, old)
    send(task, :settle)
    settle(pid)
    GenServer.stop(pid)
    replacement = boot()
    assert {:ok, [^saved]} = ManualTurns.snapshot(replacement)
    assert ManualTurns.held?()

    assert {:error, :held} =
             ManualTurns.run(replacement, [saved], permission, fn _, _ ->
               flunk("lost receipt")
             end)

    assert_raise ArgumentError, fn -> ManualTurns.release() end
    refute_receive :unexpected_start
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

  test "overload refuses the report and remains held after receiver replacement", %{server: pid} do
    name = Brood.Server.AgentWorker.conversation_name("lead")
    {:ok, _} = Conversation.enqueue("first", "a", 4, pid)
    {:ok, [item]} = ManualTurns.snapshot(pid)
    permission = ManualTurns.release()
    :ok = :sys.suspend(pid)
    for _ <- 1..1100, do: send(pid, :fill)

    for target <- [name, pid] do
      assert {:error, :overloaded} =
               Conversation.deliver("second", "b", 4, target, return_retry_pid: true)

      assert_receive {:manual_delivery_failed, ^target, "second", "b", 4, []}
    end

    Process.unlink(pid)
    down = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^down, :process, ^pid, _}, 1000
    new = boot()
    assert {:ok, [^item]} = ManualTurns.snapshot(new)

    assert {:error, :held} =
             ManualTurns.run(new, [item], permission, fn _, _ -> flunk("missing report") end)

    assert_raise ArgumentError, fn -> ManualTurns.release() end
    refute_receive :unexpected_start
  end

  test "absent recipient faults the instance before reporting failure", %{server: pid} do
    ManualTurns.release()
    GenServer.stop(pid)
    assert {:error, :absent} = Conversation.deliver("child", "late", 3, pid)
    assert ManualTurns.held?()
    assert_receive {:manual_delivery_failed, ^pid, "child", "late", 3, []}
  end

  test "a dedicated VM boots and reopens held without daemon services", %{dir: dir} do
    path = Path.join(dir, "dedicated")
    File.mkdir!(path)

    script = ~S"""
    alias Brood.Server.{Agents,AgentWorker,ManualTurns}
    :ok=Application.load(:brood_server)
    Application.put_env(:brood_server,:curator,false)
    Application.put_env(:brood_server,:default_inference,:forbidden)
    if System.fetch_env!("TEST_PHASE") == "late" do
      {:ok, _} = Brood.Server.Supervisor.start_link([])
      try do
        ManualTurns.install!(:new)
        System.halt(1)
      rescue
        ArgumentError ->
          false = File.exists?(Path.join(System.fetch_env!("BROOD_STATE_DIR"),"manual-turns"))
          System.halt(0)
      end
    end
    mode = if System.fetch_env!("TEST_PHASE") == "first", do: :new, else: :recover
    :ok = ManualTurns.install!(mode)
    true = ManualTurns.held?()
    {:ok,_}=Application.ensure_all_started(:brood_server)
    running = Supervisor.which_children(Brood.Server.Supervisor) |> Enum.map(&elem(&1,0))
    for service <- [Brood.Server.Gateway.Supervisor,Brood.Server.UpdateCheck,
                    Brood.Server.MCP.Supervisor,Brood.Server.Channels.Supervisor,
                    Brood.Server.Mesh.Supervisor,Brood.Server.Extensions.Supervisor] do
      false = service in running
    end
    false=File.exists?(Path.join(System.fetch_env!("BROOD_STATE_DIR"),"runtime.json"))
    id_file=Path.join(System.fetch_env!("BROOD_STATE_DIR"),"test-child")
    child = if mode == :new do
      {:ok,parent}=Agents.create(project_root: System.fetch_env!("BROOD_PROJECT_ROOT"))
      {:ok,id}=Agents.spawn(parent.id,"pending")
      File.write!(id_file,id)
      ManualTurns.release()
      id
    else
      id = File.read!(id_file)
      _ = Agents.context(id)
      id
    end
    worker = AgentWorker.conversation_pid(child)
    {:ok,[%{text: "pending"}=request]}=ManualTurns.snapshot(worker)
    {:error,:held}=ManualTurns.run(worker,[request],make_ref(),fn _,_->raise "unexpected" end)
    if mode == :new do
      parent=request.sender
      {:ok,_}=Agents.snapshot(parent)
      _=Agents.context(parent)
      lead=AgentWorker.conversation_pid(parent)
      {:ok,_}=Brood.Server.Conversation.enqueue("first", "saved", 4, lead)
      {:ok,[old]}=ManualTurns.snapshot(lead)
      permission=ManualTurns.release()
      :ok=:sys.suspend(lead)
      for _ <- 1..1100, do: send(lead,:fill)
      token=make_ref()
      GenServer.cast(Agents,{:relay_last_message,child,"unsaved",token})
      GenServer.cast(Agents,{:child_settled,child,token})
      receive do
        {:manual_delivery_failed,_,^child,"unsaved",_,[]} -> :ok
      after
        1500 -> raise "missing failure notice"
      end
      :ok=:sys.resume(lead)
      _=:sys.get_state(Agents)
      true=ManualTurns.held?()
      {:error,:held}=ManualTurns.run(lead,[old],permission,fn _,_->raise "unexpected" end)
      {:ok,[^old]}=ManualTurns.snapshot(lead)
    end
    System.halt(0)
    """

    ebin = Application.app_dir(:brood_server) |> Path.dirname() |> Path.join("*/ebin")

    for phase <- ["late", "first", "restart"] do
      {_, status} =
        System.cmd("elixir", ["--erl", "+S 2:2", "-pa", ebin, "-e", script],
          env: [{"BROOD_STATE_DIR", path}, {"TEST_PHASE", phase}, {"BROOD_PROJECT_ROOT", dir}],
          stderr_to_stdout: true
        )

      assert status == 0, "isolated boot failed during #{phase}"
    end
  end

  test "a committed batch can be reconsidered after a confirmed nonstart", %{
    server: pid,
    dir: dir
  } do
    owner = self()
    GenServer.stop(pid)
    arrival = "2025-01-02T03:04:05.000000Z"

    for {id, text, hops} <- [{"first", "A", 4}, {"second", "B", 3}] do
      :ok =
        ConversationStore.append_inbox(
          %{id: id, sender: id, text: text, hops: hops, lane: "steer", at: arrival},
          "lead"
        )
    end

    Application.delete_env(:brood_server, :manual_turns)
    :ok = fixture_owner()
    pid = boot()
    {:ok, [a, b] = reports} = ManualTurns.snapshot(pid)
    initial = Path.join(dir, "initial")

    File.write!(initial, :erlang.term_to_binary({"lead", "revision-1", reports}), [
      :exclusive,
      :sync
    ])

    ref = make_ref()
    :prepared = GenServer.call(pid, {:manual_run, reports, ManualTurns.release(), ref})
    assert_receive {:manual_ready, ^ref, task}, 1000
    # The controller never supplied an operation. The task cannot have run it.
    m = Process.monitor(task)
    Process.exit(task, :kill)
    assert_receive {:DOWN, ^m, :process, ^task, _}
    :ok = ManualTurns.pause()
    settle(pid)
    GenServer.stop(pid)
    Application.delete_env(:brood_server, :manual_turns)
    :ok = fixture_owner()
    replacement = boot()
    assert ManualTurns.held?()
    assert {:ok, []} = ManualTurns.snapshot(replacement)
    assert {:ok, []} = ConversationStore.strict_pending("lead")
    assert {"lead", "revision-1", ^reports} = :erlang.binary_to_term(File.read!(initial), [:safe])
    # Multiple commits share a timestamp. Recover by line position, even
    # when the records fall on opposite sides of a read boundary.
    events =
      ConversationStore.path("lead")
      |> File.stream!()
      |> Enum.map(&Jason.decode!/1)

    assert [%{"at" => at}, %{"at" => at}] = Enum.filter(events, &Map.has_key?(&1, "inbox_id"))
    assert at == arrival
    assert List.last(events)["inbox_id"] == nil
    texts = Enum.map(reports, &Brood.Server.Conversation.Inbox.to_message(&1).text)

    assert for(
             %{"event" => "message", "inbox_id" => id, "text" => text} <- events,
             do: {id, text}
           ) ==
             Enum.zip([a.id, b.id], texts)

    instruction = "lead revision-1 attempt-2 after attempt-1, receipts " <> a.id <> " " <> b.id
    File.write!(Path.join(dir, "attempt-2"), instruction, [:exclusive, :sync])
    # Ignore the enqueue reply. Reconcile from the one durable instruction.
    _ = Conversation.enqueue("reserved-controller", instruction, 3, replacement)

    {:ok, [%{sender: "reserved-controller", text: ^instruction} = item]} =
      ConversationStore.strict_pending("lead")

    [item] = ManualTurns.peers([item])
    assert {:ok, [^item]} = ManualTurns.snapshot(replacement)

    callback = fn messages, _ ->
      visible = for %{role: "user", text: text} <- messages, text in texts, do: text

      if visible == texts do
        send(owner, :unique_operation)
        {:ok, "recovered"}
      else
        {:error, "evidence mismatch"}
      end
    end

    assert {:error, _} = callback.([], nil)
    refute_receive :unique_operation
    permission = ManualTurns.release()
    assert :started = ManualTurns.run(replacement, [item], permission, callback)
    assert_receive :unique_operation, 1000
    settle(replacement)
    assert {:error, _} = ManualTurns.run(replacement, [item], permission, callback)
    refute_receive :unique_operation
  end

  test "a dead controller cannot trigger an automatic turn or an in-place takeover", %{
    server: pid
  } do
    GenServer.stop(pid)
    Application.delete_env(:brood_server, :manual_turns)
    Task.async(fn -> fixture_owner() end) |> Task.await()
    worker = boot()
    {:ok, _} = Conversation.enqueue("peer", "still pending", 2, worker)
    assert_raise ArgumentError, fn -> ManualTurns.release() end
    assert_raise ArgumentError, fn -> ManualTurns.install!(:recover) end
    assert {:ok, [%{text: "still pending"}]} = ConversationStore.strict_pending("lead")
    refute_receive :unexpected_start
  end

  test "packaged startup excludes external services only in manual mode" do
    children = fn controller ->
      Brood.Server.Application.services(controller, :prod, false)
      |> Enum.map(&Supervisor.child_spec(&1, []).id)
    end

    standard = children.(nil)
    isolated = children.(self())
    assert Brood.Server.Agents in isolated

    for service <- [
          Brood.Server.Gateway.Supervisor,
          Brood.Server.UpdateCheck,
          Brood.Server.Mesh.Supervisor,
          Brood.Server.MCP.Supervisor,
          Brood.Server.Channels.Supervisor,
          Brood.Server.Extensions.Supervisor
        ] do
      assert service in standard
      refute service in isolated
    end
  end
end
