package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// meshFixture is a representative mesh.status payload: one connected peer, one
// peer still handshaking, and remote agents on two nodes so grouping, sorting,
// and connected-only filtering all have coverage.
func meshFixture() meshStatus {
	return meshStatus{
		Enabled:  true,
		NodeName: "node-alpha",
		Listen:   "0.0.0.0:3032",
		Peers: []meshPeer{
			{Node: "node-beta", Address: "ws://10.0.0.2:3032/mesh", Connected: true, Source: "tailscale"},
			{Node: "", Address: "ws://10.0.0.9:3032/mesh", Connected: false, Source: "config"},
		},
		RemoteAgents: []meshRemoteAgent{
			{ID: "9xAbC", Name: "zeta-worker", Status: "running", Node: "node-beta", Remote: true, Address: "node-beta/9xAbC"},
			{ID: "1yDeF", Name: "beta-worker", Description: "does beta things", Status: "idle", Node: "node-beta", Remote: true, Address: "node-beta/1yDeF"},
			{ID: "2zGhI", Name: "gamma-worker", Status: "idle", Node: "node-gamma", Remote: true, Address: "node-gamma/2zGhI"},
		},
	}
}

func TestParseMeshArgsStatus(t *testing.T) {
	parsed, err := parseArgs([]string{"mesh", "status"})
	if err != nil {
		t.Fatalf("parseArgs: %v", err)
	}
	if parsed.kind != commandMesh || parsed.mesh.action != "status" {
		t.Fatalf("kind/action = %v/%q, want commandMesh/status", parsed.kind, parsed.mesh.action)
	}
}

func TestParseMeshArgsInitDefaultsAndFlags(t *testing.T) {
	bare, err := parseArgs([]string{"mesh", "init"})
	if err != nil {
		t.Fatalf("parseArgs: %v", err)
	}
	if bare.mesh.action != "init" || bare.mesh.token != "" || bare.mesh.port != meshDefaultPort {
		t.Fatalf("bare init = %+v, want action init, no token, default port", bare.mesh)
	}
	if bare.mesh.force {
		t.Fatalf("bare init set force")
	}

	full, err := parseArgs([]string{"mesh", "init", "--token", "tok123", "--port", "4000", "--node", "node-alpha", "--peer", "ws://a:3032/mesh", "--peer", "ws://b:3032/mesh", "--force"})
	if err != nil {
		t.Fatalf("parseArgs: %v", err)
	}
	if full.mesh.token != "tok123" || full.mesh.port != 4000 || full.mesh.node != "node-alpha" || !full.mesh.force {
		t.Fatalf("full init = %+v", full.mesh)
	}
	if want := []string{"ws://a:3032/mesh", "ws://b:3032/mesh"}; !reflect.DeepEqual(full.mesh.peers, want) {
		t.Fatalf("peers = %v, want %v", full.mesh.peers, want)
	}
}

func TestParseMeshArgsUsageErrors(t *testing.T) {
	for _, args := range [][]string{
		{"mesh"},
		{"mesh", "bogus"},
		{"mesh", "status", "--json"},
		{"mesh", "init", "--token"},
		{"mesh", "init", "--token", " "},
		{"mesh", "init", "--peer"},
		{"mesh", "init", "--node"},
		{"mesh", "init", "--port"},
		{"mesh", "init", "--port", "nope"},
		{"mesh", "init", "--port", "0"},
		{"mesh", "init", "--port", "99999"},
		{"mesh", "init", "--unknown", "x"},
		{"mesh", "init", "stray"},
	} {
		if _, err := parseArgs(args); err == nil {
			t.Fatalf("parseArgs(%v) = nil error, want a usage error", args)
		}
	}
}

// --local is a global modifier, so it has to survive in front of mesh too.
func TestParseMeshArgsAcceptsLocalModifier(t *testing.T) {
	parsed, err := parseArgs([]string{"--local", "mesh", "status"})
	if err != nil {
		t.Fatalf("parseArgs: %v", err)
	}
	if !parsed.local || parsed.kind != commandMesh {
		t.Fatalf("parsed = %+v, want local commandMesh", parsed)
	}
}

func readMeshConfig(t *testing.T, path string) meshConfig {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read mesh.json: %v", err)
	}
	var config meshConfig
	if err := json.Unmarshal(raw, &config); err != nil {
		t.Fatalf("decode mesh.json: %v", err)
	}
	return config
}

