package main

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type recordedCall struct {
	stdin string
	args  []string
}

func daemonSetupTestDeps(record *[]recordedCall, containerExists bool, connectFailures int) daemonSetupDeps {
	remaining := connectFailures
	return daemonSetupDeps{
		lookPath: func(string) (string, error) { return "/usr/bin/docker", nil },
		runCommand: func(stdin []byte, name string, args ...string) (string, error) {
			*record = append(*record, recordedCall{stdin: string(stdin), args: append([]string{name}, args...)})
			if len(args) > 1 && args[0] == "container" && args[1] == "inspect" && !containerExists {
				return "", errors.New("no such container")
			}
			return "", nil
		},
		connect: func(gatewayProfile) error {
			if remaining > 0 {
				remaining--
				return errors.New("not ready yet")
			}
			return nil
		},
		sleep:  func(time.Duration) {},
		stdout: io.Discard,
	}
}

func callWith(calls []recordedCall, fragments ...string) *recordedCall {
	for i := range calls {
		joined := strings.Join(calls[i].args, " ")
		matched := true
		for _, fragment := range fragments {
			if !strings.Contains(joined, fragment) {
				matched = false
				break
			}
		}
		if matched {
			return &calls[i]
		}
	}
	return nil
}

func TestDaemonSetupGeneratesTokenStartsContainerAndPersistsProfile(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	project := t.TempDir()
	var calls []recordedCall
	if err := daemonSetup(daemonSetupRequest{runtime: "docker", project: project}, daemonSetupTestDeps(&calls, false, 0)); err != nil {
		t.Fatal(err)
	}

	tokenPath := filepath.Join(stateDir(), "gateway-token")
	info, err := os.Stat(tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("token permissions = %v", info.Mode().Perm())
	}
	contents, err := os.ReadFile(tokenPath)
	if err != nil {
		t.Fatal(err)
	}
	token := strings.TrimSpace(string(contents))
	if len(token) < 32 {
		t.Fatalf("token is too short: %d bytes", len(token))
	}

	seed := callWith(calls, "umask 077")
	if seed == nil {
		t.Fatalf("no token seed call in %v", calls)
	}
	if seed.stdin != token+"\n" {
		t.Fatal("seeded token does not match the host token file")
	}

	run := callWith(calls, "--detach", "--name brood-gateway")
	if run == nil {
		t.Fatalf("no container start call in %v", calls)
	}
	joined := strings.Join(run.args, " ")
	if !strings.Contains(joined, "--publish 127.0.0.1:7777:7777") {
		t.Fatalf("gateway is not published on loopback only: %s", joined)
	}
	if !strings.Contains(joined, "--add-host host.docker.internal:host-gateway") {
		t.Fatalf("host.docker.internal is not mapped: %s", joined)
	}
	resolvedProject := normalizePath(project)
	if !strings.Contains(joined, "type=bind,src="+resolvedProject+",dst=/workspace") {
		t.Fatalf("project is not mounted at /workspace: %s", joined)
	}
	if !strings.Contains(joined, "type=volume,src=brood-state,dst=/var/lib/brood") {
		t.Fatalf("state volume is not mounted: %s", joined)
	}
	if callWith(calls, "docker rm --force") != nil {
		t.Fatal("a fresh setup should not remove a container")
	}

	settings, err := readClientSettings()
	if err != nil {
		t.Fatal(err)
	}
	var profile gatewayProfile
	if err := json.Unmarshal(settings["gateway"], &profile); err != nil {
		t.Fatalf("gateway profile was not persisted: %v", err)
	}
	if profile.Address != "ws://127.0.0.1:7777/socket" || profile.TokenFile != tokenPath {
		t.Fatalf("profile = %+v", profile)
	}
}

func TestDaemonSetupReplacesExistingContainerAndKeepsVolume(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	var calls []recordedCall
	if err := daemonSetup(daemonSetupRequest{runtime: "docker", project: t.TempDir()}, daemonSetupTestDeps(&calls, true, 0)); err != nil {
		t.Fatal(err)
	}
	if callWith(calls, "docker rm --force brood-gateway") == nil {
		t.Fatal("existing container was not replaced")
	}
	if callWith(calls, "volume rm") != nil {
		t.Fatal("state volume must never be removed")
	}
	if callWith(calls, "docker volume create brood-state") == nil {
		t.Fatal("state volume was not ensured")
	}
}

