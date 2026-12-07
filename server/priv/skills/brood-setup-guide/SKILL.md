description: Configure Brood providers, LLM hosts, auth, MCP, and channels. Load for any setup, login, or enabling a local model.
# Brood Agent setup guide

Load this skill for any Brood setup — providers, LLM hosts, auth, MCP, or
channels — not only a fresh install. Verify live state with the commands
below. Do not grep the Brood source for a disable flag.

## State directory

All durable state lives in one directory: `$BROOD_STATE_DIR` when set,
otherwise `~/.brood` for packaged releases and `~/.brood-dev` for source
builds. Layout highlights:

- `auth.json` — provider credentials written by `brood login` (0600)
- `mcp.json` — MCP server definitions
- `skills/<name>/SKILL.md` — this shared skills registry
- `templates/` — subagent templates
- `credentials/` — secret files such as `telegram-token`
- `telegram/` — channel config, chat binding, and polling offset
- `agents/`, socket, and logs — runtime state; leave these alone

From an agent REPL, `Brood.Server.Paths.state_dir()` returns the resolved path.

## Providers

Start from live status. `Brood.sh/2` returns `{output, exit_status}`, not
`{:ok, _}`:

```elixir
{out, status} = Brood.sh("brood auth status --json")
status
```

Status names which source won. An unconfigured local provider is absent from
the model catalog — that is not "disabled." A corrupt `auth.json` is
quarantined to `auth.json.invalid` on the next `brood login`.

Then branch. `brood auth status` is the live list; the names below are
examples, not a roster to search in source.

### API key or subscription

`brood login <provider>`, `brood logout <provider>`. At least one provider
must resolve or the terminal refuses to start.

Examples: `anthropic`, `openai`, `openrouter`, `teamorouter`, `fireworks`,
`zai`, `xai`, plus CLI-boundary subscription providers (`claude_code`, `codex`,
`muse_code`, `antigravity`). CLI-boundary providers always sign in on the
daemon's machine via their own vendor CLI (`claude auth login`, `codex login`,
`muse login`, `agy`) — Brood Agent never copies vendor CLI credential files
across hosts or locally.

Resolution precedence (stored credentials are authoritative — a malformed
stored entry does NOT fall through to an env var):

1. `$BROOD_STATE_DIR/auth.json` entry from `brood login <provider>`
   (`{"<provider>": {"type": "api_key", "key": "..."}}` for key providers)
2. Environment variable for that provider (`ANTHROPIC_API_KEY`,
   `OPENAI_API_KEY`, `OPENROUTER_API_KEY`, `TEAMOROUTER_API_KEY`,
   `FIREWORKS_API_KEY`, `ZAI_API_KEY`, `XAI_API_KEY`, `OLLAMA_HOST`,
   `LLAMA_CPP_HOST`)
3. Another tool's login on the daemon's machine (`claude_code`, `codex`,
   `muse_code`, `antigravity` as above)

### Local host (`ollama`, `llamacpp`)

No API key. Point Brood Agent at the host the **daemon** can reach, then
optionally switch this conversation onto it:

```elixir
Brood.configure_provider("llamacpp", "http://127.0.0.1:8081")
Brood.set_model("llamacpp", "Qwen2.5-Coder-14B")
```

`brood login ollama` / `brood login llamacpp` is the same store. Empty host
uses the default (`http://127.0.0.1:11434` / `http://127.0.0.1:8080`). A
published Docker port is often `8081`. A Docker daemon cannot use the host's
loopback; use `http://host.docker.internal:11434` (or the host IP). The
daemon probes before storing; a miss is refused. `configure_provider` does
not change this conversation's model — `set_model/2` does.

### Custom OpenAI-compatible gateway

Not a `brood login` target. Probe and store any slug, then select a model:

```elixir
Brood.configure_provider("vllm", "http://127.0.0.1:8000")
Brood.set_model("vllm", "some-model")
```

Pass `key:` for a gated gateway. Auth status lists the slug once stored.

## MCP servers

For any MCP installation, configuration, update, removal, or diagnosis, load
`mcp-management` and follow its current-research, upstream-CLI, credential,
preservation, reload, and real-call verification procedure. The notes below
only describe Brood Agent's storage format and runtime API.

Config file: `$BROOD_STATE_DIR/mcp.json`, shape:

```json
{"servers": {"my-tool": {"command": "my-tool", "args": ["mcp"],
  "env": {"TOKEN": "${MY_TOKEN}"}, "cwd": null, "timeout_seconds": 30}}}
```

- `env` values (and command/args) support `${VAR}` interpolation from the
  daemon's environment; missing variables fail that server, not the daemon.
- The file is read only at boot. After editing, run `Brood.mcp_reload()`
  from an agent REPL to reconcile without a restart.
- Verify with `Brood.mcp()` — it lists each server's status and tool
  schemas. Call a tool with `Brood.mcp(server, tool, %{...args})`.

## Telegram channel (optional)

Telegram is an official Brood Agent channel served by the daemon through Bot API long
polling; no separate connector or HTTP port is required. Configure channels
through the native API or the terminal Settings page, not by manually editing
adapter files:

- `Brood.channels()` — list non-secret channel status
- `Brood.channel_status("telegram")` — inspect Telegram health/configuration
- `Brood.configure_channel("telegram", %{allowed_user_ids: [123], token_file: "/absolute/secure/path"})`
- `Brood.disable_channel("telegram")`

Global non-secret configuration lives in `$BROOD_STATE_DIR/settings.json` under
the top-level `channels` map. Bot token bytes remain in a separate owner-only
credential file (default `$BROOD_STATE_DIR/credentials/telegram-token`); APIs
return only the credential source, never the token. Multiple positive Telegram
user IDs are supported. Configuration reconciles the supervised channel
immediately, without a daemon restart.

Existing installations using `telegram/config.json` migrate automatically on
daemon startup when no canonical `settings.json` Telegram entry exists. Brood Agent
creates `telegram/config.json.pre-settings-migration` first, preserves the
legacy source, and never overwrites an existing canonical entry or backup.

One Telegram chat targets one active agent; in the chat, `/new` binds a fresh
agent, `/stop` cancels the current response, and `/help` lists commands.

## Orientation

- `/version` in the terminal shows terminal and server versions.
- `/update` downloads and verifies the latest release; the daemon drains
  work, restarts on the new version, and the terminal offers Ctrl+U.
- Install channels: `BROOD_CHANNEL=nightly` (or pin `BROOD_VERSION=...`)
  when re-running the install script.
- Channels (Telegram) are optional siblings of the terminal's Unix-socket
  transport; a broken channel never prevents the CLI daemon from starting.

When troubleshooting, prefer inspecting the real files and running
`brood auth status`, `Brood.mcp()`, and the daemon log in the state
directory over guessing.
