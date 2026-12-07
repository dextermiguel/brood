package main

import (
	"fmt"
	"os"
	"strings"
)

const usage = `brood — Brood Agent, a mesh of Elixir-native coding agents in your terminal.

Usage:
  brood                       Open the terminal (requires one configured provider)
  brood --inline              Open the terminal inline: the emulator keeps
                              scrollback, the wheel, and click-drag selection
  brood --agent <id>          Open the terminal directly on a specific agent session
  brood --local               Ignore any remote daemon for this run and use the
                              local one; the way back when a remote is broken
  brood setup                 Run the interactive onboarding and setup workflow
  brood login [provider]      Store a credential for a provider (prompts)
  brood login <provider> --api-key -
                                 Read the key (or Ollama host) from stdin
  brood logout <provider>     Remove a stored credential (or sign out of a CLI provider)
  brood auth status [--json]  Show which credential each provider would use;
                              exits 1 when no provider is usable
  brood exec [options] [--] <prompt>
                              Run one agent turn without opening the terminal
                              (` + "`brood exec --help`" + ` for flags). Default permission
                              mode is allow_all so CI cannot hang.
  brood web                   Print the selected daemon's browser UI URL
  brood update                Install the latest release and restart the daemon (packaged builds)
  brood --help                Show this message
  brood --version             Print the terminal version

Daemon — where agents actually run. Local by default; ` + "`connect`" + ` and
` + "`setup docker`" + ` point this terminal at a remote one, ` + "`local`" + ` brings it back:
  brood daemon status         Show the daemon this terminal would use, local or
                              remote; exits 1 when it does not answer
  brood daemon stop           Stop the local daemon (refuses in remote mode)
  brood daemon restart        Restart the local daemon (refuses in remote mode)
  brood daemon local          Stop using a remote daemon and go back to the
                              local one (works even when the remote is down)
  brood daemon connect --address ADDR --token-file PATH
                              Use an authenticated remote daemon. Connects
                              before saving, so a bad address changes nothing.
                              ADDR is ws(s)://HOST:PORT/socket; a bare hostname
                              expands to wss://HOST:27663/socket.
  brood daemon setup docker [--project DIR] [--address HOST:PORT] [--image IMAGE]
                            [--with-clis]
                              Run the daemon in a Docker container, connect this
                              terminal to it, and set up its credentials
                              (assumes Docker; --help after it prints full
                              details). --with-clis also installs the optional
                              provider CLIs listed under ` + "`daemon install`" + `.
  brood daemon install <cli>  Install a provider CLI on a Docker daemon, from
                              the vendor's own installer, into its state volume.
                              Installable: claude, codex — provider binaries Brood
                              Agent executes (` + "`claude -p`" + `, ` + "`codex exec`" + `;
                              Muse Code runs ` + "`muse exec`" + ` from the daemon's own
                              install).

Mesh — link separate Brood daemons so their agents can message each other.
Peers authenticate with one shared token; ` + "`Brood.send \"<node>/<agent-id>\"`" + `
reaches an agent on another node:
  brood mesh status           Show this daemon's mesh: node name, listen
                              address, every peer with its connected state and
                              source, and the remote agents per node; exits 1
                              when the daemon does not answer
  brood mesh init [--token TOK] [--port 3032] [--node NAME] [--peer ADDR] [--force]
                              Write $BROOD_STATE_DIR/mesh.json (mode 0600) and
                              print the token plus the one-line command to run
                              on the second machine. Generates a token when
                              --token is omitted. --peer is repeatable and
                              only needed when Tailscale discovery is
                              unavailable. Refuses to overwrite an existing
                              mesh.json without --force. Needs no daemon.

Providers:
  anthropic     ANTHROPIC_API_KEY      console.anthropic.com/settings/keys
  openai        OPENAI_API_KEY         platform.openai.com/api-keys
  google        GEMINI_API_KEY         aistudio.google.com/apikey
  vertex        VERTEX_API_KEY         console.cloud.google.com/vertex-ai
  openrouter    OPENROUTER_API_KEY     openrouter.ai/keys
  teamorouter   TEAMOROUTER_API_KEY    teamorouter.com
  fireworks     FIREWORKS_API_KEY      fireworks.ai/account/api-keys
  tinfoil       TINFOIL_API_KEY        dash.tinfoil.sh (verified enclave)
  zai           ZAI_API_KEY            z.ai/manage-apikey/apikey-list
  xai           XAI_API_KEY            console.x.ai
  codex         ChatGPT subscription   run ` + "`codex login`" + `
  claude_code   Claude subscription    run ` + "`claude auth login`" + `
  muse_code     Meta subscription      run ` + "`muse login`" + `
  ollama        OLLAMA_HOST            local host URL (` + "`brood login ollama`" + `)
  llamacpp      LLAMA_CPP_HOST         local llama.cpp URL (` + "`brood login llamacpp`" + `)
  typesafe      TYPESAFE_API_KEY       console.typesafe.ai

Credentials resolve in this order, and the winning source is always displayed:
  1. a credential stored by ` + "`brood login`" + ` (auth.json, readable only by you)
  2. the provider's environment variable
  3. a signed-in vendor CLI on the daemon's machine (e.g. ` + "`codex login`" + `, ` + "`claude auth login`" + `) or another tool's login

All three are read where the DAEMON runs, not where you typed the command. With
a remote daemon, exporting a key in this shell or signing into a vendor CLI here
has no effect on it — use ` + "`brood login`" + ` to store API keys on the daemon, or sign
in directly on the daemon's machine for CLI-boundary providers (` + "`codex`" + `,
` + "`claude_code`" + `, ` + "`muse_code`" + `).

Brood Agent never copies vendor CLI credential files from this host to a daemon.
For Docker daemons, install optional CLIs on the daemon with ` + "`brood daemon install`" + `
(` + "`claude`" + `, ` + "`codex`" + `) and sign in directly on the daemon host (e.g. ` + "`codex login --device-auth`" + `,
` + "`claude auth login`" + `, ` + "`muse login`" + `).

Scripting notes:
  * ` + "`brood auth status --json`" + ` is the machine-readable form. Each provider
    carries configured, source, and env; no key material is ever included.
    Exit 0 means at least one provider is usable.
  * ` + "`brood login <provider> --api-key -`" + ` is the only non-interactive way to
    store a key; without it, login prompts and needs a terminal.
  * ` + "`brood exec`" + ` is the non-interactive agent runner. Prompt on the command
    line, as ` + "`-`" + `, or on stdin when it is not a tty. It cannot answer
    ` + "`Brood.ask`" + ` or secret prompts; those fail the run.
  * Commands that talk to the daemon exit 1 when it cannot be reached. If a
    remote daemon is configured but broken, every one of them fails until
    ` + "`brood daemon local`" + ` or ` + "`brood --local`" + ` is used.

Environment:
  BROOD_INLINE      set to 1 for inline rendering instead of the alt screen (--inline wins)
  BROOD_LOCAL       set to 1 to ignore a configured remote daemon (--local wins)
  BROOD_CWD         project directory for agent scope (default: process cwd); use with make terminal
  BROOD_STATE_DIR   agents, credentials, MCP config (default ~/.brood; source builds use ~/.brood-dev)
  BROOD_SERVER_DIR  server source directory, for development builds
  BROOD_GATEWAY_ADDRESS     remote ws(s):// endpoint (overrides settings.json)
  BROOD_GATEWAY_TOKEN_FILE  remote token path (overrides settings.json)
`

