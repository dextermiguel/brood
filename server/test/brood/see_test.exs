defmodule Brood.SeeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Anthropic, Attachments, Conversation, ConversationStore}

  # A 1x1 transparent PNG.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")

    state = Path.join(System.tmp_dir!(), "brood-see-#{System.unique_integer([:positive])}")
    workdir = Path.join(state, "incoming")
    File.mkdir_p!(workdir)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("ANTHROPIC_API_KEY", "test-api-key")
    previous_agent = Process.get(:brood_agent_id)

    on_exit(fn ->
      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_anthropic,
        do: System.put_env("ANTHROPIC_API_KEY", previous_anthropic),
        else: System.delete_env("ANTHROPIC_API_KEY")

      File.rm_rf(state)
    end)

    Process.put(:brood_agent_id, previous_agent)
    %{state: state, workdir: workdir}
  end

  defp write_image!(workdir, name, bytes) do
    path = Path.join(workdir, name)
    File.write!(path, bytes)
    path
  end

  test "intake detects media type from magic bytes and stores content-addressed",
       %{workdir: workdir} do
    source = write_image!(workdir, "shot.dat", @png)

    assert {:ok, %{path: stored, media_type: "image/png", sha256: sha256, bytes: bytes}} =
             Attachments.intake(source, "see-agent")

    assert bytes == byte_size(@png)
    assert sha256 == :crypto.hash(:sha256, @png) |> Base.encode16(case: :lower)
    assert String.ends_with?(stored, ".png")
    assert File.read!(stored) == @png

    jpeg = write_image!(workdir, "shot.jpg", <<0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3>>)
    assert {:ok, %{media_type: "image/jpeg"}} = Attachments.intake(jpeg, "see-agent")

    webp = write_image!(workdir, "shot.webp", "RIFF" <> <<12::32>> <> "WEBP" <> "data")
    assert {:ok, %{media_type: "image/webp"}} = Attachments.intake(webp, "see-agent")

    gif = write_image!(workdir, "shot.gif", "GIF89a" <> <<0, 1, 2>>)
    assert {:ok, %{media_type: "image/gif"}} = Attachments.intake(gif, "see-agent")
  end

  test "see rejects non-images, oversize files, and missing paths", %{workdir: workdir} do
    Process.put(:brood_agent_id, "see-agent")

    text = write_image!(workdir, "notes.txt", "just text, no image magic")
    assert {:error, reason} = Brood.see(text)
    assert reason =~ "not a supported image"

    # An oversize file is rejected from stat alone; a sparse file keeps the
    # test cheap while presenting a size over the cap.
    huge = Path.join(workdir, "huge.png")
    {:ok, device} = File.open(huge, [:write, :raw])
    :ok = :file.pwrite(device, Attachments.max_intake_bytes(), <<0>>)
    :ok = File.close(device)
    assert {:error, reason} = Brood.see(huge)
    assert reason =~ "bytes"

    refute File.exists?(
             Path.join([System.get_env("BROOD_STATE_DIR"), "attachments", "see-agent"])
           )

    assert {:error, reason} = Brood.see(Path.join(workdir, "missing.png"))
    assert reason =~ "cannot read"

    Process.delete(:brood_agent_id)
    real = write_image!(workdir, "real.png", @png)
    assert {:error, :no_agent} = Brood.see(real)
  end

  test "intake + steer lands attachment metadata on the queued user message and transcript",
       %{workdir: workdir} do
    agent_id = "see-steer-agent"
    source = write_image!(workdir, "screen.dat", @png)
    {:ok, stored} = Attachments.intake(source, agent_id)
    attachment = Map.take(stored, [:path, :media_type, :sha256])

    parent = self()

    inference = fn messages ->
      send(parent, {:infer, List.last(messages)})
      {:ok, "seen"}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, store: true, inference: inference)

    assert {:ok, _} =
             Conversation.steer("user", "what is on screen?", 8, conversation,
               attachments: [attachment]
             )

    assert_receive {:infer, %{role: "user", text: "what is on screen?"} = message}, 2_000
    assert Attachments.normalize(Attachments.from_message(message)) == [attachment]
  end

  test "steered disk attachment survives the durable transcript", %{workdir: workdir} do
    agent_id = "see-durable-agent"
    source = write_image!(workdir, "screen.dat", @png)
    {:ok, stored} = Attachments.intake(source, agent_id)
    attachment = Map.take(stored, [:path, :media_type, :sha256])

    inference = fn _messages -> {:ok, "seen"} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, store: true, inference: inference)

    assert {:ok, _} =
             Conversation.steer("user", "look", 8, conversation, attachments: [attachment])

    # Wait for the run to settle so the transcript is written.
    await_idle(conversation)

    assert {:ok, messages} = ConversationStore.load(agent_id)
    user = Enum.find(messages, &(&1[:role] == "user" and &1[:text] =~ "look"))
    assert Attachments.normalize(Attachments.from_message(user)) == [attachment]
  end

  test "a self-served image is not delivered as if the user had typed the caption",
       %{workdir: workdir} do
    agent_id = "see-vision-agent"
    source = write_image!(workdir, "screen.dat", @png)
    {:ok, stored} = Attachments.intake(source, agent_id)
    attachment = Map.take(stored, [:path, :media_type, :sha256])

    parent = self()

    inference = fn messages ->
      send(parent, {:infer, List.last(messages)})
      {:ok, "seen"}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, store: true, inference: inference)

    assert {:ok, _} =
             Conversation.steer("vision", "composed room backdrops", 8, conversation,
               attachments: [attachment]
             )

    assert_receive {:infer, message}, 2_000

    # The role has to stay "user": it is the only role that carries image
    # content to a provider, so anything else would deliver a blind message.
    assert message.role == "user"
    # ...but the row must not read as the user's own words.
    assert String.starts_with?(message.text, "[vision]")
    assert message.text =~ "composed room backdrops"

    # The whole point of the call is the picture. A clause that forgets to
    # attach it would still pass every assertion above.
    assert Attachments.normalize(Attachments.from_message(message)) == [attachment]
  end

  test "a captionless lookup still delivers a readable row with its image",
       %{workdir: workdir} do
    agent_id = "see-blank-caption-agent"
    source = write_image!(workdir, "screen.dat", @png)
    {:ok, stored} = Attachments.intake(source, agent_id)
    attachment = Map.take(stored, [:path, :media_type, :sha256])

    parent = self()
    inference = fn messages -> send(parent, {:infer, List.last(messages)}) && {:ok, "seen"} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, store: true, inference: inference)

    assert {:ok, _} =
             Conversation.steer("vision", "", 8, conversation, attachments: [attachment])

    assert_receive {:infer, message}, 2_000
    assert String.trim(message.text) == "[vision]"
    assert Attachments.normalize(Attachments.from_message(message)) == [attachment]
  end

  test "Brood.see rides the elixir_repl tool result instead of a user message",
       %{workdir: workdir} do
    agent_id = "see-eval-agent"
    Process.put(:brood_agent_id, agent_id)
    source = write_image!(workdir, "sheet.png", @png)
    {:ok, repl} = AgentRepl.start_link(agent_id: agent_id)

    assert {:ok, output} =
             AgentRepl.eval(repl, "Brood.see(#{inspect(source)}, \"room backdrops\")")

    assert output =~ "image/png"

    attachments = AgentRepl.take_attachments(repl)
    assert [%{media_type: "image/png", caption: "room backdrops"}] = attachments

    # A second take is empty: providers consume the stash once.
    assert AgentRepl.take_attachments(repl) == []
  end

  test "anthropic puts Brood.see images on the tool_result, not a user row",
       %{workdir: workdir} do
    agent_id = "see-anthropic-agent"
    Process.put(:brood_agent_id, agent_id)
    source = write_image!(workdir, "sheet.png", @png)
    parent = self()
    code = "Brood.see(#{inspect(source)}, \"the screenshot\")"

    transport = fn request ->
      round = Process.get(:see_round, 0)
      Process.put(:see_round, round + 1)
      send(parent, {:request, request})

      body =
        if round == 0 do
          see_tool_sse(code)
        else
          text_sse()
        end

      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link(agent_id: agent_id)

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "look at this"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "test"
             )

    assert_receive {:request, _first}
    assert_receive {:request, second}

    tool_result =
      second[:json][:messages]
      |> List.last()
      |> Map.get("content")
      |> Enum.find(&(&1["type"] == "tool_result"))

    assert tool_result["tool_use_id"] == "see-tool"

    assert [
             %{"type" => "text", "text" => text},
             %{
               "type" => "image",
               "source" => %{"type" => "base64", "media_type" => "image/png", "data" => data}
             }
           ] = tool_result["content"]

    assert text =~ "[see] the screenshot"
    assert Base.decode64!(data) == @png

    refute Enum.any?(second[:json][:messages], fn msg ->
             is_binary(msg["content"]) == false and
               Enum.any?(List.wrap(msg["content"]), fn
                 %{"type" => "text", "text" => body} -> String.starts_with?(body, "[vision]")
                 _ -> false
               end)
           end)
  end

  defp see_tool_sse(code) do
    input = Jason.encode!(%{code: code, description: "look"})

    ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"see-tool","name":"elixir_repl","input":#{input}}}\n\nevent: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\n)
  end

  defp await_idle(conversation, attempts \\ 50) do
    case Conversation.snapshot(conversation) do
      %{status: "idle"} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(50)
        await_idle(conversation, attempts - 1)

      snap ->
        flunk("conversation never settled: #{inspect(snap)}")
    end
  end

  test "anthropic emits a base64 image block for a disk-intake attachment",
       %{workdir: workdir} do
    source = write_image!(workdir, "screen.dat", @png)
    {:ok, stored} = Attachments.intake(source, "see-encode-agent")
    attachment = Map.take(stored, [:path, :media_type, :sha256])
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "describe", attachments: [attachment]}],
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
             %{"type" => "text", "text" => "describe"},
             %{
               "type" => "image",
               "source" => %{"type" => "base64", "media_type" => "image/png", "data" => data}
             }
           ] = content

    assert Base.decode64!(data) == @png
  end

  defp text_sse do
    ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":2},"delta":{"stop_reason":"end_turn"}}\n\n)
  end
end
