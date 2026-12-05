defmodule Brood.Server.MCPImageDeliveryTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{Attachments, MCP}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  defp tmp_base do
    base = Path.join(System.tmp_dir!(), "mcp-image-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    base
  end

  test "an image block is stored, steered to the agent, and rendered as a placeholder" do
    base = tmp_base()
    parent = self()

    result = %{
      "content" => [
        %{"type" => "text", "text" => "took a screenshot"},
        %{"type" => "image", "data" => Base.encode64(@png), "mimeType" => "image/png"}
      ]
    }

    rendered =
      MCP.render_result(result, "Image from MCP tool browser/screenshot",
        whoami: fn -> "agent-1" end,
        steer: fn agent_id, caption, attachments ->
          send(parent, {:steered, agent_id, caption, attachments})
          {:ok, :steered}
        end,
        base: base
      )

    assert rendered =~ "took a screenshot"
    assert rendered =~ "delivered to your next turn as a vision attachment"
    refute rendered =~ Base.encode64(@png)

    assert_received {:steered, "agent-1", "Image from MCP tool browser/screenshot", [meta]}
    assert meta.media_type == "image/png"
    assert File.read!(meta.path) == @png
    assert {:ok, _} = Attachments.base64(meta)
  end

  test "outside an agent context the image degrades to a placeholder, storing nothing" do
    base = tmp_base()

    rendered =
      MCP.render_result(
        %{
          "content" => [
            %{"type" => "image", "data" => Base.encode64(@png), "mimeType" => "image/png"}
          ]
        },
        "caption",
        whoami: fn -> nil end,
        steer: fn _, _, _ -> flunk("must not steer without an agent") end,
        base: base
      )

    assert rendered =~ "image content omitted"
    refute rendered =~ Base.encode64(@png)
    refute File.exists?(base)
  end

  test "invalid base64 and non-image mime types degrade without steering" do
    base = tmp_base()
    no_steer = fn _, _, _ -> flunk("must not steer") end

    bad =
      MCP.render_result(
        %{
          "content" => [
            %{"type" => "image", "data" => "!!!not-base64!!!", "mimeType" => "image/png"}
          ]
        },
        "caption",
        whoami: fn -> "agent-1" end,
        steer: no_steer,
        base: base
      )

    assert bad =~ "image content omitted"

    audio =
      MCP.render_result(
        %{
          "content" => [
            %{"type" => "image", "data" => Base.encode64(@png), "mimeType" => "audio/wav"}
          ]
        },
        "caption",
        whoami: fn -> "agent-1" end,
        steer: no_steer,
        base: base
      )

    assert audio =~ "image content omitted"
  end

  test "text-only results render unchanged" do
    assert MCP.render_result(%{"content" => [%{"type" => "text", "text" => "plain"}]}) == "plain"
  end
end
