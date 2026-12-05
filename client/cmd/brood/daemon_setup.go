package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	defaultDaemonImage        = "ghcr.io/dextermiguel/brood-agent:latest"
	daemonContainerName       = "brood-gateway"
	daemonStateVolume         = "brood-state"
	defaultDaemonSetupAddress = "127.0.0.1:7777"
	daemonContainerTokenPath  = "/var/lib/brood/gateway-token"
	// daemonContainerHome lives inside the state volume on purpose. The
	// image's own /home/brood is a container-layer directory, so anything
	// written there — an imported OAuth credential, an installed CLI — is
	// destroyed by the next image replacement. Everything that must survive
	// an update belongs in the volume.
	daemonContainerHome = "/var/lib/brood/home"
)

// daemonSetupRequest carries `brood daemon setup docker` options.
type daemonSetupRequest struct {
	runtime  string
	project  string
	address  string
	image    string
	withCLIs bool
	help     bool
}

const daemonSetupUsage = `brood daemon setup docker — run the Brood Agent daemon in a Docker container
and connect this terminal to it.

Usage:
  brood daemon setup docker [--project DIR] [--address HOST:PORT] [--image IMAGE]

Requires Docker on PATH. Idempotent: re-running replaces the container
while preserving the state volume, the token, and the gateway profile.

Workspace (--project):
  The project directory agents work on, mounted read-write at /workspace
  inside the container. Defaults to the enclosing git worktree root of the
  current directory. On native Linux the container user (UID 10001) must be
  able to write it; grant a narrow ACL rather than making it world-writable:
    sudo setfacl -Rm u:10001:rwX DIR && sudo setfacl -Rdm u:10001:rwX DIR

Host and port (--address):
  Where the gateway is published on the host and where this terminal then
  connects. Defaults to 127.0.0.1:7777. The gateway protocol is
  authenticated but not encrypted, so only loopback (127.0.0.1 or
  localhost) is accepted here. To use it from another machine, keep the
  loopback publish and tunnel instead:
    ssh -N -L 7777:127.0.0.1:7777 user@dockerhost

Image (--image):
  The container image to run. Defaults to
  ghcr.io/dextermiguel/brood-agent:latest; pin a versioned tag or digest
  for production.

State and updates:
  Daemon state (agents, provider logins, MCP config) persists in the
  brood-state Docker volume across replacements. The gateway token lives at
  $BROOD_STATE_DIR/gateway-token on the host (mode 0600) and is seeded into
  the volume for the container. Update by re-running setup with a newer
  image; never run /update against the container daemon.

Local models (Ollama):
  Setup maps host.docker.internal to the host gateway. After the daemon is
  up, run "brood login ollama" and use http://host.docker.internal:11434
  if Ollama is on the host, or the LAN/container URL the daemon can reach.
  OLLAMA_HOST in this shell is copied into the container when set.
`

