# Brood Agent

You're in the Brood Agent development repository helping improve the Brood Agent.

## Repository layout

- `server/` — Elixir OTP server.
- `client/` — Go terminal client.
- `ui/` — TypeScript filenames use kebab-case, except React component modules (PascalCase). Organize modules and colocated tests by feature under `ui/src/`; shared test helpers live under `ui/src/test-support/`.
- Transcripts use JSONL. The per-project change-attribution index is SQLite at `state_dir/projects/<id>/mutations.db` (via `exqlite`; no Ecto, no migration tooling).
- System prompt assembly lives in `server/lib/brood/server/prompt.ex`:
  - `system/1` — reads `server/priv/prompts/system.md`
  - `compose/1` — stable cacheable system prompt (`system.md`, `api.md`, `todo.md`, `skills.md` + registry, `templates.md` + registry, `mcp.md` + registry, channel/model prompts, global then project `AGENTS.md`/`CLAUDE.md`, `SOUL.md`, `swarm.md`)
  - `runtime_context/1` and `inject_runtime_context/2` — volatile per-turn state (provider/model, agent identity, context usage, todo, roster) injected as an ephemeral user message immediately before the current user turn

## Testing expectations

- Add meaningful behavioral regression tests with each implementation change.
- Never write tests that assert static configuration values or static prompt text (string-matching fragments of the system prompt, defaults, or other constants). Tests must be behavioral: exercise real logic — composition, fallback, delivery, persistence — and assert observable outcomes.
- Verify affected server and client behavior before calling work complete.

## Current commands

- Terminal and supervised server: `make terminal` (or `BROOD_CWD=/path/to/project make terminal`)
- Daemon status: `brood daemon status`
- Authentication: `brood --help`, `brood login [provider]`, `brood logout <provider>`, `brood auth status [--json]`
- Server tests: `(cd server && mix test)`
- Server formatting: `(cd server && mix format)`
- Client tests: `(cd client && go test ./...)`
- Clean Linux onboarding smoke test: `make setup-e2e-linux`
- Browser UI: `make web` (Elixir supervises Vite at 127.0.0.1:3030; `/socket` proxies to Bandit on 3031)
- Browser UI tests: `make web-test`
