package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

type daemonRuntime struct {
	PID             string `json:"pid"`
	InstanceToken   string `json:"instance_token"`
	ProtocolVersion int    `json:"protocol_version"`
	ServerVersion   string `json:"server_version"`
	Endpoint        string `json:"endpoint"`
	WebURL          string `json:"web_url"`
	StartedAt       string `json:"started_at"`
}

func runDaemonCommand(action string) int {
	switch action {
	case "status":
		return reportDaemonStatus()

	case "local":
		return runDaemonLocal()

	case "stop":
		if code, remote := refuseWhenRemote("stop"); remote {
			return code
		}
		return stopDaemon()

	case "restart":
		if code, remote := refuseWhenRemote("restart"); remote {
			return code
		}
		if runtime, err := readDaemonRuntime(); err == nil {
			prepareDaemonRestartAt(runtime)
			_ = stopDaemonAt(runtime)
		}
		backend, err := startLocalBackendForStart()
		if err != nil {
			fmt.Fprintln(os.Stderr, "could not restart Brood Agent daemon:", err)
			return 1
		}
		backend.Close()
		runtime, _ := readDaemonRuntime()
		fmt.Printf("Brood Agent daemon restarted (PID %s).\n", runtime.PID)
		return 0
	}
	return 2
}

// refuseWhenRemote stops `stop` and `restart` from silently acting on the local
// daemon while this terminal is pointed at a remote one. Killing a daemon the
// user is not using, and reporting success for it, is worse than refusing.
func refuseWhenRemote(action string) (int, bool) {
	profile, selected, err := gatewaySelection()
	if err != nil || !selected {
		return 0, false
	}
	fmt.Fprintf(os.Stderr, "This terminal uses the remote daemon at %s, so `brood daemon %s` would act on\n", profile.Address, action)
	fmt.Fprintf(os.Stderr, "a local daemon you are not using. Manage the remote one where it runs, or:\n\n")
	fmt.Fprintf(os.Stderr, "  brood daemon local            go back to the local daemon\n")
	fmt.Fprintf(os.Stderr, "  brood --local daemon %-8s act on the local daemon just this once\n", action)
	return 1, true
}

// reportDaemonStatus answers the question the user actually asked — "which
// daemon would `brood` use right now, and does it work" — for both modes.
func reportDaemonStatus() int {
	profile, selected, err := gatewaySelection()
	if err != nil {
		fmt.Fprintln(os.Stderr, "Remote daemon configuration is invalid:", err)
		fmt.Fprintln(os.Stderr, "\nRun `brood daemon local` to go back to the local daemon.")
		return 1
	}
	if selected {
		backend, err := connectGateway(profile)
		if err != nil {
			fmt.Printf("Remote daemon at %s is unreachable: %v\n", profile.Address, err)
			fmt.Println("\nThis terminal will not start until it is reachable again. To go back to")
			fmt.Println("the local daemon:\n\n  brood daemon local")
			return 1
		}
		defer backend.Close()
		fmt.Printf("Remote daemon is ready at %s (server %s, protocol %d).\n", profile.Address, backend.serverVersion, protocolVersion)
		fmt.Printf("Credentials and agents live on that daemon; `brood auth status` reports its store.\n")
		return 0
	}

	runtime, err := readDaemonRuntime()
	if err != nil {
		fmt.Println("Local daemon is not running (it starts on demand when you run `brood`).")
		return 1
	}
	backend, err := connectBackend(runtime.Endpoint)
	if err != nil {
		fmt.Printf("Local daemon is unreachable (stale PID %s; see %s).\n", runtime.PID, serverLogPath())
		return 1
	}
	backend.Close()
	fmt.Printf("Local daemon is running (PID %s, server %s, protocol %d, started %s).\n", runtime.PID, runtime.ServerVersion, runtime.ProtocolVersion, runtime.StartedAt)
	return 0
}

// runDaemonLocal is the way out of a broken remote daemon, so it deliberately
// touches no network and never consults the remote it is abandoning: dropping
// the profile has to succeed while the remote is down, which is exactly when
// it is needed.
func runDaemonLocal() int {
	_, selected, _ := gatewaySelection()
	if err := disableGateway(); err != nil {
		fmt.Fprintln(os.Stderr, "could not switch back to the local daemon:", err)
		return 1
	}
	if !selected {
		fmt.Println("Already using the local daemon.")
		return 0
	}
	fmt.Println("Switched back to the local daemon. Run `brood` to start it.")
	fmt.Println("Agents and credentials on the remote daemon are untouched and will")
	fmt.Println("come back with `brood daemon connect` or `brood daemon setup docker`.")

	// An environment override outranks the stored profile, so removing the
	// profile alone would leave the user just as stuck on the next command.
	stale := []string{}
	for _, variable := range []string{"BROOD_GATEWAY_ADDRESS", "BROOD_GATEWAY_TOKEN_FILE"} {
		if _, set := os.LookupEnv(variable); set {
			stale = append(stale, variable)
		}
	}
	if len(stale) > 0 {
		fmt.Printf("\n%s is still set in this shell and selects the remote daemon.\n", strings.Join(stale, " and "))
		fmt.Printf("Unset it, or use `brood --local`, for this shell to reach the local one.\n")
	}
	return 0
}

func stopDaemon() int {
	runtime, err := readDaemonRuntime()
	if err != nil {
		fmt.Println("Brood Agent daemon is not running.")
		return 0
	}
	if err := stopDaemonAt(runtime); err != nil {
		fmt.Fprintln(os.Stderr, "could not stop Brood Agent daemon:", err)
		return 1
	}
	fmt.Printf("Brood Agent daemon stopped (PID %s).\n", runtime.PID)
	return 0
}