func TestDaemonSetupReusesExistingStrongToken(t *testing.T) {
	stateDirectory := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", stateDirectory)
	existing := strings.Repeat("k", 40)
	tokenPath := filepath.Join(stateDirectory, "gateway-token")
	if err := os.WriteFile(tokenPath, []byte(existing+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var calls []recordedCall
	if err := daemonSetup(daemonSetupRequest{runtime: "docker", project: t.TempDir()}, daemonSetupTestDeps(&calls, false, 0)); err != nil {
		t.Fatal(err)
	}
	seed := callWith(calls, "umask 077")
	if seed == nil || seed.stdin != existing+"\n" {
		t.Fatal("existing token was not reused")
	}
}

func TestDaemonSetupRetriesUntilReady(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	var calls []recordedCall
	if err := daemonSetup(daemonSetupRequest{runtime: "docker", project: t.TempDir()}, daemonSetupTestDeps(&calls, false, 3)); err != nil {
		t.Fatalf("setup should survive a slow-starting daemon: %v", err)
	}
}

func TestDaemonSetupFailsClosedWithoutDocker(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	var calls []recordedCall
	deps := daemonSetupTestDeps(&calls, false, 0)
	deps.lookPath = func(string) (string, error) { return "", errors.New("not found") }
	if err := daemonSetup(daemonSetupRequest{runtime: "docker"}, deps); err == nil {
		t.Fatal("expected an error when docker is missing")
	}
	if len(calls) != 0 {
		t.Fatalf("no commands should run without docker: %v", calls)
	}
	settings, err := readClientSettings()
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := settings["gateway"]; ok {
		t.Fatal("no profile should be persisted without docker")
	}
}

func TestParseDaemonSetupCommands(t *testing.T) {
	parsed, err := parseArgs([]string{"daemon", "setup", "docker", "--project", "/tmp/project", "--image", "example/image:tag"})
	if err != nil || parsed.kind != commandDaemon || parsed.daemonAction != "setup" {
		t.Fatalf("parsed = %+v, %v", parsed, err)
	}
	if parsed.daemonSetup.project != "/tmp/project" || parsed.daemonSetup.image != "example/image:tag" {
		t.Fatalf("setup request = %+v", parsed.daemonSetup)
	}
	if parsed, err := parseArgs([]string{"daemon", "setup", "docker"}); err != nil || parsed.daemonSetup.runtime != "docker" {
		t.Fatalf("bare setup = %+v, %v", parsed, err)
	}
	for _, args := range [][]string{
		{"daemon", "setup"},
		{"daemon", "setup", "podman"},
		{"daemon", "setup", "docker", "--project"},
		{"daemon", "setup", "docker", "--unknown", "value"},
	} {
		if _, err := parseArgs(args); err == nil {
			t.Fatalf("parseArgs(%q) should fail", args)
		}
	}
}

func TestDaemonSetupCustomLoopbackAddressFlowsThroughPublishAndProfile(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	var calls []recordedCall
	request := daemonSetupRequest{runtime: "docker", project: t.TempDir(), address: "localhost:9911"}
	if err := daemonSetup(request, daemonSetupTestDeps(&calls, false, 0)); err != nil {
		t.Fatal(err)
	}
	run := callWith(calls, "--detach", "--name brood-gateway")
	if run == nil {
		t.Fatalf("no container start call in %v", calls)
	}
	if !strings.Contains(strings.Join(run.args, " "), "--publish 127.0.0.1:9911:7777") {
		t.Fatalf("custom port was not published on loopback: %v", run.args)
	}
	settings, err := readClientSettings()
	if err != nil {
		t.Fatal(err)
	}
	var profile gatewayProfile
	if err := json.Unmarshal(settings["gateway"], &profile); err != nil {
		t.Fatal(err)
	}
	if profile.Address != "ws://127.0.0.1:9911/socket" {
		t.Fatalf("profile address = %q", profile.Address)
	}
}

func TestDaemonSetupRefusesNonLoopbackAddressBeforeAnyDockerCommand(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	for _, address := range []string{"0.0.0.0:7777", "192.168.1.4:7777", "example.com:7777", "127.0.0.1:0", "127.0.0.1", "127.0.0.1:notaport"} {
		var calls []recordedCall
		request := daemonSetupRequest{runtime: "docker", project: t.TempDir(), address: address}
		if err := daemonSetup(request, daemonSetupTestDeps(&calls, false, 0)); err == nil {
			t.Fatalf("address %q should be refused", address)
		}
		if len(calls) != 0 {
			t.Fatalf("address %q ran docker commands before validation: %v", address, calls)
		}
	}
}

func TestParseDaemonSetupAddressAndHelp(t *testing.T) {
	parsed, err := parseArgs([]string{"daemon", "setup", "docker", "--address", "127.0.0.1:9911"})
	if err != nil || parsed.daemonSetup.address != "127.0.0.1:9911" {
		t.Fatalf("parsed = %+v, %v", parsed, err)
	}
	for _, flag := range []string{"--help", "-h"} {
		parsed, err := parseArgs([]string{"daemon", "setup", "docker", flag})
		if err != nil || !parsed.daemonSetup.help {
			t.Fatalf("%s: parsed = %+v, %v", flag, parsed, err)
		}
	}
	parsed, err = parseArgs([]string{"daemon", "setup", "docker", "--project", "/tmp/p", "--help"})
	if err != nil || !parsed.daemonSetup.help || parsed.daemonSetup.project != "/tmp/p" {
		t.Fatalf("mixed flags: parsed = %+v, %v", parsed, err)
	}
	if _, err := parseArgs([]string{"daemon", "setup", "docker", "--address"}); err == nil {
		t.Fatal("--address without a value should fail")
	}
}
