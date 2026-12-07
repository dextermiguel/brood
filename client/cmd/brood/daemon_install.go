package main

import (
	"fmt"
	"os"
	"sort"
	"strings"
)

// installRequest carries `brood daemon install <cli>`.
type installRequest struct {
	cli string
}

// cliInstaller describes an optional third-party CLI the daemon can use once it
// is present on the daemon's machine.
//
// Brood Agent deliberately does not ship these binaries in its published image. That
// image is redistributed publicly, and baking someone else's CLI into it would
// make Brood Agent a redistributor of their software and pin their release cadence to
// Brood Agent's image tags. Installing on demand, into the daemon's own state volume,
// from the vendor's official installer, is the same act the user would perform
// on their own host — it just happens where the daemon actually runs.
type cliInstaller struct {
	name string
	// aliases are the other names a user is likely to type.
	aliases []string
	// why explains what stops working without it, so an optional install
	// never reads as a mysterious prerequisite.
	why string
	// script is run by /bin/sh inside a one-shot container that has the
	// state volume mounted and HOME pointing into it.
	script string
}

// Only CLIs the daemon genuinely cannot work without are installable.
var installableCLIs = []cliInstaller{
	{
		name:    "claude",
		aliases: []string{"claude-code", "claude_code"},
		why:     "the Claude Code provider (`claude -p`) runs this binary; without it that provider is unavailable",
		script:  "curl -fsSL https://claude.ai/install.sh | bash",
	},
	{
		name:    "codex",
		aliases: []string{"codex-cli", "openai-codex"},
		why:     "the Codex provider (`codex exec`) runs this binary; without it that provider is unavailable",
		script:  `set -eu; arch=$(uname -m); case "$arch" in x86_64) target=x86_64-unknown-linux-musl ;; aarch64|arm64) target=aarch64-unknown-linux-musl ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac; mkdir -p "$HOME/.local/bin"; tmp=$(mktemp -d); trap 'rm -f "$tmp/codex.tar.gz" "$tmp/codex-$target" && rmdir "$tmp" 2>/dev/null || true' EXIT; curl -fsSL "https://github.com/openai/codex/releases/latest/download/codex-${target}.tar.gz" -o "$tmp/codex.tar.gz"; tar -xzf "$tmp/codex.tar.gz" -C "$tmp"; install -m 0755 "$tmp/codex-${target}" "$HOME/.local/bin/codex"`,
	},
}

func installableCLINames() []string {
	names := make([]string, 0, len(installableCLIs))
	for _, entry := range installableCLIs {
		names = append(names, entry.name)
	}
	sort.Strings(names)
	return names
}

func lookupInstallableCLI(name string) (cliInstaller, bool) {
	name = strings.ToLower(strings.TrimSpace(name))
	for _, entry := range installableCLIs {
		if entry.name == name {
			return entry, true
		}
		for _, alias := range entry.aliases {
			if alias == name {
				return entry, true
			}
		}
	}
	return cliInstaller{}, false
}

func installableCLI(name string) bool {
	_, ok := lookupInstallableCLI(name)
	return ok
}

func runDaemonInstall(request installRequest) int {
	if err := daemonInstall(request, defaultDaemonSetupDeps()); err != nil {
		fmt.Fprintln(os.Stderr, "could not install", request.cli+":", err)
		return 1
	}
	return 0
}

// daemonInstall installs an optional CLI into the daemon's state volume.
//
// It runs as the runtime UID against the same volume the gateway container
// uses, so the result persists across image replacement and lands with the
// ownership the daemon can actually read.
func daemonInstall(request installRequest, deps daemonSetupDeps) error {
	installer, known := lookupInstallableCLI(request.cli)
	if !known {
		return fmt.Errorf("unknown CLI %q; installable: %s", request.cli, strings.Join(installableCLINames(), ", "))
	}
	if _, err := deps.lookPath("docker"); err != nil {
		return fmt.Errorf("docker is required on PATH: %w", err)
	}

	image, err := runningDaemonImage(deps)
	if err != nil {
		return err
	}

	fmt.Fprintf(deps.stdout, "Installing %s into the %s volume (%s).\n", installer.name, daemonStateVolume, installer.why)
	fmt.Fprintf(deps.stdout, "This downloads %s from its vendor; Brood Agent does not redistribute it.\n", installer.name)

	if output, err := deps.runCommand(nil,
		"docker", "run", "--rm",
		"--user", "10001:10001",
		"--entrypoint", "/bin/sh",
		"--env", "HOME="+daemonContainerHome,
		"--mount", "type=volume,src="+daemonStateVolume+",dst=/var/lib/brood",
		image, "-c", "set -e; mkdir -p "+daemonContainerHome+"; "+installer.script); err != nil {
		return fmt.Errorf("run the %s installer: %v: %s", installer.name, err, output)
	}

	// Restart so the daemon's PATH lookup sees the new binary: the provider
	// resolves the executable once per run, but a long-lived BEAM that has
	// already cached "not installed" would keep reporting it.
	fmt.Fprintln(deps.stdout, "Restarting the daemon container so it picks up the new binary…")
	if output, err := deps.runCommand(nil, "docker", "restart", daemonContainerName); err != nil {
		return fmt.Errorf("restart the daemon container: %v: %s", err, output)
	}
	fmt.Fprintf(deps.stdout, "%s installed. Run `brood auth status` to confirm the daemon can authenticate it.\n", installer.name)
	return nil
}

// runningDaemonImage reports the image the gateway container was created from,
// so an install lands in a filesystem that matches the daemon's own libraries
// rather than whatever tag happens to be latest today.
func runningDaemonImage(deps daemonSetupDeps) (string, error) {
	output, err := deps.runCommand(nil, "docker", "container", "inspect",
		"--format", "{{.Config.Image}}", daemonContainerName)
	if err != nil {
		return "", fmt.Errorf("no %s container found; run `brood daemon setup docker` first", daemonContainerName)
	}
	image := strings.TrimSpace(output)
	if image == "" {
		return "", fmt.Errorf("could not determine the %s container's image", daemonContainerName)
	}
	return image, nil
}
