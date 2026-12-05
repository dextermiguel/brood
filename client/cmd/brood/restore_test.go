package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestEmulatorResetSequenceDisablesModesTheTUIEnables(t *testing.T) {
	got := emulatorResetSequence()
	for _, sequence := range []string{
		"[?1002l", // cell-motion mouse Brood Agent enables for the wheel
		"[?1006l", // SGR mouse companion
		"[?1049l", // leave alt screen
		"[?2004l", // bracketed paste Bubble Tea enables
		"[?25h",   // show cursor
		"[0m",     // drop leftover SGR so the shell is not styled
	} {
		if !strings.Contains(got, sequence) {
			t.Fatalf("reset sequence missing %q: %q", sequence, got)
		}
	}
	for _, sequence := range []string{"[?1002h", "[?1049h", "[?2004h", "[?25l"} {
		if strings.Contains(got, sequence) {
			t.Fatalf("reset sequence re-enabled %q: %q", sequence, got)
		}
	}
	if !strings.Contains(got, ">4;0m") {
		t.Fatalf("reset sequence missing modifyOtherKeys disable: %q", got)
	}
	for _, sequence := range []string{"[<u", "[>0u"} {
		if strings.Contains(got, sequence) {
			t.Fatalf("reset sequence changed a parent application's keyboard mode with %q: %q", sequence, got)
		}
	}
}

func TestWriteCloseCardResetsEmulatorBeforeTheSummary(t *testing.T) {
	var out bytes.Buffer
	summary := closeSummary([]agentSummary{{ID: "live", Status: "running"}})
	writeCloseCard(&out, summary)
	got := out.String()
	if !strings.HasPrefix(got, emulatorResetSequence()) {
		t.Fatalf("close card must start with the emulator reset, got %q", got)
	}
	if !strings.HasSuffix(got, summary) {
		t.Fatalf("close card must end with the summary, got %q", got)
	}
	if !strings.Contains(got, "1 agent is running.") {
		t.Fatalf("summary missing from close card: %q", got)
	}
}

func TestRestoreEmulatorIsANoopOnNilWriter(t *testing.T) {
	restoreEmulator(nil)
	writeCloseCard(nil, "should not panic")
}
