package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

// defaultGatewayPort is the daemon's default-on listen port ("BROOD" on a
// phone keypad); a bare hostname resolves against it.
const defaultGatewayPort = "27663"

// withDefaultGatewayPort normalizes CLI input to the gateway's WebSocket URL.
// Stored profiles must already contain this URL; only interactive input gets
// the bare-host convenience.
func withDefaultGatewayPort(address string) string {
	address = strings.TrimSpace(address)
	if address == "" {
		return address
	}
	if strings.HasPrefix(address, "ws://") || strings.HasPrefix(address, "wss://") {
		parsed, err := url.Parse(address)
		if err != nil {
			return address
		}
		if parsed.Path == "" || parsed.Path == "/" {
			parsed.Path = "/socket"
		}
		return parsed.String()
	}

	hostPort := address
	if _, _, err := net.SplitHostPort(hostPort); err != nil {
		if strings.HasPrefix(hostPort, "[") && strings.HasSuffix(hostPort, "]") {
			hostPort += ":" + defaultGatewayPort
		} else if !strings.Contains(hostPort, ":") {
			hostPort += ":" + defaultGatewayPort
		}
	}

	host, _, _ := net.SplitHostPort(hostPort)
	scheme := "wss"
	if isLoopbackGatewayHost(host) {
		scheme = "ws"
	}
	return scheme + "://" + hostPort + "/socket"
}

type gatewayProfile struct {
	Address   string `json:"address"`
	TokenFile string `json:"token_file"`
}

type gatewayRequest struct {
	action    string
	address   string
	tokenFile string
}

func settingsPath() string { return filepath.Join(stateDir(), "settings.json") }

// forceLocalDaemon is set by `--local` (or BROOD_LOCAL=1) and makes every
// gateway lookup report "no remote configured" for the rest of the process.
// It is the one-shot escape hatch: a stored profile pointing at a dead daemon
// otherwise blocks every command, including the ones that would fix it.
var forceLocalDaemon bool

func localDaemonForced() bool {
	if forceLocalDaemon {
		return true
	}
	value := strings.TrimSpace(os.Getenv("BROOD_LOCAL"))
	return value == "1" || strings.EqualFold(value, "true")
}

// gatewaySelection preserves remote selection on invalid configuration so a
// broken profile cannot silently fall back to the local daemon.
func gatewaySelection() (profile gatewayProfile, selected bool, err error) {
	if localDaemonForced() {
		return gatewayProfile{}, false, nil
	}
	settings, err := readClientSettings()
	if err != nil {
		return profile, false, err
	}
	if raw, ok := settings["gateway"]; ok {
		selected = true
		if err := json.Unmarshal(raw, &profile); err != nil {
			return profile, true, fmt.Errorf("invalid gateway settings: %w", err)
		}
	}
	if address, ok := os.LookupEnv("BROOD_GATEWAY_ADDRESS"); ok {
		selected = true
		profile.Address = strings.TrimSpace(address)
	}
	if tokenFile, ok := os.LookupEnv("BROOD_GATEWAY_TOKEN_FILE"); ok {
		selected = true
		profile.TokenFile = strings.TrimSpace(tokenFile)
	}
	if !selected {
		return profile, false, nil
	}
	if err := validateGatewayProfile(profile); err != nil {
		return profile, true, err
	}
	return profile, true, nil
}

func validateGatewayProfile(profile gatewayProfile) error {
	endpoint, err := url.Parse(strings.TrimSpace(profile.Address))
	if err != nil || endpoint.Host == "" || endpoint.Scheme == "" {
		return fmt.Errorf("gateway endpoint must be ws:// or wss:// URL ending in /socket")
	}
	if endpoint.Scheme != "ws" && endpoint.Scheme != "wss" {
		return fmt.Errorf("gateway endpoint must use ws:// or wss://")
	}
	if endpoint.Path != "/socket" || endpoint.RawQuery != "" || endpoint.Fragment != "" {
		return fmt.Errorf("gateway endpoint must end in /socket")
	}
	if endpoint.Scheme == "ws" && !isLoopbackGatewayHost(endpoint.Hostname()) && !gatewayInsecureAllowed() {
		return fmt.Errorf("remote gateway requires wss:// (set BROOD_GATEWAY_INSECURE=1 only for development)")
	}
	if strings.TrimSpace(profile.TokenFile) == "" {
		return fmt.Errorf("gateway token file is required")
	}
	if !filepath.IsAbs(profile.TokenFile) {
		return fmt.Errorf("gateway token file must be an absolute path")
	}
	return nil
}