type commandKind int

const (
	commandTerminal commandKind = iota
	commandHelp
	commandSetup
	commandLogin
	commandLogout
	commandAuthStatus
	commandDaemon
	commandUpdate
	commandVersion
	commandExec
	commandWeb
	commandMesh
)

type command struct {
	kind         commandKind
	inline       bool
	agentID      string
	login        loginRequest
	asJSON       bool
	daemonAction string
	daemonSetup  daemonSetupRequest
	gateway      gatewayRequest
	install      installRequest
	exec         execRequest
	web          webRequest
	mesh         meshRequest
	// local ignores a configured remote daemon for this run. It is the way
	// back when a remote is unreachable, so it is accepted before ANY
	// command rather than only before the terminal.
	local bool
}

// parseArgs keeps the command surface small and explicit. It runs before the
// backend starts so `--help` never waits on a compile.
func parseArgs(args []string) (command, error) {
	if len(args) == 0 {
		return command{kind: commandTerminal}, nil
	}

	// --local is a global modifier, not a command. A user whose remote daemon
	// is down needs it in front of whatever they were already typing, so it is
	// stripped here and every command below sees the rest unchanged.
	local := false
	filtered := make([]string, 0, len(args))
	for _, argument := range args {
		if argument == "--local" {
			local = true
			continue
		}
		filtered = append(filtered, argument)
	}
	if local {
		parsed, err := parseArgs(filtered)
		if err != nil {
			return command{}, err
		}
		parsed.local = true
		return parsed, nil
	}

	// --inline and --agent are terminal modifiers, not subcommands.
	if args[0] == "--inline" || args[0] == "--agent" || strings.HasPrefix(args[0], "--agent=") {
		parsed := command{kind: commandTerminal}
		rest := args
		for len(rest) > 0 {
			switch {
			case rest[0] == "--inline":
				parsed.inline = true
				rest = rest[1:]
			case rest[0] == "--agent":
				if len(rest) < 2 || strings.TrimSpace(rest[1]) == "" {
					return command{}, fmt.Errorf("--agent needs an agent id")
				}
				parsed.agentID = rest[1]
				rest = rest[2:]
			case strings.HasPrefix(rest[0], "--agent="):
				value := strings.TrimPrefix(rest[0], "--agent=")
				if strings.TrimSpace(value) == "" {
					return command{}, fmt.Errorf("--agent needs an agent id")
				}
				parsed.agentID = value
				rest = rest[1:]
			default:
				if parsed.inline && !strings.HasPrefix(rest[0], "--agent") {
					return command{}, fmt.Errorf("--inline takes no other arguments")
				}
				return command{}, fmt.Errorf("unexpected argument %q", rest[0])
			}
		}
		return parsed, nil
	}

	switch args[0] {
	case "--help", "-h", "help":
		return command{kind: commandHelp}, nil

	case "--version", "version":
		return command{kind: commandVersion}, nil

	case "setup":
		if len(args) != 1 {
			return command{}, fmt.Errorf("setup takes no arguments")
		}
		return command{kind: commandSetup}, nil

	case "login":
		parsed := command{kind: commandLogin}
		rest := args[1:]
		for len(rest) > 0 {
			switch {
			case rest[0] == "--api-key":
				if len(rest) < 2 {
					return command{}, fmt.Errorf("--api-key needs a value ('-' reads stdin)")
				}
				parsed.login.keyFromFile = rest[1]
				rest = rest[2:]
			case strings.HasPrefix(rest[0], "-"):
				return command{}, fmt.Errorf("unknown login option %q", rest[0])
			case parsed.login.provider == "":
				parsed.login.provider = rest[0]
				rest = rest[1:]
			default:
				return command{}, fmt.Errorf("unexpected argument %q", rest[0])
			}
		}
		if parsed.login.keyFromFile != "" && parsed.login.keyFromFile != "-" {
			return command{}, fmt.Errorf("--api-key only accepts '-', which reads the key from stdin")
		}
		return parsed, nil

	case "logout":
		if len(args) != 2 {
			return command{}, fmt.Errorf("logout takes one provider")
		}
		return command{kind: commandLogout, login: loginRequest{provider: args[1]}}, nil

	case "auth":
		if len(args) < 2 || args[1] != "status" {
			return command{}, fmt.Errorf("the only auth subcommand is `auth status`")
		}
		parsed := command{kind: commandAuthStatus}
		for _, argument := range args[2:] {
			if argument != "--json" {
				return command{}, fmt.Errorf("unknown auth status option %q", argument)
			}
			parsed.asJSON = true
		}
		return parsed, nil

	case "daemon":
		return parseDaemonArgs(args[1:])

	case "exec":
		return parseExecArgs(args[1:])

	case "mesh":
		return parseMeshArgs(args[1:])

	case "web":
		if len(args) != 1 {
			return command{}, fmt.Errorf("web takes no arguments")
		}
		return command{kind: commandWeb}, nil

	case "update":
		if len(args) != 1 {
			return command{}, fmt.Errorf("update takes no arguments")
		}
		return command{kind: commandUpdate}, nil

	default:
		return command{}, fmt.Errorf("unknown command %q", args[0])
	}
}

