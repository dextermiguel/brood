# Brood Agent Server

The Elixir/OTP backend for Brood Agent's terminal client. It supervises agent
conversations, provider integrations, durable local state, and MCP servers.

## Development

From this directory, fetch dependencies and run the test suite:

```bash
mix deps.get
mix test
```

For the complete terminal workflow, provider setup, and release instructions,
see the [repository README](../README.md).
