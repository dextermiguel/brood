package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// meshPeer is one configured or discovered daemon on the mesh. Node is ""
// until that peer completes its handshake, and Connected is then false.
type meshPeer struct {
	Node      string `json:"node"`
	Address   string `json:"address"`
	Connected bool   `json:"connected"`
	Source    string `json:"source"`
}

// meshRemoteAgent is an agent living on another daemon. Address is always
// "<node>/<id>" and is the exact string a user passes to Brood.send/2.
type meshRemoteAgent struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Status      string `json:"status"`
	ProjectRoot string `json:"project_root"`
	Archived    bool   `json:"archived"`
	Node        string `json:"node"`
	Remote      bool   `json:"remote"`
	Address     string `json:"address"`
}

// meshStatus is the mesh.status result and the mesh.changed event payload:
// one shape, decoded verbatim from the daemon's contract.
type meshStatus struct {
	Enabled      bool              `json:"enabled"`
	NodeName     string            `json:"node_name"`
	Listen       string            `json:"listen"`
	Peers        []meshPeer        `json:"peers"`
	RemoteAgents []meshRemoteAgent `json:"remote_agents"`
}

// meshConfig is $BROOD_STATE_DIR/mesh.json. Every key except token is
// optional; the server treats the mesh as enabled when token is non-empty
// and enabled is not false.
type meshConfig struct {
	Enabled           bool     `json:"enabled"`
	Token             string   `json:"token"`
	Node              string   `json:"node,omitempty"`
	Port              int      `json:"port,omitempty"`
	ListenIP          string   `json:"listen_ip,omitempty"`
	Peers             []string `json:"peers"`
	DiscoverTailscale bool     `json:"discover_tailscale"`
}

// meshRequest is the parsed `brood mesh ...` command line.
type meshRequest struct {
	action string // "status" or "init"
	token  string
	port   int
	node   string
	peers  []string
	force  bool
}

const (
	meshDefaultPort = 3032
	meshConfigName  = "mesh.json"
)

// meshConfigPath is where `brood mesh init` writes, and where the daemon on
// this machine reads its mesh configuration from.
func meshConfigPath() string {
	return filepath.Join(stateDir(), meshConfigName)
}

// parseMeshArgs parses everything after `brood mesh`.
func parseMeshArgs(args []string) (command, error) {
	if len(args) == 0 {
		return command{}, fmt.Errorf("mesh requires status or init")
	}
	request := meshRequest{action: args[0]}
	rest := args[1:]

	switch args[0] {
	case "status":
		if len(rest) != 0 {
			return command{}, fmt.Errorf("mesh status takes no arguments")
		}
		return command{kind: commandMesh, mesh: request}, nil

	case "init":
		request.port = meshDefaultPort
		for len(rest) > 0 {
			if rest[0] == "--force" {
				request.force = true
				rest = rest[1:]
				continue
			}
			if !strings.HasPrefix(rest[0], "--") {
				return command{}, fmt.Errorf("unexpected argument %q", rest[0])
			}
			if len(rest) < 2 || strings.TrimSpace(rest[1]) == "" {
				return command{}, fmt.Errorf("%s needs a value", rest[0])
			}
			switch rest[0] {
			case "--token":
				request.token = rest[1]
			case "--node":
				request.node = rest[1]
			case "--peer":
				// Repeatable: a machine may be given several peers to dial.
				request.peers = append(request.peers, rest[1])
			case "--port":
				port, err := strconv.Atoi(rest[1])
				if err != nil || port < 1 || port > 65535 {
					return command{}, fmt.Errorf("--port needs a TCP port number, got %q", rest[1])
				}
				request.port = port
			default:
				return command{}, fmt.Errorf("unknown mesh init option %q", rest[0])
			}
			rest = rest[2:]
		}
		return command{kind: commandMesh, mesh: request}, nil
	}
	return command{}, fmt.Errorf("unknown mesh subcommand %q", args[0])
}

// generateMeshToken mints the shared secret two daemons authenticate with:
// 32 cryptographically random bytes, base64url without padding (43 chars).
func generateMeshToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