func TestRunMeshInitWritesConfig(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	t.Setenv("BROOD_STATE_DIR", dir)

	parsed, err := parseArgs([]string{"mesh", "init", "--token", "shared-token", "--port", "4100", "--node", "node-alpha", "--peer", "ws://b:3032/mesh"})
	if err != nil {
		t.Fatalf("parseArgs: %v", err)
	}
	if code := runMeshInit(parsed.mesh); code != 0 {
		t.Fatalf("runMeshInit = %d, want 0", code)
	}

	path := filepath.Join(dir, "mesh.json")
	config := readMeshConfig(t, path)
	if !config.Enabled || config.Token != "shared-token" || config.Node != "node-alpha" || config.Port != 4100 {
		t.Fatalf("config = %+v", config)
	}
	if !config.DiscoverTailscale {
		t.Fatalf("discover_tailscale = false, want true by default")
	}
	if want := []string{"ws://b:3032/mesh"}; !reflect.DeepEqual(config.Peers, want) {
		t.Fatalf("peers = %v, want %v", config.Peers, want)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if mode := info.Mode().Perm(); mode != 0o600 {
		t.Fatalf("mode = %04o, want 0600", mode)
	}
}

func TestRunMeshInitGeneratesDistinctTokens(t *testing.T) {
	tokens := map[string]bool{}
	for i := 0; i < 2; i++ {
		dir := filepath.Join(t.TempDir(), "state")
		t.Setenv("BROOD_STATE_DIR", dir)
		if code := runMeshInit(meshRequest{action: "init", port: meshDefaultPort}); code != 0 {
			t.Fatalf("runMeshInit = %d, want 0", code)
		}
		config := readMeshConfig(t, filepath.Join(dir, "mesh.json"))
		if len(config.Token) != 43 {
			t.Fatalf("generated token %q has length %d, want 43 base64url chars", config.Token, len(config.Token))
		}
		if strings.ContainsAny(config.Token, "+/=") {
			t.Fatalf("token %q is not base64url without padding", config.Token)
		}
		if tokens[config.Token] {
			t.Fatalf("token %q generated twice", config.Token)
		}
		tokens[config.Token] = true
	}
}

func TestRunMeshInitRefusesClobberWithoutForce(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	t.Setenv("BROOD_STATE_DIR", dir)
	if code := runMeshInit(meshRequest{action: "init", token: "first", port: meshDefaultPort}); code != 0 {
		t.Fatalf("first init = %d, want 0", code)
	}
	if code := runMeshInit(meshRequest{action: "init", token: "second", port: meshDefaultPort}); code != 1 {
		t.Fatalf("second init = %d, want 1 (refuses to clobber)", code)
	}
	if config := readMeshConfig(t, filepath.Join(dir, "mesh.json")); config.Token != "first" {
		t.Fatalf("token = %q, want the untouched %q", config.Token, "first")
	}
	if code := runMeshInit(meshRequest{action: "init", token: "second", port: meshDefaultPort, force: true}); code != 0 {
		t.Fatalf("forced init = %d, want 0", code)
	}
	if config := readMeshConfig(t, filepath.Join(dir, "mesh.json")); config.Token != "second" {
		t.Fatalf("token = %q, want %q after --force", config.Token, "second")
	}
	// A pre-existing file keeps its old mode on rewrite, so re-check it.
	info, err := os.Stat(filepath.Join(dir, "mesh.json"))
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if mode := info.Mode().Perm(); mode != 0o600 {
		t.Fatalf("mode after --force = %04o, want 0600", mode)
	}
}

// The report has to carry the token and the second machine's exact command,
// since that pairing is the whole point of init.
func TestMeshInitReportCarriesTokenAndPairingCommand(t *testing.T) {
	report := meshInitReport("/state/mesh.json", meshConfig{Enabled: true, Token: "abc123", Port: 3032, Peers: []string{}})
	if !strings.Contains(report, "abc123") {
		t.Fatalf("report omits the token:\n%s", report)
	}
	if !strings.Contains(report, "brood mesh init --token abc123") {
		t.Fatalf("report omits the pairing command:\n%s", report)
	}
	if !strings.Contains(report, "--peer ws://<this-host>:3032/mesh") {
		t.Fatalf("report omits the fallback peer flag:\n%s", report)
	}
}

func TestMeshStatusReportDisabledPointsAtInit(t *testing.T) {
	report := meshStatusReport(meshStatus{Enabled: false, NodeName: "local"})
	if !strings.Contains(report, "not configured") || !strings.Contains(report, "brood mesh init") {
		t.Fatalf("disabled report = %q", report)
	}
	if strings.Contains(report, "Peers:") {
		t.Fatalf("disabled report should not list peers:\n%s", report)
	}
}

func TestMeshStatusReportRendersPeersAndGroupedAgents(t *testing.T) {
	report := meshStatusReport(meshFixture())
	for _, want := range []string{
		"node-alpha",
		"0.0.0.0:3032",
		"ws://10.0.0.2:3032/mesh  connected  [tailscale]",
		"ws://10.0.0.9:3032/mesh  disconnected  [config]",
		"node-beta/1yDeF · idle · does beta things",
		"node-gamma/2zGhI · idle",
	} {
		if !strings.Contains(report, want) {
			t.Fatalf("report missing %q:\n%s", want, report)
		}
	}
	// Agents are grouped under their node, sorted by name: beta before zeta.
	if strings.Index(report, "node-beta/1yDeF") > strings.Index(report, "node-beta/9xAbC") {
		t.Fatalf("remote agents are not name-sorted:\n%s", report)
	}
	if strings.Index(report, "  node-beta\n") > strings.Index(report, "  node-gamma\n") {
		t.Fatalf("nodes are not sorted:\n%s", report)
	}
}

// A mesh.status response folds into the model through the real protocol entry
// point, which needs the pending request to identify the method.
func TestApplyProtocolFoldsMeshStatusResponse(t *testing.T) {
	m := testModel()
	m.backend.pending = map[string]requestContext{"7": {method: "mesh.status"}}
	payload, err := json.Marshal(meshFixture())
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}

	m.applyProtocol(protocolMessage{Type: "response", ID: "7", Result: payload})

	if !m.mesh.Enabled || m.mesh.NodeName != "node-alpha" || m.mesh.Listen != "0.0.0.0:3032" {
		t.Fatalf("mesh = %+v", m.mesh)
	}
	if len(m.mesh.Peers) != 2 || len(m.mesh.RemoteAgents) != 3 {
		t.Fatalf("peers/agents = %d/%d, want 2/3", len(m.mesh.Peers), len(m.mesh.RemoteAgents))
	}
}

