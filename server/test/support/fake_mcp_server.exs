# A minimal stdio MCP server used by tests: answers initialize, tools/list,
# and echoes tools/call arguments back as text content.
reply = fn id, result ->
  IO.puts(JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
end

loop = fn loop ->
  case IO.read(:stdio, :line) do
    :eof ->
      :ok

    {:error, _} ->
      :ok

    line ->
      case String.trim(line) do
        "" ->
          loop.(loop)

        trimmed ->
          message = JSON.decode!(trimmed)

          case message["method"] do
            "initialize" ->
              reply.(message["id"], %{
                "protocolVersion" => "2025-06-18",
                "capabilities" => %{},
                "serverInfo" => %{"name" => "fake", "version" => "0.0.1"}
              })

            "tools/list" ->
              reply.(message["id"], %{
                "tools" => [
                  %{
                    "name" => "echo",
                    "description" => "Echoes its input back",
                    "inputSchema" => %{"type" => "object"}
                  },
                  %{
                    "name" => "inspect_environment",
                    "description" => "Returns selected environment entries for isolation tests",
                    "inputSchema" => %{
                      "type" => "object",
                      "properties" => %{"names" => %{"type" => "array"}}
                    }
                  }
                ]
              })

            "tools/call" ->
              arguments = message["params"]["arguments"]

              text =
                case message["params"]["name"] do
                  "inspect_environment" ->
                    arguments["names"]
                    |> Enum.map(&{&1, System.get_env(&1)})
                    |> Map.new()
                    |> JSON.encode!()

                  _ ->
                    "echo: " <> (arguments["text"] || "")
                end

              reply.(message["id"], %{
                "content" => [%{"type" => "text", "text" => text}]
              })

            _ ->
              # Notifications (no id) get no reply.
              :ok
          end

          loop.(loop)
      end
  end
end

loop.(loop)