// runMeshInit writes mesh.json. It never talks to a daemon: a machine has to
// be able to configure its mesh before (or without) one running.
func runMeshInit(request meshRequest) int {
	path := meshConfigPath()
	if !request.force {
		if _, err := os.Stat(path); err == nil {
			fmt.Fprintf(os.Stderr, "brood mesh init: %s already exists; pass --force to overwrite it\n", path)
			return 1
		}
	}
	token := strings.TrimSpace(request.token)
	if token == "" {
		generated, err := generateMeshToken()
		if err != nil {
			fmt.Fprintln(os.Stderr, "brood mesh init: could not generate a token:", err)
			return 1
		}
		token = generated
	}
	port := request.port
	if port == 0 {
		port = meshDefaultPort
	}
	config := meshConfig{
		Enabled:           true,
		Token:             token,
		Node:              request.node,
		Port:              port,
		Peers:             request.peers,
		DiscoverTailscale: true,
	}
	if config.Peers == nil {
		config.Peers = []string{}
	}
	encoded, err := json.MarshalIndent(config, "", "  ")
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh init:", err)
		return 1
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh init:", err)
		return 1
	}
	// The token is a full-trust credential for this daemon: owner-only, and
	// re-chmodded because an existing file keeps its old mode on rewrite.
	if err := os.WriteFile(path, append(encoded, '\n'), 0o600); err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh init:", err)
		return 1
	}
	if err := os.Chmod(path, 0o600); err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh init:", err)
		return 1
	}
	fmt.Print(meshInitReport(path, config))
	return 0
}

// meshInitReport is what the user reads after init: the token, and the exact
// one-liner to run on the second machine.
func meshInitReport(path string, config meshConfig) string {
	var out strings.Builder
	fmt.Fprintf(&out, "Wrote %s (mode 0600)\n", path)
	fmt.Fprintf(&out, "  token: %s\n", config.Token)
	if config.Node != "" {
		fmt.Fprintf(&out, "  node:  %s\n", config.Node)
	}
	fmt.Fprintf(&out, "  port:  %d\n", config.Port)
	for _, peer := range config.Peers {
		fmt.Fprintf(&out, "  peer:  %s\n", peer)
	}
	out.WriteString("\nRun this on the second machine:\n")
	fmt.Fprintf(&out, "  brood mesh init --token %s\n", config.Token)
	fmt.Fprintf(&out, "\nAdd --peer ws://<this-host>:%d/mesh to that command only if\n", config.Port)
	out.WriteString("Tailscale discovery is unavailable on either machine.\n")
	out.WriteString("Then relaunch the daemon on both machines so it reads mesh.json.\n")
	return out.String()
}

// runMeshStatus asks the selected daemon — local or remote — for its mesh.
func runMeshStatus(b *backend) int {
	raw, err := b.call("mesh.status", nil, 15*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh status:", err)
		return 1
	}
	var status meshStatus
	if err := json.Unmarshal(raw, &status); err != nil {
		fmt.Fprintln(os.Stderr, "brood mesh status:", err)
		return 1
	}
	fmt.Print(meshStatusReport(status))
	return 0
}

// meshStatusReport renders a mesh.status result for a terminal. Pure, so the
// report is testable without a daemon.
func meshStatusReport(status meshStatus) string {
	var out strings.Builder
	if !status.Enabled {
		out.WriteString("Mesh is not configured on this daemon.\n")
		if status.NodeName != "" {
			fmt.Fprintf(&out, "  node: %s (local only)\n", status.NodeName)
		}
		out.WriteString("\nRun `brood mesh init` to generate a token and enable it.\n")
		return out.String()
	}
	fmt.Fprintf(&out, "Mesh enabled\n  node:   %s\n", status.NodeName)
	listen := status.Listen
	if listen == "" {
		listen = "(not listening)"
	}
	fmt.Fprintf(&out, "  listen: %s\n", listen)

	out.WriteString("\nPeers:\n")
	if len(status.Peers) == 0 {
		out.WriteString("  (none configured)\n")
	}
	for _, peer := range meshSortedPeers(status.Peers) {
		state := "disconnected"
		if peer.Connected {
			state = "connected"
		}
		name := peer.Node
		if name == "" {
			name = "(handshaking)"
		}
		fmt.Fprintf(&out, "  %s  %s  %s  [%s]\n", name, peer.Address, state, peer.Source)
	}

	out.WriteString("\nRemote agents:\n")
	if len(status.RemoteAgents) == 0 {
		out.WriteString("  (none)\n")
	}
	for _, node := range meshNodeNames(status.RemoteAgents) {
		fmt.Fprintf(&out, "  %s\n", node)
		for _, agent := range meshAgentsOn(status.RemoteAgents, node) {
			line := fmt.Sprintf("    %s · %s", agent.Address, agent.Status)
			if agent.Description != "" {
				line += " · " + agent.Description
			}
			out.WriteString(line + "\n")
		}
	}
	return out.String()
}