func isLoopbackGatewayHost(host string) bool {
	if strings.EqualFold(strings.TrimSpace(host), "localhost") {
		return true
	}
	ip := net.ParseIP(strings.Trim(host, "[]"))
	return ip != nil && ip.IsLoopback()
}

func gatewayInsecureAllowed() bool {
	value := strings.TrimSpace(os.Getenv("BROOD_GATEWAY_INSECURE"))
	return value == "1" || strings.EqualFold(value, "true")
}

func readGatewayToken(path string) (string, error) {
	contents, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("read gateway token file: %w", err)
	}
	token := strings.TrimSpace(string(contents))
	if token == "" {
		return "", errors.New("gateway token file is blank")
	}
	if len(token) < 32 {
		return "", errors.New("gateway token must be at least 32 bytes")
	}
	return token, nil
}

func readClientSettings() (map[string]json.RawMessage, error) {
	contents, err := os.ReadFile(settingsPath())
	if os.IsNotExist(err) {
		return make(map[string]json.RawMessage), nil
	}
	if err != nil {
		return nil, fmt.Errorf("read client settings: %w", err)
	}
	settings := make(map[string]json.RawMessage)
	if err := json.Unmarshal(contents, &settings); err != nil {
		return nil, fmt.Errorf("parse client settings: %w", err)
	}
	if settings == nil {
		return nil, fmt.Errorf("parse client settings: top level must be an object")
	}
	return settings, nil
}

func writeClientSettings(settings map[string]json.RawMessage) error {
	dir := stateDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	contents, err := json.MarshalIndent(settings, "", "  ")
	if err != nil {
		return err
	}
	contents = append(contents, '\n')
	temporary, err := os.CreateTemp(dir, ".settings-*.tmp")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	if err := temporary.Chmod(0o600); err != nil {
		temporary.Close()
		return err
	}
	if _, err := temporary.Write(contents); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Sync(); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Rename(temporaryPath, settingsPath())
}

func configureGateway(request gatewayRequest) error {
	profile := gatewayProfile{Address: withDefaultGatewayPort(request.address), TokenFile: strings.TrimSpace(request.tokenFile)}
	if err := validateGatewayProfile(profile); err != nil {
		return err
	}
	_, err := readGatewayToken(profile.TokenFile)
	if err != nil {
		return err
	}
	settings, err := readClientSettings()
	if err != nil {
		return err
	}
	encoded, err := json.Marshal(profile)
	if err != nil {
		return err
	}
	settings["gateway"] = encoded
	if err := writeClientSettings(settings); err != nil {
		return fmt.Errorf("write client settings: %w", err)
	}
	return nil
}

func disableGateway() error {
	settings, err := readClientSettings()
	if err != nil {
		return err
	}
	delete(settings, "gateway")
	if err := writeClientSettings(settings); err != nil {
		return fmt.Errorf("write client settings: %w", err)
	}
	return nil
}

// runGatewayCommand connects this terminal to a remote daemon. Reachability is
// proven before the profile is written: a saved profile that cannot connect is
// precisely the state that locks a user out of every other command.
func runGatewayCommand(request gatewayRequest) int {
	if request.action != "configure" {
		return 2
	}
	profile := gatewayProfile{Address: withDefaultGatewayPort(request.address), TokenFile: strings.TrimSpace(request.tokenFile)}
	if err := validateGatewayProfile(profile); err != nil {
		fmt.Fprintln(os.Stderr, "could not connect to the remote daemon:", err)
		return 1
	}
	backend, err := connectGateway(profile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "could not reach the remote daemon at %s: %v\n", profile.Address, err)
		fmt.Fprintln(os.Stderr, "\nNothing was saved, so this terminal still uses the daemon it used before.")
		return 1
	}
	serverVersion := backend.serverVersion
	backend.Close()

	if err := configureGateway(request); err != nil {
		fmt.Fprintln(os.Stderr, "could not save the remote daemon profile:", err)
		return 1
	}
	fmt.Printf("Connected to the remote daemon at %s (server %s).\n", profile.Address, serverVersion)
	fmt.Println("Agents and credentials now live on that daemon, not on this machine.")
	fmt.Println("\nCheck what it can authenticate with:  brood auth status")
	fmt.Println("Go back to the local daemon:          brood daemon local")
	return 0
}
