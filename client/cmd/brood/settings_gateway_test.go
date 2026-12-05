package main

import (
	"errors"
	"io"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

type trackedGatewayConnection struct{ closed bool }

func (c *trackedGatewayConnection) Write(p []byte) (int, error) { return len(p), nil }
func (c *trackedGatewayConnection) Close() error                { c.closed = true; return nil }

func gatewayBackend(remote bool, profile gatewayProfile) (*backend, *trackedGatewayConnection) {
	connection := &trackedGatewayConnection{}
	return &backend{
		stdin:         connection,
		messages:      make(chan protocolMessage, 4),
		pending:       make(map[string]requestContext),
		remote:        remote,
		gateway:       profile,
		serverVersion: "v-test",
	}, connection
}

func preserveGatewaySettingsHooks(t *testing.T) {
	t.Helper()
	connect := connectGatewayForSettings
	local := startLocalBackendForSettings
	configure := configureGatewayForSettings
	disable := disableGatewayForSettings
	t.Cleanup(func() {
		connectGatewayForSettings = connect
		startLocalBackendForSettings = local
		configureGatewayForSettings = configure
		disableGatewayForSettings = disable
	})
}

func TestSettingsShowsOnlyPrimaryGatewayRowWhenLocal(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	m := testModel()
	m.backend, _ = gatewayBackend(false, gatewayProfile{})
	items := settingsItems(m.settingsData())
	if got := items[settingsGateway].detail; got != "Local" {
		t.Fatalf("gateway detail = %q", got)
	}
	if _, ok := items[settingsGatewayChange]; ok {
		t.Fatal("change action shown while local")
	}
	if _, ok := items[settingsGatewayUseLocal]; ok {
		t.Fatal("use-local action shown while local")
	}
}

func TestGatewaySettingsConnectsBeforePersistingAndSwapsOnSuccess(t *testing.T) {
	preserveGatewaySettingsHooks(t)
	old, oldConnection := gatewayBackend(false, gatewayProfile{})
	profile := gatewayProfile{Address: "127.0.0.1:7777", TokenFile: "/tmp/token"}
	candidate, _ := gatewayBackend(true, profile)
	connected := false
	persistedAfterConnect := false
	connectGatewayForSettings = func(got gatewayProfile) (*backend, error) {
		if got != profile {
			t.Fatalf("profile = %+v", got)
		}
		connected = true
		return candidate, nil
	}
	configureGatewayForSettings = func(gatewayRequest) error {
		persistedAfterConnect = connected
		return nil
	}
	m := testModel()
	m.backend = old
	m.showSettings = true
	m.gatewayEditing = true
	msg := m.gatewayConnectCmd(profile)()
	result, ok := msg.(gatewaySwitchMsg)
	if !ok || result.err != nil {
		t.Fatalf("switch result = %#v", msg)
	}
	next, cmd := m.handleGatewaySwitch(result)
	if !persistedAfterConnect || next.backend != candidate || !oldConnection.closed || next.gatewayEditing {
		t.Fatalf("connected=%v backend=%p oldClosed=%v editing=%v", persistedAfterConnect, next.backend, oldConnection.closed, next.gatewayEditing)
	}
	if cmd == nil || !strings.Contains(next.status, profile.Address) {
		t.Fatalf("status=%q cmd=%v", next.status, cmd != nil)
	}
}

func TestGatewaySettingsFailureKeepsCurrentConnectionAndProfile(t *testing.T) {
	preserveGatewaySettingsHooks(t)
	oldProfile := gatewayProfile{Address: "old:7777", TokenFile: "/old/token"}
	old, oldConnection := gatewayBackend(true, oldProfile)
	configureCalled := false
	connectGatewayForSettings = func(gatewayProfile) (*backend, error) {
		return nil, errors.New("authentication failed")
	}
	configureGatewayForSettings = func(gatewayRequest) error {
		configureCalled = true
		return nil
	}
	m := testModel()
	m.backend = old
	m.gatewayEditing = true
	profile := gatewayProfile{Address: "new:7777", TokenFile: "/new/token"}
	result := m.gatewayConnectCmd(profile)().(gatewaySwitchMsg)
	next, cmd := m.handleGatewaySwitch(result)
	if cmd != nil || next.backend != old || oldConnection.closed || configureCalled || !next.gatewayEditing {
		t.Fatalf("backend=%p closed=%v persisted=%v editing=%v cmd=%v", next.backend, oldConnection.closed, configureCalled, next.gatewayEditing, cmd != nil)
	}
	if !strings.Contains(next.gatewayError, "authentication failed") {
		t.Fatalf("error=%q", next.gatewayError)
	}
}

func TestUseLocalFailureKeepsRemoteConnectionAndProfile(t *testing.T) {
	preserveGatewaySettingsHooks(t)
	oldProfile := gatewayProfile{Address: "remote:7777", TokenFile: "/remote/token"}
	old, oldConnection := gatewayBackend(true, oldProfile)
	disableCalled := false
	startLocalBackendForSettings = func() (*backend, error) {
		return nil, errors.New("local unavailable")
	}
	disableGatewayForSettings = func() error {
		disableCalled = true
		return nil
	}
	m := testModel()
	m.backend = old
	msg := m.switchToLocalGatewayCmd()().(gatewaySwitchMsg)
	next, cmd := m.handleGatewaySwitch(msg)
	if cmd != nil || next.backend != old || oldConnection.closed || disableCalled {
		t.Fatalf("backend=%p closed=%v disabled=%v cmd=%v", next.backend, oldConnection.closed, disableCalled, cmd != nil)
	}
}

var _ io.WriteCloser = (*trackedGatewayConnection)(nil)
var _ tea.Msg = gatewaySwitchMsg{}
