defmodule Brood.Server.MCP do
  @moduledoc """
  REPL-facing facade over configured Model Context Protocol servers.

  MCP tools are not provider tools. Agents reach them from the REPL (Brood.mcp/0, Brood.mcp/3),
  the system prompt carries only a bounded name registry, and tool schemas
  are fetched on demand. Servers are configured in
  $BROOD_STATE_DIR/mcp.json and shared across all agents.
  """

  alias Brood.Server.{Attachments, Paths, WorktreeLock}
  alias Brood.Server.MCP.Client

  @registry Brood.Server.MCP.ClientRegistry

  @doc "Status of every configured server: id, status, tool_count, error."
  def status do
    clients()
    |> Enum.map(fn {server_id, pid} -> safe_status(server_id, pid) end)
    |> Enum.sort_by(& &1.id)
  end

  @doc "Tool definitions (name, description, input_schema) for one server."
  def tools(server_id) when is_binary(server_id) do
    with {:ok, pid} <- resolve(server_id), do: {:ok, safe_list_tools(pid)}
  end

  @doc "Calls one tool and renders its content to a string result."
  def call(server_id, tool_name, arguments \\ %{})
      when is_binary(server_id) and is_binary(tool_name) and is_map(arguments) do
    WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
      with {:ok, pid} <- resolve(server_id),
           {:ok, result} <- Client.call_tool(pid, tool_name, arguments) do
        caption = "Image from MCP tool #{server_id}/#{tool_name}"

        if result["isError"] == true,
          do: {:error, render_result(result, caption)},
          else: {:ok, render_result(result, caption)}
      end
    end)
  catch
    :exit, reason -> {:error, "MCP tool call failed: #{inspect(reason)}"}
  end

  @doc "Bounded server/tool-name listing for the system prompt registry."
  def registry do
    Enum.map(status(), fn server ->
      tools =
        case tools(server.id) do
          {:ok, tools} -> Enum.map(tools, & &1.name)
          _ -> []
        end

      %{id: server.id, status: server.status, tools: tools}
    end)
  end

  defp clients do
    Registry.select(@registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2"}}]}])
  end

  defp resolve(server_id) do
    case Registry.lookup(@registry, server_id) do
      [{pid, _}] -> {:ok, pid}
      [] -> {:error, "MCP server #{inspect(server_id)} is not connected"}
    end
  end

  defp safe_list_tools(pid) do
    Client.list_tools(pid)
  catch
    :exit, _reason -> []
  end

  defp safe_status(server_id, pid) do
    Client.status(pid)
  catch
    :exit, reason ->
      %{
        id: server_id,
        status: "error",
        tool_count: 0,
        error: "MCP client unavailable: #{inspect(reason)}"
      }
  end

  # MCP image blocks (screenshots from browser or simulator servers) must
  # reach the model as vision, not as a JSON-encoded base64 wall inside a
  # text tool result. When the call originates from an agent's REPL, each
  # image is stored durably and steered onto the agent's own conversation -
  # the same path as Brood.see/2 - so the next inference turn carries a real
  # image block, while the rendered result keeps a short placeholder. Outside
  # an agent context, or on any storage/steer failure, the image renders as a
  # placeholder instead of raw base64. `opts` exist for tests: :whoami,
  # :steer, and :base (attachments dir).
  @doc "Renders a tool result to text, delivering image blocks as vision."
  def render_result(result, caption \\ "Image from an MCP tool", opts \\ [])

  def render_result(%{"content" => content}, caption, opts) when is_list(content) do
    content
    |> Enum.map(&deliver_image(&1, caption, opts))
    |> Enum.map(&render_content/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
    |> case do
      "" -> Jason.encode!(%{"content" => content})
      text -> text
    end
  end

  def render_result(result, _caption, _opts), do: Jason.encode!(result)

  defp deliver_image(
         %{"type" => "image", "data" => data, "mimeType" => mime} = block,
         caption,
         opts
       )
       when is_binary(data) and is_binary(mime) do
    whoami = Keyword.get(opts, :whoami, &Brood.whoami/0)
    steer = Keyword.get(opts, :steer, &Brood.Server.Agents.steer/3)

    with agent_id when is_binary(agent_id) <- whoami.(),
         {:ok, binary} <- Base.decode64(data),
         true <-
           Attachments.image?(mime) and byte_size(binary) <= Attachments.max_intake_bytes(),
         {:ok, stored} <-
           Attachments.store(binary, mime, agent_id, Keyword.get(opts, :base)),
         {:ok, _} <- steer.(agent_id, caption, [Map.take(stored, [:path, :media_type, :sha256])]) do
      %{
        "type" => "text",
        "text" =>
          "[#{mime} image (#{byte_size(binary)} bytes, sha256 #{String.slice(stored.sha256, 0, 12)}…) " <>
            "delivered to your next turn as a vision attachment]"
      }
    else
      _ ->
        %{"type" => "text", "text" => "[#{mime} image content omitted (#{describe_size(block)})]"}
    end
  end

  defp deliver_image(block, _caption, _opts), do: block

  defp describe_size(%{"data" => data}) when is_binary(data),
    do: "#{byte_size(data)} base64 chars"

  defp describe_size(_block), do: "no data"

  defp render_content(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp render_content(content) when is_map(content), do: Jason.encode!(content)
  defp render_content(content), do: inspect(content)
end
