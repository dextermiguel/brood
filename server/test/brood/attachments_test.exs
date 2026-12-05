defmodule Brood.Server.AttachmentsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    AgentRepl,
    Anthropic,
    Attachments,
    ClaudeCode,
    ContextTokens,
    ConversationStore,
    OpenAI
  }

  # A 1x1 transparent PNG.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("OPENAI_API_KEY")
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")

    state =
      Path.join(System.tmp_dir!(), "brood-attachments-#{System.unique_integer([:positive])}")

    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("OPENAI_API_KEY", "test-api-key")
    System.put_env("ANTHROPIC_API_KEY", "test-api-key")

    on_exit(fn ->
      Enum.each(
        [
          {"BROOD_STATE_DIR", previous_state},
          {"OPENAI_API_KEY", previous_key},
          {"ANTHROPIC_API_KEY", previous_anthropic}
        ],
        fn
          {"BROOD_STATE_DIR", nil} ->
            System.put_env(
              "BROOD_STATE_DIR",
              Application.fetch_env!(:brood_server, :test_state_dir)
            )

          {key, nil} ->
            System.delete_env(key)

          {key, value} ->
            System.put_env(key, value)
        end
      )

      File.rm_rf(state)
    end)

    %{state: state}
  end

  test "store content-addresses bytes under the agent attachments dir", %{state: state} do
    assert {:ok, %{path: path, media_type: "image/png", sha256: sha256} = attachment} =
             Attachments.store(@png, "image/png", "agent-a")

    assert sha256 == :crypto.hash(:sha256, @png) |> Base.encode16(case: :lower)
    assert path == Path.join([state, "attachments", "agent-a", sha256 <> ".png"])
    assert File.read!(path) == @png

    # Re-storing identical bytes is idempotent.
    assert {:ok, ^attachment} = Attachments.store(@png, "image/png", "agent-a")
    assert {:ok, "data:image/png;base64," <> encoded} = Attachments.data_url(attachment)
    assert Base.decode64!(encoded) == @png
  end

  test "message attachments round-trip through the durable transcript" do
    agent_id = "attach-roundtrip"
    {:ok, attachment} = Attachments.store(@png, "image/png", agent_id)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "look at this", attachments: [attachment]},
        agent_id
      )

    :ok = ConversationStore.append_message(%{role: "assistant", text: "seen"}, agent_id)

    assert {:ok,
            [
              %{role: "user", text: "look at this", attachments: [restored]},
              %{role: "assistant", text: "seen"} = plain
            ]} = ConversationStore.load(agent_id)

    assert restored == attachment
    refute Map.has_key?(plain, :attachments)

    context = ConversationStore.load_with_context(agent_id) |> elem(1)
    assert [%{attachments: [^restored]} | _] = context.messages
  end

  test "durable inbox entries carry attachment metadata across replay" do
    agent_id = "attach-inbox"
    {:ok, attachment} = Attachments.store(@png, "image/png", agent_id)

    :ok =
      ConversationStore.append_inbox(
        %{id: "inbox-1", sender: "user", text: "photo", hops: 8, attachments: [attachment]},
        agent_id
      )

    assert {:ok, %{inbox: [item]}} = ConversationStore.load_with_context(agent_id)
    assert item.id == "inbox-1"
    assert item.attachments == [attachment]
  end

  test "responses providers hydrate attachments into input_image parts" do
    {:ok, attachment} = Attachments.store(@png, "image/png", "agent-openai")
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "what is in this image?", attachments: [attachment]}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "test"
             )

    assert_receive {:request, request}
    assert [%{type: "message", role: "user", content: content} = item] = request[:json][:input]
    refute Map.has_key?(item, :attachments)

    assert [
             %{type: "input_text", text: "what is in this image?"},
             %{type: "input_image", image_url: "data:image/png;base64," <> encoded}
           ] = content

    assert Base.decode64!(encoded) == @png
  end

  test "responses providers skip missing attachment files but keep the text" do
    {:ok, attachment} = Attachments.store(@png, "image/png", "agent-missing")
    File.rm!(attachment.path)
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenAI.complete(
               [%{role: "user", text: "still works", attachments: [attachment]}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "test"
             )

    assert_receive {:request, request}
    assert [%{content: [%{type: "input_text", text: "still works"}]}] = request[:json][:input]
  end

  test "anthropic hydrates attachments into base64 image blocks" do
    {:ok, attachment} = Attachments.store(@png, "image/png", "agent-anthropic")
    {:ok, missing} = Attachments.store(@png, "image/jpeg", "agent-anthropic-missing")
    File.rm!(missing.path)
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [
                 %{role: "user", text: "see attached", attachments: [attachment, missing]}
               ],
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
             %{"type" => "text", "text" => "see attached"},
             %{
               "type" => "image",
               "source" => %{
                 "type" => "base64",
                 "media_type" => "image/png",
                 "data" => data
               }
             }
           ] = content

    assert Base.decode64!(data) == @png
  end

  test "claude_code hydrates image attachments as stream-json content blocks" do
    {:ok, attachment} = Attachments.store(@png, "image/png", "agent-cc")
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:task, File.read!(invocation.stdin)})
      send(parent, {:args, invocation.args})

      consume.(
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "success",
          "is_error" => false,
          "session_id" => "session-1",
          "result" => "done",
          "usage" => %{"iterations" => [%{"input_tokens" => 4}]}
        }) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "done"}} =
             ClaudeCode.complete(
               [%{role: "user", text: "describe the image", attachments: [attachment]}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               claude_executable: "/fake/claude",
               brood_executable: "/fake/brood",
               agent_id: "agent-cc",
               model: "sonnet",
               role: "agent",
               run: runner,
               instructions: "test"
             )

    assert_receive {:task, task}
    assert_receive {:args, args}

    # The prompt travels as one stream-json user message with a native base64
    # image block: vision without granting the CLI any filesystem tools.
    assert "--input-format" in args

    assert %{"type" => "user", "message" => %{"content" => [text_block, image_block]}} =
             Jason.decode!(task)

    assert text_block["text"] =~ "describe the image"
    assert text_block["text"] =~ "[attached image: #{attachment.path}]"
    assert image_block["source"]["media_type"] == "image/png"
    assert Base.decode64!(image_block["source"]["data"]) == @png
  end

  test "compaction charges a fixed token estimate per image attachment" do
    message = %{role: "user", text: String.duplicate("a", 400)}
    base = ContextTokens.estimate([message])

    with_images =
      ContextTokens.estimate([
        Map.put(message, :attachments, [
          %{path: "/tmp/a.png", media_type: "image/png", sha256: "x"},
          %{path: "/tmp/b.png", media_type: "image/png", sha256: "y"}
        ])
      ])

    assert with_images == base + 2 * Attachments.image_token_estimate()
    assert Attachments.image_token_estimate() == 1_600
  end

  test "wire_encode downscales and JPEG-compresses oversized PNG images and caches the wire file" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "brood-wire-encode-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    large_png = Path.join(tmp_dir, "huge.png")
    tool = System.find_executable("magick") || System.find_executable("convert")

    if tool do
      {_, 0} = System.cmd(tool, ["-size", "2400x1600", "plasma:fractal", large_png])
      orig_size = File.stat!(large_png).size
      assert orig_size > 100_000

      att = %{path: large_png, media_type: "image/png", sha256: "fake"}
      assert {:ok, encoded} = Attachments.wire_encode(att, threshold_bytes: 50_000)
      assert encoded.media_type == "image/jpeg"
      assert encoded.bytes < orig_size
      assert File.regular?(large_png <> ".wire.jpg")

      # Small images below threshold pass through untouched.
      assert {:ok, passthrough} = Attachments.wire_encode(att, threshold_bytes: orig_size + 1)
      assert passthrough.media_type == "image/png"
      assert passthrough.bytes == orig_size
    end
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"gpt-5.2","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
  end

  defp text_sse do
    ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":2},"delta":{"stop_reason":"end_turn"}}\n\n)
  end
end
