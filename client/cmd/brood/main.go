// Command brood is the terminal client for the Brood Agent server.
package main

import (
	"fmt"
	"io"
	"os"

	tea "github.com/charmbracelet/bubbletea"
)

func main() {
	if len(os.Args) == 6 && os.Args[1] == "__mcp_stdio" {
		os.Exit(runMCPBridge(os.Args[2:], os.Stdin, os.Stdout))
	}
	if len(os.Args) == 2 && os.Args[1] == "__daemon_supervisor" {
		os.Exit(runDaemonSupervisor())
	}
	if len(os.Args) >= 2 && os.Args[1] == "__tinfoil_proxy" {
		os.Exit(runTinfoilProxy(os.Args[2:], os.Stdout, os.Stderr))
	}
	parsed, err := parseArgs(os.Args[1:])
	if err != nil {
		os.Exit(usageError(err))
	}
	// Help must not depend on the backend: a development build compiles first.
	if parsed.kind == commandHelp {
		fmt.Print(usage)
		return
	}
	// Version must not depend on the backend either.
	if parsed.kind == commandVersion {
		fmt.Println(version)
		return
	}
	if parsed.kind == commandExec && parsed.exec.help {
		fmt.Print(execUsage)
		return
	}
	// --cwd must win before the backend handshake reports session.scope.
	if parsed.kind == commandExec && parsed.exec.cwd != "" {
		if err := os.Setenv("BROOD_CWD", parsed.exec.cwd); err != nil {
			fmt.Fprintln(os.Stderr, "brood:", err)
			os.Exit(2)
		}
	}
	// --local must take effect before anything consults the stored profile.
	if parsed.local {
		forceLocalDaemon = true
	}
	// `mesh init` is pure local file writing: it must work before a daemon
	// exists, exactly like `brood daemon setup`.
	if parsed.kind == commandMesh && parsed.mesh.action == "init" {
		os.Exit(runMeshInit(parsed.mesh))
	}
	if parsed.kind == commandSetup {
		os.Exit(runSetupCommand(os.Stderr))
	}
	if parsed.kind == commandDaemon {
		switch parsed.daemonAction {
		case "setup":
			if parsed.daemonSetup.help {
				fmt.Print(daemonSetupUsage)
				os.Exit(0)
			}
			os.Exit(runDaemonSetup(parsed.daemonSetup))
		case "connect":
			os.Exit(runGatewayCommand(parsed.gateway))
		case "install":
			os.Exit(runDaemonInstall(parsed.install))
		}
		os.Exit(runDaemonCommand(parsed.daemonAction))
	}

	// On interactive first launch (before onboarding.json exists), let the user
	// choose Native vs. Docker before starting a local daemon.
	onboardingBannerShown := false
	var firstRunPrompts *promptReader
	if parsed.kind == commandTerminal && shouldRunFirstLaunchRuntimeStep(parsed.local) {
		firstRunPrompts = newPromptReader(os.Stdin)
		fmt.Fprint(os.Stderr, renderOnboardingBanner())
		onboardingBannerShown = true
		if code := runRuntimeStep(os.Stderr, firstRunPrompts, true); code != 0 {
			os.Exit(code)
		}
	}

	backend, err := startBackend()
	if err != nil {
		fmt.Fprintln(os.Stderr, "error connecting to Brood Agent backend:", err)
		// A configured remote daemon that will not answer blocks every
		// command, including the ones that would repair it. Never report
		// that failure without also naming the way out of it.
		if profile, selected, selectErr := gatewaySelection(); selected || selectErr != nil {
			fmt.Fprintf(os.Stderr, "\nThis terminal is set to use the remote daemon at %s.\n", profile.Address)
			fmt.Fprintln(os.Stderr, "\nTo go back to the local daemon:")
			fmt.Fprintln(os.Stderr, "  brood daemon local            permanently, for every shell")
			fmt.Fprintln(os.Stderr, "  brood --local                 just this once")
			fmt.Fprintln(os.Stderr, "\nTo investigate the remote daemon instead:")
			fmt.Fprintln(os.Stderr, "  brood daemon status")
		}
		os.Exit(1)
	}
	defer backend.Close()

	if parsed.kind != commandTerminal {
		code := runCommand(backend, parsed)
		backend.Close()
		os.Exit(code)
	}

	// The terminal never opens without a usable provider: an agent with no
	// provider cannot do anything, and a chat prompt that silently fails is
	// worse than instructions.
	if code := gateWithOptions(backend, os.Stderr, onboardingBannerShown, firstRunPrompts); code != 0 {
		backend.Close()
		os.Exit(code)
	}
	ensureCuratorConsent(backend, os.Stderr, firstRunPrompts)
	if code := ensureWorkspaceTrust(backend.scope, os.Stdin, os.Stderr); code != 0 {
		backend.Close()
		os.Exit(code)
	}

	inline := inlineRequested(parsed.inline, inlineFromEnvironment())
	terminal := newModel(backend)
	terminal.inline = inline
	terminal.terminalOutput = os.Stdout
	if parsed.agentID != "" {
		terminal.setRequestedAgent(parsed.agentID)
	}
	herdr := newHerdrReporterFromEnv()
	terminal.herdr = herdr
	terminal.reportHerdr()
	// Snapshot cooked termios before Bubble Tea takes the emulator, and
	// always put it back: a missed mouse/alt-screen disable or a failed
	// restore leaves the shell unusable (the "mangled session" on exit).
	tty := snapshotTTY()
	final, err := newTerminalProgram(terminal, inline, os.Stdin, os.Stdout).Run()
	herdr.Close()
	restoreEmulator(os.Stdout)
	tty.restore()
	if err != nil {
		fmt.Fprintln(os.Stderr, "error running terminal client:", err)
		os.Exit(1)
	}
	// /restart-terminal (Ctrl+U) validated an on-disk binary and quit the
	// program; exec only now, after the emulator is back in cooked mode.
	if target := takeTerminalRestartTarget(); target != "" {
		agentID := takeTerminalRestartAgent()
		if warning := takeTerminalRestartWarning(); warning != "" {
			fmt.Fprintln(os.Stderr, "brood: warning:", warning)
		}
		backend.Close()
		args := terminalRestartArgs(target, os.Args[1:], agentID)
		if err := execTerminal(target, args, os.Environ()); err != nil {
			fmt.Fprintln(os.Stderr, "brood: terminal restart failed:", err)
			os.Exit(1)
		}
	}
	fmt.Print(closeSummaryFrom(final))
}