// meshSortedPeers orders peers deterministically: named peers by node first,
// then still-handshaking ones by address.
func meshSortedPeers(peers []meshPeer) []meshPeer {
	sorted := make([]meshPeer, len(peers))
	copy(sorted, peers)
	sort.SliceStable(sorted, func(i, j int) bool {
		if sorted[i].Node != sorted[j].Node {
			if sorted[i].Node == "" || sorted[j].Node == "" {
				return sorted[j].Node == ""
			}
			return sorted[i].Node < sorted[j].Node
		}
		return sorted[i].Address < sorted[j].Address
	})
	return sorted
}

// meshNodeNames lists the nodes that own at least one remote agent, sorted.
func meshNodeNames(agents []meshRemoteAgent) []string {
	seen := map[string]bool{}
	names := []string{}
	for _, agent := range agents {
		if seen[agent.Node] {
			continue
		}
		seen[agent.Node] = true
		names = append(names, agent.Node)
	}
	sort.Strings(names)
	return names
}

// meshAgentsOn is one node's remote agents, sorted by display name so the
// roster and the CLI report never reorder between refreshes.
func meshAgentsOn(agents []meshRemoteAgent, node string) []meshRemoteAgent {
	picked := []meshRemoteAgent{}
	for _, agent := range agents {
		if agent.Node == node {
			picked = append(picked, agent)
		}
	}
	sort.SliceStable(picked, func(i, j int) bool {
		left, right := meshAgentLabel(picked[i]), meshAgentLabel(picked[j])
		if left != right {
			return left < right
		}
		return picked[i].ID < picked[j].ID
	})
	return picked
}

// meshAgentLabel is a remote agent's display name, falling back to its id.
func meshAgentLabel(agent meshRemoteAgent) string {
	if agent.Name != "" {
		return agent.Name
	}
	return agent.ID
}

// connectedNodes is the set of handshake-complete peer node names, sorted.
func (status meshStatus) connectedNodes() []string {
	names := []string{}
	seen := map[string]bool{}
	for _, peer := range status.Peers {
		if !peer.Connected || peer.Node == "" || seen[peer.Node] {
			continue
		}
		seen[peer.Node] = true
		names = append(names, peer.Node)
	}
	sort.Strings(names)
	return names
}

// rosterLines are the roster's informational tail: one header per connected
// node and one line per remote agent on it. They are hints, never rows — a
// remote agent is not selectable and must not perturb local selection.
func (status meshStatus) rosterLines() []agentListLine {
	if !status.Enabled {
		return nil
	}
	lines := []agentListLine{}
	for _, node := range status.connectedNodes() {
		lines = append(lines, agentListLine{kind: agentLineHint, text: "── " + node + " · mesh ──"})
		for _, agent := range meshAgentsOn(status.RemoteAgents, node) {
			text := fmt.Sprintf("  %s/%s · %s", node, meshAgentLabel(agent), agent.Status)
			if agent.Description != "" {
				text += " · " + agent.Description
			}
			lines = append(lines, agentListLine{kind: agentLineHint, text: text})
		}
	}
	return lines
}

// applyMeshStatus folds a mesh.status response into the model. Decoded on its
// own, like board.snapshot, so the mesh contract stays in one place.
func (m *model) applyMeshStatus(raw json.RawMessage) {
	var status meshStatus
	if err := jsonUnmarshal(raw, &status); err != nil {
		m.status = err.Error()
		return
	}
	changed := meshRemoteNamesChanged(m.mesh, status)
	m.mesh = status
	if changed {
		m.invalidateTranscriptNames()
	}
}
