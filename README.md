<div align="center">

<a href="https://github.com/dextermiguel/brood">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brood-mark-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/brood-mark-light.svg">
    <img alt="Brood — Carved Emblem Fly" src="assets/brood-mark-light.svg" width="148" height="148">
  </picture>
</a>

<h1>Brood Agent</h1>

**A swarm of durable coding agents on one Elixir/OTP daemon.**<br>
Named lanes that message each other, prune their own context, and run on any model you already pay for.

<p>
  <a href="https://github.com/dextermiguel/brood/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/dextermiguel/brood?style=flat-square&color=e83b24&label=release"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-111114?style=flat-square"></a>
  <img alt="Elixir/OTP" src="https://img.shields.io/badge/Elixir-OTP-4B275F?style=flat-square&logo=elixir&logoColor=white">
  <img alt="Go" src="https://img.shields.io/badge/Go-TUI-00ADD8?style=flat-square&logo=go&logoColor=white">
  <a href="https://github.com/dextermiguel/brood/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/dextermiguel/brood?style=flat-square&color=f4f1ea&labelColor=111114"></a>
</p>

<p>
  <a href="#install"><b>Install</b></a> ·
  <a href="#quickstart"><b>Quickstart</b></a> ·
  <a href="#architecture"><b>Architecture</b></a> ·
  <a href="#providers"><b>Providers</b></a> ·
  <a href="#development"><b>Development</b></a> ·
  <a href="https://broodagent.com"><b>Website</b></a>
</p>

</div>

---

Brood is a local, code-mode coding harness. One daemon supervises a **brood** of named agent lanes — an orchestrator, researchers, implementers, a curator — each with its own transcript, memory, and model. They hand work to each other with real messages, watch CI for free, and keep their context lean on their own. You steer from the terminal, the browser, or Telegram.

## Why Brood

<table>
<tr>
<td width="50%" valign="top">

### 🪰 A swarm that talks

Named, durable agent lanes supervised by one Elixir/OTP daemon. Lanes pass real messages with `Brood.send/3`, spawn children from `researcher` / `implementer` / `orchestrator` / `curator` templates (optionally in an isolated git worktree), and settled results are relayed back to the parent automatically.

</td>
<td width="50%" valign="top">

### ✂️ Self-pruning context

Every tool result carries its token cost. Agents read their own footprint and call `Brood.prune/1` to drop noisy, failed, or superseded outputs from future provider input — the durable JSONL transcript is never rewritten (so `Brood.unprune/1` can pull them back anytime). When headroom runs low, `Brood.compact/1` compacts the conversation in place while keeping REPL bindings and todos intact.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🔌 Provider-agnostic

Drive your **Claude Code**, **Antigravity**, and **Codex** subscriptions headlessly, call cloud APIs directly, or run local models. Switch models mid-conversation with `/model`, or give each spawned worker its own `provider:` and `model:`.

</td>
<td width="50%" valign="top">

### 🧪 One tool: `elixir_repl`

No wall of brittle JSON tool schemas. Agents write Elixir in a persistent REPL — batching reads, holding bindings across turns, and reaching skills, MCP servers, live-reloadable extensions, and zero-token `Scheduler.watch/3` monitors from one place.

</td>
</tr>
</table>

## Install

```sh
curl -fsSL https://broodagent.com/install.sh | sh
```

Supports macOS (Apple Silicon / Intel) and Linux (`x86_64`).

<details>
<summary><b>Build from source</b></summary>

<br>

Requires Go 1.26+ and Elixir 1.20+ (OTP 27+).

```sh
git clone https://github.com/dextermiguel/brood.git
cd brood
make install-dev   # installs a dev `brood` to ~/.local/bin/brood
```

</details>

## Quickstart

```sh
brood login   # sign in or import keys: Claude Code, Antigravity, Codex, Anthropic, OpenAI, Google, …
brood         # open the terminal client in the current repo
```

> [!TIP]
> Already paying for Claude Code, Antigravity, or Codex? `brood login` imports those logins, so your first swarm runs on the subscription you have — no new API key needed.

Inside a lane, the agent works in code. A single eval can fan out a worker on a different model, message it, schedule a free CI watch, and trim its own context:

```elixir
# Spawn a worker on its own model and git worktree
id = Brood.spawn("implementer", "Fix the flaky retry test and add coverage",
       name: "retry-implementer", provider: "codex", worktree: true)

# Message it like a teammate — its report comes back automatically
Brood.send(id, "Also cover the timeout path.")

# Wake me when CI goes green; costs zero tokens while it waits
Scheduler.watch("ci", "gh run list -L1 --json conclusion -q '.[0].conclusion'",
  on: {:match, "success"}, interval: 60_000, timeout: 3_600_000)

# Drop superseded tool output from future context; the transcript stays intact
Brood.prune(keep_last: 6)
```

### Optional automatic memory reviews

Automatic memory reviews are off by default. The local terminal asks once
during setup or, for existing installations, at the next interactive launch.
Press Enter to keep reviews off. Headless and remote sessions don't prompt.

Enabling reviews applies to all agents on this daemon, including agents using
other providers. When an agent is idle, Brood sends its `SOUL.md` and recent
transcript excerpts (including tool output) to Codex. The review uses your
Codex allowance and has no tools. Brood validates proposed changes before
updating the curated section. Only accepted edits produce a **✎ memory updated**
note; a review can finish without changing anything.

Use **/settings → Memory** to check the current agent's review status or turn
off reviews and cancel pending work. Status resets when the agent process
restarts. Turning reviews off does not delete memories or disable manual edits.

## Architecture