// parseDaemonArgs parses everything after `brood daemon`.
func parseDaemonArgs(args []string) (command, error) {
	if len(args) == 0 {
		return command{}, fmt.Errorf("daemon requires status, stop, restart, local, connect, setup, or install")
	}
	parsed := command{kind: commandDaemon, daemonAction: args[0]}
	rest := args[1:]

	switch args[0] {
	case "status", "stop", "restart", "local":
		if len(rest) != 0 {
			return command{}, fmt.Errorf("daemon %s takes no arguments", args[0])
		}
		return parsed, nil

	case "connect":
		request := gatewayRequest{action: "configure"}
		for len(rest) > 0 {
			if len(rest) < 2 {
				return command{}, fmt.Errorf("%s needs a value", rest[0])
			}
			switch rest[0] {
			case "--address":
				request.address = rest[1]
			case "--token-file":
				request.tokenFile = rest[1]
			default:
				return command{}, fmt.Errorf("unknown daemon connect option %q", rest[0])
			}
			rest = rest[2:]
		}
		if request.address == "" || request.tokenFile == "" {
			return command{}, fmt.Errorf("daemon connect requires --address and --token-file")
		}
		parsed.gateway = request
		return parsed, nil

	case "setup":
		if len(rest) == 0 || rest[0] != "docker" {
			return command{}, fmt.Errorf("daemon setup requires a runtime: docker")
		}
		request := daemonSetupRequest{runtime: "docker"}
		rest = rest[1:]
		for len(rest) > 0 {
			switch rest[0] {
			case "--help", "-h":
				request.help = true
				rest = rest[1:]
				continue
			// Installing the optional provider CLIs is opt-in: it downloads
			// third-party software from each vendor into the daemon's state
			// volume, which is the user's call, not a silent default.
			case "--with-clis":
				request.withCLIs = true
				rest = rest[1:]
				continue
			}
			if len(rest) < 2 {
				return command{}, fmt.Errorf("%s needs a value", rest[0])
			}
			switch rest[0] {
			case "--project":
				request.project = rest[1]
			case "--address":
				request.address = rest[1]
			case "--image":
				request.image = rest[1]
			default:
				return command{}, fmt.Errorf("unknown daemon setup option %q", rest[0])
			}
			rest = rest[2:]
		}
		parsed.daemonSetup = request
		return parsed, nil

	case "install":
		if len(rest) != 1 {
			return command{}, fmt.Errorf("daemon install takes one CLI: %s", strings.Join(installableCLINames(), ", "))
		}
		if !installableCLI(rest[0]) {
			return command{}, fmt.Errorf("unknown CLI %q; installable: %s", rest[0], strings.Join(installableCLINames(), ", "))
		}
		parsed.install = installRequest{cli: rest[0]}
		return parsed, nil
	}
	return command{}, fmt.Errorf("unknown daemon subcommand %q", args[0])
}

// runCommand executes everything that is not the interactive terminal.
func runCommand(b *backend, parsed command) int {
	switch parsed.kind {
	case commandSetup:
		return runSetup(b, os.Stderr)
	case commandLogin:
		return runLogin(b, parsed.login)
	case commandLogout:
		return runLogout(b, parsed.login.provider)
	case commandAuthStatus:
		return runAuthStatus(b, parsed.asJSON)
	case commandUpdate:
		return runUpdateCLI(b)
	case commandExec:
		return runExec(b, parsed.exec)
	case commandWeb:
		return runWeb(b, parsed.web)
	case commandMesh:
		// `mesh init` is handled before the backend starts (main.go); only
		// `mesh status` needs a daemon.
		return runMeshStatus(b)
	default:
		return 0
	}
}

func usageError(err error) int {
	fmt.Fprintln(os.Stderr, "brood:", err)
	fmt.Fprintln(os.Stderr, "\nRun `brood --help` for usage.")
	return 2
}