func prepareDaemonRestartAt(runtime daemonRuntime) {
	backend, err := connectBackend(runtime.Endpoint)
	if err != nil {
		return
	}
	defer backend.Close()
	if err := backend.request("daemon.prepare_restart", nil); err != nil {
		return
	}
	deadline := time.After(1 * time.Second)
	for {
		select {
		case message, ok := <-backend.messages:
			if !ok || message.Type == "response" || message.Type == "error" {
				return
			}
		case <-deadline:
			return
		}
	}
}

func stopDaemonAt(runtime daemonRuntime) error {
	backend, err := connectBackend(runtime.Endpoint)
	if err != nil {
		return err
	}
	defer backend.Close()
	if err := backend.request("daemon.stop", nil); err != nil {
		return err
	}
	deadline := time.After(5 * time.Second)
	for {
		select {
		case message, ok := <-backend.messages:
			if ok && message.Type == "response" {
				return waitForDaemonExit(runtime.Endpoint, 5*time.Second)
			}
		case <-deadline:
			return fmt.Errorf("timed out waiting for stop acknowledgement")
		}
	}
}

func waitForDaemonExit(endpoint string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		backend, err := connectBackend(endpoint)
		if err != nil {
			return nil
		}
		backend.Close()
		time.Sleep(50 * time.Millisecond)
	}
	return fmt.Errorf("daemon did not exit")
}

func readDaemonRuntime() (daemonRuntime, error) {
	var runtime daemonRuntime
	contents, err := os.ReadFile(filepath.Join(stateDir(), "runtime.json"))
	if err != nil {
		return runtime, err
	}
	err = json.Unmarshal(contents, &runtime)
	if err != nil {
		return runtime, err
	}
	endpoint, parseErr := url.Parse(runtime.Endpoint)
	if parseErr != nil || endpoint.Host == "" || endpoint.Path != "/socket" ||
		(endpoint.Scheme != "ws" && endpoint.Scheme != "wss") {
		return runtime, fmt.Errorf("daemon runtime uses an obsolete transport; restart the daemon")
	}
	if runtime.ProtocolVersion != protocolVersion {
		return runtime, fmt.Errorf("daemon runtime protocol %d is incompatible with client protocol %d", runtime.ProtocolVersion, protocolVersion)
	}
	return runtime, nil
}

type daemonLifecycleMsg struct {
	action     string
	backend    *backend
	err        error
	automatic  bool
	generation int
}

var restartDaemonBackend = func() (*backend, error) {
	if runtime, err := readDaemonRuntime(); err == nil {
		// An unreachable daemon is exactly when local recovery is needed. Ignore
		// stop failures here and let startBackend reconcile stale socket/runtime
		// metadata while starting or joining the usable daemon.
		prepareDaemonRestartAt(runtime)
		_ = stopDaemonAt(runtime)
	}
	return startBackend()
}

var reconnectDaemonBackend = func(current *backend) (*backend, error) {
	if current != nil && current.remote {
		return connectGateway(current.gateway)
	}
	if runtime, err := readDaemonRuntime(); err == nil {
		if b, err := connectBackend(runtime.Endpoint); err == nil {
			return b, nil
		}
	}
	return startLocalBackendForReconnect()
}

var stopDaemonBackend = func() error {
	runtime, err := readDaemonRuntime()
	if err != nil {
		return nil
	}
	return stopDaemonAt(runtime)
}

func reconnectDaemonCmd(current *backend, delay time.Duration, automatic bool, generation int) tea.Cmd {
	return tea.Tick(delay, func(time.Time) tea.Msg {
		backend, err := reconnectDaemonBackend(current)
		return daemonLifecycleMsg{action: "reconnect", backend: backend, err: err, automatic: automatic, generation: generation}
	})
}

func restartDaemonCmd(generation int) tea.Cmd {
	return func() tea.Msg {
		backend, err := restartDaemonBackend()
		return daemonLifecycleMsg{action: "restart", backend: backend, err: err, generation: generation}
	}
}

func stopDaemonCmd(generation int) tea.Cmd {
	return func() tea.Msg {
		return daemonLifecycleMsg{action: "stop", err: stopDaemonBackend(), generation: generation}
	}
}

type daemonStatusMsg struct{ line string }

func daemonStatusCmd(current *backend, backendStopped bool) tea.Cmd {
	return func() tea.Msg {
		return daemonStatusMsg{line: daemonStatusLine(current, backendStopped)}
	}
}

func daemonStatusLine(current *backend, backendStopped bool) string {
	if current != nil && current.remote {
		if backendStopped {
			return fmt.Sprintf("Remote gateway disconnected · %s · use /daemon reconnect", current.gateway.Address)
		}
		return fmt.Sprintf("Remote gateway connected · %s · server %s · protocol %d", current.gateway.Address, current.serverVersion, protocolVersion)
	}
	runtime, err := readDaemonRuntime()
	if err != nil {
		return "Brood Agent daemon is not running · use /daemon restart"
	}
	backend, err := connectBackend(runtime.Endpoint)
	if err != nil {
		return fmt.Sprintf("Brood Agent daemon PID %s is unreachable · use /daemon restart", runtime.PID)
	}
	backend.Close()
	return fmt.Sprintf("Brood Agent daemon running · PID %s · server %s · started %s", runtime.PID, runtime.ServerVersion, runtime.StartedAt)
}
