defmodule Brood.Server.AttachmentIntakeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    Agents,
    Anthropic,
    AgentRepl,
    Attachments,
    Conversation,
    ConversationStore,
    Dispatch
  }

  # A 1x1 transparent PNG.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-attach-intake-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("ANTHROPIC_API_KEY", "test-api-key")

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_anthropic,
        do: System.put_env("ANTHROPIC_API_KEY", previous_anthropic),
        else: System.delete_env("ANTHROPIC_API_KEY")

      File.rm_rf(state_dir)
    end)

    %{state: state_dir}
  end

  test "conversation.attach stores an uploaded png and answers metadata", %{state: state} do
    assert %{path: path, media_type: "image/png", sha256: sha256, bytes: bytes} =
             Dispatch.handle(%{
               "id" => "attach-1",
               "method" => "conversation.attach",
               "params" => %{
                 "agent_id" => "upload-agent",
                 "name" => "shot.png",
                 "data" => Base.encode64(@png)
               }
             })

    assert bytes == byte_size(@png)
    assert sha256 == :crypto.hash(:sha256, @png) |> Base.encode16(case: :lower)
    assert path == Path.join([state, "attachments", "upload-agent", sha256 <> ".png"])
    assert File.read!(path) == @png
  end

  test "conversation.attach rejects oversize uploads before decoding" do
    # Just over the cap, expressed as base64 length: never materialize the
    # decoded bytes server-side.
    oversize = :binary.copy("A", div((Attachments.max_intake_bytes() + 1024) * 4, 3))

    assert %{error: error} =
             Dispatch.handle(%{
               "id" => "attach-2",
               "method" => "conversation.attach",
               "params" => %{
                 "agent_id" => "upload-agent",
                 "name" => "huge.png",
                 "data" => oversize
               }
             })

    assert error =~ "huge.png"
    assert error =~ "not accepted"
  end

  test "conversation.attach rejects non-image bytes and bad base64" do
    assert %{error: error} =
             Dispatch.handle(%{
               "id" => "attach-3",
               "method" => "conversation.attach",
               "params" => %{
                 "agent_id" => "upload-agent",
                 "name" => "notes.txt",
                 "data" => Base.encode64("plain text, not an image")
               }
             })

    assert error =~ "notes.txt"
    assert error =~ "not a supported image"

    assert %{error: bad} =
             Dispatch.handle(%{
               "id" => "attach-4",
               "method" => "conversation.attach",
               "params" => %{
                 "agent_id" => "upload-agent",
                 "name" => "x.png",
                 "data" => "%%%not-base64%%%"
               }
             })

    assert bad =~ "not valid base64"
  end

  test "submit with attachments records them on the queued user message across restart" do
    agent_id = "attach-submit-agent"
    {:ok, attachment} = Attachments.store(@png, "image/png", agent_id)
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conv} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    assert {:ok, _} = Conversation.submit("first turn", conv)
    assert_receive {:inference_started, _task, _messages}

    # Queued behind the running turn: attachments must ride the journaled item.
    assert {:ok, %{queue_count: 1}} =
             Conversation.submit("look at this", conv, attachments: [attachment])

    :ok = GenServer.stop(conv)

    # Replay must restore the queued attachment metadata.
    assert {:ok, %{inbox: [item]}} = ConversationStore.load_with_context(agent_id)
    assert item.text == "look at this"
    assert item.attachments == [attachment]

    # Restart restores the queued attachment and must not infer on its own.
    {:ok, restored} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    snap = Conversation.snapshot(restored)
    assert snap.queue_count == 1
    refute_receive {:inference_started, _task, _messages}, 300

    send(restored, :resume_inbox)
    assert_receive {:inference_started, task, messages}
    assert %{role: "user", text: "look at this", attachments: [^attachment]} = List.last(messages)
    send(task, {:finish, "seen"})
    :ok = GenServer.stop(restored)

    assert {:ok, stored} = ConversationStore.load(agent_id)

    assert %{role: "user", text: "look at this", attachments: [^attachment]} =
             Enum.find(stored, &(&1[:text] == "look at this"))
  end

  test "an idle submit with attachments lands them on the inference messages" do
    agent_id = "attach-idle-agent"
    {:ok, attachment} = Attachments.store(@png, "image/png", agent_id)
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conv} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    assert {:ok, _} = Conversation.submit("see image", conv, attachments: [attachment])
    assert_receive {:inference_started, task, messages}
    assert %{role: "user", text: "see image", attachments: [^attachment]} = List.last(messages)
    send(task, {:finish, "done"})
    :ok = GenServer.stop(conv)
  end

  test "a replayed submitted attachment reaches the anthropic request as an image block" do
    agent_id = "attach-encode-agent"
    {:ok, attachment} = Attachments.store(@png, "image/png", agent_id)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "what is this?", attachments: [attachment]},
        agent_id
      )

    {:ok, messages} = ConversationStore.load(agent_id)
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "test"
             )

    assert_receive {:request, request}
    assert [%{"role" => "user", "content" => content}] = request[:json][:messages]

    assert [
             %{"type" => "text", "text" => "what is this?"},
             %{
               "type" => "image",
               "source" => %{"type" => "base64", "media_type" => "image/png", "data" => data}
             }
           ] = content

    assert Base.decode64!(data) == @png
  end

  test "conversation.send with attachments still works for channel-owned agents" do
    {:ok, agent} = Agents.create(channel_owner: "telegram")
    on_exit(fn -> Agents.delete(agent.id) end)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "send-chan-attach",
               "method" => "conversation.send",
               "params" => %{
                 "agent_id" => agent.id,
                 "text" => "hi",
                 "attachments" => [
                   %{"path" => "/tmp/x.png", "media_type" => "image/png", "sha256" => "x"}
                 ]
               }
             })

    assert Enum.any?(conversation.messages, &(&1.role == "user" and &1.text == "hi"))
  end

  defp text_sse do
    ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":2},"delta":{"stop_reason":"end_turn"}}\n\n)
  end
end