// terminalProgramOptions configures the Bubble Tea program. Mouse reporting is
// enabled so the wheel scrolls the conversation: without it the emulator
// translates wheel motion into arrow keys in the alt screen, and arrows are
// the composer's history binding — scrolling walked the draft through old
// messages instead of moving the transcript. Only wheel events are consumed
// (mouse.go); shift+drag still reaches the emulator's native selection, and
// copying has keyboard paths (ctrl+y, /copy) plus ctrl+p to expand peers/summaries and ctrl+e to expand tool scripts.
//
// Inline mode drops BOTH options on purpose: without the alt screen the
// transcript lands in the emulator's own scrollback, and without mouse
// capture the emulator keeps the wheel, its scrollbar, and plain click-drag
// selection. Not owning the mouse IS the feature there (inline.go).
func newTerminalProgram(model tea.Model, inline bool, input io.Reader, output io.Writer) *tea.Program {
	options := append(terminalProgramOptions(inline), tea.WithInput(newModifiedKeyReader(input)), tea.WithOutput(output))
	return tea.NewProgram(model, options...)
}

func terminalProgramOptions(inline bool) []tea.ProgramOption {
	if inline {
		return nil
	}
	return []tea.ProgramOption{tea.WithAltScreen(), tea.WithMouseCellMotion()}
}

func closeSummaryFrom(final tea.Model) string {
	if concrete, ok := final.(model); ok {
		return closeSummary(concrete.agents)
	}
	return closeSummary(nil)
}

// closeSummary is the card printed after the TUI restores the terminal.
// Agents keep running in the daemon; closing the client does not stop them.
func closeSummary(agents []agentSummary) string {
	running := 0
	for _, agent := range agents {
		if agent.Status == "running" {
			running++
		}
	}
	count := "No agents are running."
	switch running {
	case 1:
		count = "1 agent is running."
	default:
		if running > 1 {
			count = fmt.Sprintf("%d agents are running.", running)
		}
	}
	return count + "\nAgents continue running in the background even if the terminal is closed.\n"
}