```mermaid
flowchart LR
  subgraph Surfaces["Surfaces"]
    TUI["Terminal TUI · brood"]
    WEB["Browser UI · brood web"]
    TG["Telegram channel"]
  end

  subgraph Daemon["Brood daemon · Elixir/OTP"]
    SUP["OTP supervisor"]
    subgraph Lanes["Named agent lanes"]
      ORCH["orchestrator"]
      RES["researcher"]
      IMP["implementer"]
    end
    REPL["elixir_repl · code mode"]
    TOOLS["Skills · MCP · Extensions"]
    SCHED["Scheduler.watch/3 · zero-token monitors"]
    LOG[("JSONL transcripts")]
  end

  subgraph Providers["Providers"]
    CLI["CLI subscriptions"]
    API["Cloud APIs"]
    LOCAL["Local models"]
  end

  TUI <--> SUP
  WEB <--> SUP
  TG <--> SUP
  SUP --> Lanes
  ORCH <-->|"Brood.send/3"| RES
  ORCH <-->|"Brood.send/3"| IMP
  Lanes <--> REPL
  REPL --> TOOLS
  REPL --> SCHED
  SCHED -.->|"wakes lane"| Lanes
  Lanes --> LOG
  Lanes <--> CLI
  Lanes <--> API
  Lanes <--> LOCAL
```

Every lane is a supervised process with its own transcript, `SOUL.md` memory, todo, and model. A crash restarts one lane, not the swarm; `/daemon restart` resumes active runs.

| Capability | What you get | Entry point |
|---|---|---|
| **Agent lanes** | Durable named agents with per-lane memory and automatic parent reporting | `Brood.spawn/3`, `Brood.agents/1` |
| **Messaging** | Asynchronous lane-to-lane messages with hop limits to prevent loops | `Brood.send/3` |
| **Worktrees** | Isolated `brood/<id>` branches for workers whose edits would collide | `worktree: true` |
| **Context hygiene** | Per-call token accounting, reversible pruning, and in-place compaction | `Brood.prune/1`, `Brood.unprune/1`, `Brood.compact/1` |
| **Monitors** | Persisted timers and shell-condition watches that cost nothing until they fire | `Scheduler.watch/3`, `Scheduler.every/4` |
| **Extensions** | Drop `.ex` modules into `~/.brood/extensions/` or `.agents/extensions/`, reload live under a fault-isolated supervisor | `Brood.extensions_reload/0` |
| **Surfaces** | Keyboard-first Go TUI, browser/desktop UI, Telegram | `brood`, `brood web` |

## Providers

| Kind | Providers | How it connects |
|---|---|---|
| **CLI subscriptions** | `claude_code` · `antigravity` · `codex` | Headless drivers for the CLIs you already use |
| **Cloud APIs** | `anthropic` · `openai` · `google` · `xai` · `openrouter` · `zai` · `meta` · `fireworks` · `tinfoil` | Direct API calls with your key |
| **Local** | `ollama` · `llamacpp` | Models on your own hardware |

Models are discovered live and enriched with `models.dev` capability manifests. Switch with `/model` (`Tab` to show all, `Ctrl+P` to pin favorites), or per worker with `Brood.spawn(..., provider: "ollama", model: "...")`.

> [!NOTE]
> `brood auth status` shows which credential each provider will use, so you can tell at a glance whether a lane is billing a subscription, an API key, or nothing at all.

<details>
<summary><b>Terminal shortcuts</b></summary>

<br>

| Key / Command | Action |
|---|---|
| `↓` (from composer) | Focus the bottom pill dock (`Agents ←`, jobs, watches, unread) |
| `Ctrl+B` / `/jobs` | Open the inline Processes & Watches drawer |
| `/model` (`Tab`, `Ctrl+P`) | Switch models, toggle all models, pin favorites |
| `/limit <tokens>` | Cap the context window for the current model |
| `/daemon restart` | Restart the daemon and resume active runs |
| `/update` | Update to the latest release |

</details>

<details>
<summary><b>CLI reference</b></summary>

<br>

```sh
brood login [provider]        # store a credential (prompts)
brood logout <provider>       # remove a stored credential and any imported login
brood auth status [--json]    # which credential each provider would use
brood exec [options] <prompt> # run a single headless task
brood web                     # print the daemon's browser UI URL
brood update                  # install the latest release and restart the daemon
brood daemon status|stop|restart
brood daemon connect --address ADDR --token-file PATH   # use a remote daemon
brood daemon setup docker     # run the daemon in Docker
```

</details>

<details>
<summary><b>Self-hosting a gateway</b></summary>

<br>

Run the daemon as a container and connect any terminal to it:

```sh
docker compose -f docker-compose.gateway.yml up -d
brood daemon connect --address HOST:7777 --token-file PATH
```

</details>

## Development

The repo is three pieces: `server/` (Elixir/OTP daemon), `client/` (Go terminal client), and `ui/` (TypeScript browser UI).

```sh
make terminal                 # terminal + supervised dev server
(cd server && mix test)       # server tests
(cd client && go test ./...)  # client tests
make web-test                 # browser UI tests
```

<details>
<summary><b>More commands</b></summary>

<br>

```sh
BROOD_CWD=/path/to/project make terminal   # point the dev terminal at another project
make web                                   # Vite on 127.0.0.1:3030, /socket proxied to Bandit on 3031
(cd server && mix format)                  # format Elixir
make setup-e2e-linux                       # clean Linux onboarding smoke test
```

</details>

## License

[MIT](LICENSE) © Dexter Miguel

<div align="center">
<br>
<sub><a href="https://broodagent.com">broodagent.com</a> · <a href="https://github.com/dextermiguel/brood">github.com/dextermiguel/brood</a></sub>
</div>