func TestApplyProtocolFoldsMeshChangedEvent(t *testing.T) {
	m := testModel()
	m.mesh = meshFixture()

	changed := meshStatus{
		Enabled:  true,
		NodeName: "node-alpha",
		Listen:   "0.0.0.0:3032",
		Peers:    []meshPeer{{Node: "node-beta", Address: "ws://10.0.0.2:3032/mesh", Connected: false, Source: "tailscale"}},
	}
	m.applyProtocol(protocolMessage{Type: "event", Event: "mesh.changed", Mesh: &changed})

	if len(m.mesh.Peers) != 1 || m.mesh.Peers[0].Connected {
		t.Fatalf("peers = %+v, want one disconnected peer", m.mesh.Peers)
	}
	if len(m.mesh.RemoteAgents) != 0 {
		t.Fatalf("remote agents = %+v, want the event's empty roster", m.mesh.RemoteAgents)
	}
}

// A mesh.changed event with no payload must not blank a known mesh.
func TestApplyProtocolIgnoresMeshChangedWithoutPayload(t *testing.T) {
	m := testModel()
	m.mesh = meshFixture()
	m.applyProtocol(protocolMessage{Type: "event", Event: "mesh.changed"})
	if !m.mesh.Enabled || len(m.mesh.RemoteAgents) != 3 {
		t.Fatalf("mesh was clobbered: %+v", m.mesh)
	}
}

func TestAgentListDataAppendsRemoteHintsWithoutDisturbingSelection(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "a1", Name: "local-one", Status: "idle"}, {ID: "a2", Name: "local-two", Status: "idle"}}
	m.selectedAgent = 1

	before := m.agentListData(time.Now())
	m.mesh = meshFixture()
	after := m.agentListData(time.Now())

	if before.selectedRow != after.selectedRow {
		t.Fatalf("selectedRow moved %d -> %d", before.selectedRow, after.selectedRow)
	}
	if m.selectedAgent != 1 {
		t.Fatalf("selectedAgent = %d, want 1", m.selectedAgent)
	}
	rows := 0
	for _, line := range after.lines {
		if line.kind == agentLineRow {
			rows++
		}
	}
	if rows != 2 {
		t.Fatalf("selectable rows = %d, want only the 2 local agents", rows)
	}
	if !after.lines[after.selectedRow].row.selected || after.lines[after.selectedRow].row.label != "local-two" {
		t.Fatalf("selected row = %+v, want the local agent local-two", after.lines[after.selectedRow])
	}
	// Everything the mesh added is a non-selectable hint, in node order.
	tail := after.lines[len(before.lines):]
	texts := []string{}
	for _, line := range tail {
		if line.kind != agentLineHint {
			t.Fatalf("mesh line %+v is not a hint", line)
		}
		texts = append(texts, line.text)
	}
	want := []string{
		"── node-beta · mesh ──",
		"  node-beta/beta-worker · idle · does beta things",
		"  node-beta/zeta-worker · running",
	}
	if !reflect.DeepEqual(texts, want) {
		t.Fatalf("mesh hints = %#v, want %#v", texts, want)
	}
}

// node-gamma owns a remote agent but has no connected peer, so it must not
// appear in the roster at all.
func TestAgentListDataSkipsDisconnectedAndDisabledMesh(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "a1", Name: "local-one", Status: "idle"}}

	m.mesh = meshFixture()
	data := m.agentListData(time.Now())
	for _, line := range data.lines {
		if strings.Contains(line.text, "node-gamma") {
			t.Fatalf("unconnected node leaked into the roster: %q", line.text)
		}
	}

	disabled := meshFixture()
	disabled.Enabled = false
	m.mesh = disabled
	plain := m.agentListData(time.Now())
	for _, line := range plain.lines {
		if strings.Contains(line.text, "mesh") {
			t.Fatalf("disabled mesh rendered a roster line: %q", line.text)
		}
	}
}
