## MCP

Connected MCP servers are listed below. Inspect schemas with `Brood.mcp/0` and call tools via `Brood.mcp(server_id, tool_name, args_map)` (`{:ok, text}` | `{:error, reason}`). After editing `Path.join(state_dir, "mcp.json")`, call `Brood.mcp_reload/0`. Collect API keys with `Brood.ask_secret/1` and reference them as `${NAME}`; `Brood.secrets/0` lists names only.