// resolveDaemonSetupAddress validates the published gateway address. The
// gateway protocol is authenticated but not encrypted, so anything other
// than host loopback is refused rather than warned about.
func resolveDaemonSetupAddress(address string) (string, error) {
	address = strings.TrimSpace(address)
	if address == "" {
		return defaultDaemonSetupAddress, nil
	}
	host, portText, err := net.SplitHostPort(address)
	if err != nil {
		return "", fmt.Errorf("--address must be HOST:PORT: %w", err)
	}
	if host == "localhost" {
		host = "127.0.0.1"
	}
	if host != "127.0.0.1" {
		return "", fmt.Errorf("--address %q: only loopback (127.0.0.1) is allowed; the gateway is unencrypted, use an SSH tunnel to reach it from another machine", address)
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 {
		return "", fmt.Errorf("--address must use a port from 1 to 65535")
	}
	return net.JoinHostPort(host, portText), nil
}

// daemonSetupDeps isolates everything setup does to the host, so the
// sequencing contract (token, docker calls, profile persistence, readiness)
// is testable without Docker installed.
type daemonSetupDeps struct {
	lookPath   func(file string) (string, error)
	runCommand func(stdin []byte, name string, args ...string) (string, error)
	connect    func(profile gatewayProfile) error
	sleep      func(d time.Duration)
	stdout     io.Writer
}

func defaultDaemonSetupDeps() daemonSetupDeps {
	return daemonSetupDeps{
		lookPath: exec.LookPath,
		runCommand: func(stdin []byte, name string, args ...string) (string, error) {
			command := exec.Command(name, args...)
			if stdin != nil {
				command.Stdin = bytes.NewReader(stdin)
			}
			output, err := command.CombinedOutput()
			return strings.TrimSpace(string(output)), err
		},
		connect: func(profile gatewayProfile) error {
			backend, err := connectGateway(profile)
			if err != nil {
				return err
			}
			backend.Close()
			return nil
		},
		sleep:  time.Sleep,
		stdout: os.Stdout,
	}
}

func runDaemonSetup(request daemonSetupRequest) int {
	if err := daemonSetup(request, defaultDaemonSetupDeps()); err != nil {
		fmt.Fprintln(os.Stderr, "could not set up the daemon container:", err)
		return 1
	}
	return 0
}

// daemonSetup runs the Brood Agent daemon in a Docker container and points this
// terminal at it. It is idempotent: re-running replaces the container while
// preserving the state volume, the token, and the gateway profile.
//
// The token never becomes world-readable and is never bind-mounted from the
// host: it is seeded into the state volume owned by the runtime UID with
// owner-only permissions. The host copy stays 0600 for the native client.
func daemonSetup(request daemonSetupRequest, deps daemonSetupDeps) error {
	if _, err := deps.lookPath("docker"); err != nil {
		return fmt.Errorf("docker is required on PATH: %w", err)
	}
	project, err := daemonSetupProject(request.project)
	if err != nil {
		return err
	}
	image := strings.TrimSpace(request.image)
	if image == "" {
		image = defaultDaemonImage
	}
	address, err := resolveDaemonSetupAddress(request.address)
	if err != nil {
		return err
	}
	tokenPath, token, err := ensureDaemonSetupToken()
	if err != nil {
		return err
	}

	if _, err := deps.runCommand(nil, "docker", "container", "inspect", daemonContainerName); err == nil {
		fmt.Fprintln(deps.stdout, "Replacing the existing brood-gateway container (state volume preserved).")
		if output, err := deps.runCommand(nil, "docker", "rm", "--force", daemonContainerName); err != nil {
			return fmt.Errorf("remove existing container: %v: %s", err, output)
		}
	}
	if output, err := deps.runCommand(nil, "docker", "volume", "create", daemonStateVolume); err != nil {
		return fmt.Errorf("create state volume: %v: %s", err, output)
	}
	// Seed the token into the volume as the runtime user, owner-only, so no
	// world-readable host file and no host-UID/container-UID mismatch.
	if output, err := deps.runCommand([]byte(token+"\n"),
		"docker", "run", "--rm", "--interactive",
		"--user", "10001:10001",
		"--entrypoint", "/bin/sh",
		"--mount", "type=volume,src="+daemonStateVolume+",dst=/var/lib/brood",
		image, "-c", "umask 077 && cat > "+daemonContainerTokenPath); err != nil {
		return fmt.Errorf("seed gateway token: %v: %s", err, output)
	}
	runArgs := []string{
		"run", "--detach",
		"--name", daemonContainerName,
		"--restart", "unless-stopped",
		"--publish", address + ":7777",
		"--add-host", "host.docker.internal:host-gateway",
		"--env", "BROOD_GATEWAY_LISTEN=0.0.0.0:7777",
		"--env", "BROOD_GATEWAY_TOKEN_FILE=" + daemonContainerTokenPath,
		"--env", "BROOD_GATEWAY_INSECURE=1",
	}
	if host := strings.TrimSpace(os.Getenv("OLLAMA_HOST")); host != "" {
		runArgs = append(runArgs, "--env", "OLLAMA_HOST="+host)
	}
	if host := strings.TrimSpace(os.Getenv("LLAMA_CPP_HOST")); host != "" {
		runArgs = append(runArgs, "--env", "LLAMA_CPP_HOST="+host)
	}
	runArgs = append(runArgs,
		// HOME is where the daemon looks for another tool's login
		// (~/.codex/auth.json, ~/.grok/auth.json) and where an installed
		// CLI lands. Pointing it into the volume is what makes both
		// survive `brood daemon setup docker` being run again.
		"--env", "HOME="+daemonContainerHome,
		"--mount", "type=volume,src="+daemonStateVolume+",dst=/var/lib/brood",
		"--mount", "type=bind,src="+project+",dst=/workspace",
		"--read-only",
		"--tmpfs", "/tmp:rw,noexec,nosuid,nodev,mode=1777",
		"--cap-drop", "ALL",
		"--security-opt", "no-new-privileges:true",
		image)
	if output, err := deps.runCommand(nil, "docker", runArgs...); err != nil {
		return fmt.Errorf("start daemon container: %v: %s", err, output)
	}
	fmt.Fprintf(deps.stdout, "Daemon container started (%s, project %s).\n", image, project)

	if err := configureGateway(gatewayRequest{address: address, tokenFile: tokenPath}); err != nil {
		return fmt.Errorf("configure gateway profile: %w", err)
	}

	fmt.Fprintln(deps.stdout, "Waiting for the daemon to become ready…")
	var lastErr error
	ready := false
	for attempt := 0; attempt < 30; attempt++ {
		lastErr = deps.connect(gatewayProfile{Address: address, TokenFile: tokenPath})
		if lastErr == nil {
			ready = true
			break
		}
		deps.sleep(2 * time.Second)
	}
	if !ready {
		return fmt.Errorf("daemon did not become ready: %w\n\n"+
			"The profile was saved, so `brood` now targets this daemon. Check it with\n"+
			"`brood daemon status`, or go back to the local daemon with `brood daemon local`", lastErr)
	}
	fmt.Fprintf(deps.stdout, "Brood Agent daemon is ready at %s.\n", address)

	if request.withCLIs {
		for _, installer := range installableCLIs {
			if err := daemonInstall(installRequest{cli: installer.name}, deps); err != nil {
				// A failed optional install must not undo a working daemon.
				fmt.Fprintf(deps.stdout, "Could not install %s: %v\n", installer.name, err)
			}
		}
	}

	// A container with no credentials is the dead end this command used to
	// leave behind: the daemon runs, `brood` refuses to open, and every
	// instruction the guide printed (export a key, run `codex login`) acts on
	// the host and changes nothing here. So finish the job — set up a provider
	// on the daemon we just started, while we still have the user's attention.
	return finishDaemonSetupCredentials(gatewayProfile{Address: address, TokenFile: tokenPath}, deps)
}

// finishDaemonSetupCredentials runs provider onboarding against the daemon that
// setup just started, and never fails the setup itself: the container is up and
// the profile is saved either way, so credentials can always be added later.
func finishDaemonSetupCredentials(profile gatewayProfile, deps daemonSetupDeps) error {
	backend, err := connectGateway(profile)
	if err != nil {
		fmt.Fprintln(deps.stdout, "\nCould not re-open the daemon to set up credentials:", err)
		fmt.Fprintln(deps.stdout, "Run `brood login` when it is reachable.")
		return nil
	}
	defer backend.Close()

	report, err := fetchAuthReport(backend)
	if err != nil {
		fmt.Fprintln(deps.stdout, "\nCould not read the daemon's credential status:", err)
		fmt.Fprintln(deps.stdout, "Run `brood login` to set up a provider.")
		return nil
	}
	backend.auth = report
	if report.Configured {
		fmt.Fprintln(deps.stdout, "\nThis daemon can already authenticate:")
		fmt.Fprint(deps.stdout, renderAuthStatus(report))
		fmt.Fprintln(deps.stdout, "\nRun `brood` to connect.")
		return nil
	}

	fmt.Fprintln(deps.stdout, "\nThis daemon has no credentials yet. It runs in a container, so keys in this")
	fmt.Fprintln(deps.stdout, "shell and logins on this machine do not reach it — `brood login` sends them")
	fmt.Fprintln(deps.stdout, "over the authenticated connection instead.")
	if !interactiveTerminal() {
		fmt.Fprint(deps.stdout, "\n"+remoteCredentialGuide(report))
		return nil
	}
	fmt.Fprint(deps.stdout, "\nSet up a provider now? [Y/n] ")
	if !confirmed() {
		fmt.Fprint(deps.stdout, "\n"+remoteCredentialGuide(report))
		return nil
	}
	if code := runLogin(backend, loginRequest{}); code != 0 {
		fmt.Fprintln(deps.stdout, "\nNo provider was configured. Run `brood login` to try again.")
		return nil
	}
	fmt.Fprintln(deps.stdout, "\nRun `brood` to connect.")
	return nil
}

// daemonSetupProject resolves the directory mounted read-write at /workspace.
// Without --project it uses the enclosing worktree root of the current
// directory, matching the scope agents would get from a local terminal.
func daemonSetupProject(project string) (string, error) {
	if strings.TrimSpace(project) == "" {
		cwd, err := os.Getwd()
		if err != nil {
			return "", err
		}
		return resolveWorkspaceRoot(normalizePath(cwd)), nil
	}
	info, err := os.Stat(project)
	if err != nil {
		return "", fmt.Errorf("--project %q: %w", project, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("--project %q is not a directory", project)
	}
	return normalizePath(project), nil
}

// ensureDaemonSetupToken reuses a strong existing token so re-running setup
// never invalidates a configured terminal, and generates one otherwise.
func ensureDaemonSetupToken() (path string, token string, err error) {
	path = filepath.Join(stateDir(), "gateway-token")
	if contents, readErr := os.ReadFile(path); readErr == nil {
		token = strings.TrimSpace(string(contents))
		if len(token) >= 32 {
			return path, token, nil
		}
		return "", "", fmt.Errorf("existing token at %s is shorter than 32 bytes; move it aside and re-run", path)
	} else if !os.IsNotExist(readErr) {
		return "", "", readErr
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", "", err
	}
	token = hex.EncodeToString(raw)
	if err := os.MkdirAll(stateDir(), 0o700); err != nil {
		return "", "", err
	}
	if err := os.WriteFile(path, []byte(token+"\n"), 0o600); err != nil {
		return "", "", err
	}
	return path, token, nil
}
