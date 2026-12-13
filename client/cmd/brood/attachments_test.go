package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

var pngFixture = append([]byte("\x89PNG\r\n\x1a\n"), []byte("fixture-bytes")...)

func writeFixture(t *testing.T, name string, data []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

// attachModel is a recording model ready for composer input: an agent is
// attached and nothing is loading.
func attachModel(t *testing.T) (model, *recordingWriter) {
	t.Helper()
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = false
	return m, writer
}

func pasteBatch(text string) tea.KeyMsg {
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(text), Paste: true}
}

func TestPastedImagePathBecomesChipAndUploads(t *testing.T) {
	path := writeFixture(t, "shot.png", pngFixture)
	m, writer := attachModel(t)

	updated, cmd := m.Update(pasteBatch(path + "\n"))
	got := applyCmds(updated.(model), cmd)

	if got.composer.Value() != "[Image #1] " {
		t.Fatalf("expected inline image token in composer, got %q", got.composer.Value())
	}
	if got.attachmentRows() != 0 {
		t.Fatalf("inline image token must not reserve floating attachment strip rows, got %d", got.attachmentRows())
	}
	if len(got.pendingAttachments) != 1 || got.pendingAttachments[0].name != "shot.png" || got.pendingAttachments[0].token != "[Image #1]" || !got.pendingAttachments[0].uploading {
		t.Fatalf("pending attachments = %#v, want one uploading shot.png with [Image #1]", got.pendingAttachments)
	}
	request := writer.requested("conversation.attach")
	if request == "" || !strings.Contains(request, `"name":"shot.png"`) || !strings.Contains(request, `"agent_id":"agent-1"`) {
		t.Fatalf("conversation.attach request = %q", request)
	}
}

func TestPastedProseInsertsTextWithoutChips(t *testing.T) {
	m, writer := attachModel(t)

	updated, cmd := m.Update(pasteBatch("please review the login flow"))
	got := updated.(model)
	runCmd(cmd)

	if got.composer.Value() != "please review the login flow" {
		t.Fatalf("composer = %q, want the pasted prose", got.composer.Value())
	}
	if len(got.pendingAttachments) != 0 {
		t.Fatalf("prose paste staged chips: %#v", got.pendingAttachments)
	}
	if writer.requested("conversation.attach") != "" {
		t.Fatal("prose paste must not upload anything")
	}
}

func TestPastedQuotedAndFileURIPathsAreDetected(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "my shot.png")
	if err := os.WriteFile(path, pngFixture, 0o644); err != nil {
		t.Fatal(err)
	}

	for _, spelling := range []string{
		"'" + path + "'",
		`"` + path + `"`,
		strings.ReplaceAll(path, " ", `\ `),
		"file://" + strings.ReplaceAll(path, " ", "%20"),
	} {
		paths := parsePastedPaths(spelling)
		if len(paths) != 1 || paths[0] != path {
			t.Fatalf("parsePastedPaths(%q) = %#v, want [%q]", spelling, paths, path)
		}
	}
	if paths := parsePastedPaths(filepath.Join(dir, "missing.png")); paths != nil {
		t.Fatalf("a missing file is not a path list: %#v", paths)
	}
}

func TestCtrlVWithClipboardImageAttachesChip(t *testing.T) {
	previous := readClipboardImage
	readClipboardImage = func() []byte { return pngFixture }
	defer func() { readClipboardImage = previous }()

	m, writer := attachModel(t)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlV})
	got := applyCmds(updated.(model), cmd)

	if len(got.pendingAttachments) != 1 || got.pendingAttachments[0].kind != "image" {
		t.Fatalf("pending chips = %#v, want one pasted image", got.pendingAttachments)
	}
	if request := writer.requested("conversation.attach"); !strings.Contains(request, `"name":"clipboard.png"`) {
		t.Fatalf("conversation.attach request = %q", request)
	}
	if got.composer.Value() != "[Image #1] " {
		t.Fatalf("image paste should insert inline [Image #1] token, got %q", got.composer.Value())
	}
}

func TestCtrlVWithoutImageFallsBackToClipboardText(t *testing.T) {
	previousImage, previousText := readClipboardImage, readClipboardText
	readClipboardImage = func() []byte { return nil }
	readClipboardText = func() (string, error) { return "pasted words", nil }
	defer func() { readClipboardImage, readClipboardText = previousImage, previousText }()

	m, writer := attachModel(t)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlV})
	got := applyCmds(updated.(model), cmd)

	if got.composer.Value() != "pasted words" {
		t.Fatalf("composer = %q, want clipboard text fallback", got.composer.Value())
	}
	if len(got.pendingAttachments) != 0 || writer.requested("conversation.attach") != "" {
		t.Fatalf("text fallback staged an attachment: %#v", got.pendingAttachments)
	}
}

func TestAttachResponseCompletesChipAndSendCarriesAttachments(t *testing.T) {
	m, writer := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "shot.png", kind: "image", mediaType: "image/png", bytes: 21, uploading: true}}

	result, _ := json.Marshal(map[string]any{
		"path": "/state/attachments/agent-1/abc.png", "media_type": "image/png", "sha256": "abc", "bytes": 21,
	})
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "conversation.attach", attachName: "shot.png"})
	if chip := m.pendingAttachments[0]; chip.uploading || chip.path != "/state/attachments/agent-1/abc.png" || chip.sha256 != "abc" {
		t.Fatalf("chip after upload response = %#v", chip)
	}
	if view := m.renderAttachmentChips(); view != "" {
		t.Fatalf("floating chip strip should be empty, got %q", view)
	}

	m.pendingAttachments[0].token = "[Image #1]"
	m.composer.SetValue("[Image #1] look at this")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	runCmd(cmd)

	request := writer.requested("conversation.send")
	if !strings.Contains(request, `"attachments":[{`) ||
		!strings.Contains(request, `"path":"/state/attachments/agent-1/abc.png"`) ||
		!strings.Contains(request, `"sha256":"abc"`) {
		t.Fatalf("conversation.send request = %q, want attachment metadata", request)
	}
	if len(got.pendingAttachments) != 0 {
		t.Fatalf("chips must clear after send: %#v", got.pendingAttachments)
	}
}

func TestSendWaitsForAnUnfinishedUpload(t *testing.T) {
	m, writer := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "shot.png", kind: "image", uploading: true}}
	m.composer.SetValue("go")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	runCmd(cmd)

	if writer.requested("conversation.send") != "" {
		t.Fatal("send must wait for the upload's metadata")
	}
	if len(got.pendingAttachments) != 1 || got.composer.Value() != "go" {
		t.Fatalf("draft/chips must survive the refused send: %q %#v", got.composer.Value(), got.pendingAttachments)
	}
	if !strings.Contains(got.status, "uploading") {
		t.Fatalf("status = %q, want an uploading notice", got.status)
	}
}

func TestFailedUploadDropsChipAndSurfacesError(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "huge.png", kind: "image", uploading: true}}

	result, _ := json.Marshal(map[string]any{"error": "huge.png is 999 bytes; images over 5 bytes are not accepted"})
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "conversation.attach", attachName: "huge.png"})

	if len(m.pendingAttachments) != 0 {
		t.Fatalf("refused chip must drop: %#v", m.pendingAttachments)
	}
	if !strings.Contains(m.status, "not accepted") {
		t.Fatalf("status = %q, want the server's rejection", m.status)
	}
}

func TestPastedTextFilePathInsertsReferenceWithoutAttaching(t *testing.T) {
	path := writeFixture(t, "notes.txt", []byte("first line\nsecond line\n"))
	m, writer := attachModel(t)

	updated, cmd := m.Update(pasteBatch(path))
	got := updated.(model)
	runCmd(cmd)

	if got.composer.Value() != path {
		t.Fatalf("composer = %q, want path reference %q", got.composer.Value(), path)
	}
	if len(got.pendingAttachments) != 0 {
		t.Fatalf("text file paste staged chips: %#v, want none", got.pendingAttachments)
	}
	if writer.requested("conversation.attach") != "" {
		t.Fatal("text file paste must not upload anything")
	}

	got.composer.SetValue("look at " + path)
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := updated.(model)
	runCmd(cmd)

	request := writer.requested("conversation.send")
	if !strings.Contains(request, "look at "+path) || strings.Contains(request, "first line") {
		t.Fatalf("conversation.send request = %q, want path reference without inlined file contents", request)
	}
	if len(sent.pendingAttachments) != 0 {
		t.Fatalf("chips after send: %#v", sent.pendingAttachments)
	}
}

func TestCtrlVWithFilePathPastesTextReferenceWithoutAttaching(t *testing.T) {
	path := writeFixture(t, "notes.txt", []byte("first line\nsecond line\n"))
	previousImage, previousText := readClipboardImage, readClipboardText
	readClipboardImage = func() []byte { return nil }
	readClipboardText = func() (string, error) { return path, nil }
	defer func() { readClipboardImage, readClipboardText = previousImage, previousText }()

	m, writer := attachModel(t)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlV})
	got := applyCmds(updated.(model), cmd)

	if got.composer.Value() != path {
		t.Fatalf("composer = %q, want clipboard file path text reference", got.composer.Value())
	}
	if len(got.pendingAttachments) != 0 || writer.requested("conversation.attach") != "" {
		t.Fatalf("path paste staged an attachment: %#v", got.pendingAttachments)
	}
}

func TestUnsupportedAndOversizeAttachmentsSurfaceErrors(t *testing.T) {
	binary := writeFixture(t, "blob.bin", []byte{0x00, 0x01, 0x02, 0xFF, 0x00})
	m, writer := attachModel(t)
	m = applyCmds(m, m.attachFile(binary))
	if writer.requested("conversation.attach") != "" {
		t.Fatal("unsupported binary must not upload")
	}
	if len(m.pendingAttachments) != 0 || !strings.Contains(m.status, "only images") {
		t.Fatalf("binary attach: chips=%#v status=%q", m.pendingAttachments, m.status)
	}

	textDoc := writeFixture(t, "notes.txt", []byte("plain text document"))
	m.status = ""
	m = applyCmds(m, m.attachFile(textDoc))
	if writer.requested("conversation.attach") != "" {
		t.Fatal("text doc must not upload")
	}
	if len(m.pendingAttachments) != 0 || !strings.Contains(m.status, "only images") {
		t.Fatalf("text doc attach: chips=%#v status=%q", m.pendingAttachments, m.status)
	}

	m.status = ""
	m = applyCmds(m, m.attachFile(filepath.Join(t.TempDir(), "missing.png")))
	if writer.requested("conversation.attach") != "" {
		t.Fatal("a missing file must not upload")
	}
	if !strings.Contains(m.status, "Cannot attach missing.png") {
		t.Fatalf("missing file status = %q", m.status)
	}
}

func TestBackspaceOnEmptyComposerRemovesNewestChip(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{
		{name: "a.png", kind: "image", path: "/x/a.png"},
		{name: "b.png", kind: "image", path: "/x/b.png"},
	}

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	got := updated.(model)
	if len(got.pendingAttachments) != 1 || got.pendingAttachments[0].name != "a.png" {
		t.Fatalf("chips after backspace = %#v", got.pendingAttachments)
	}
	if !strings.Contains(got.status, "b.png") {
		t.Fatalf("status = %q, want removal notice", got.status)
	}
}

func TestBackspaceAtStartRemovesChipWithoutErasingDraft(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "shot.png", kind: "image", path: "/x/shot.png"}}
	m.composer.SetValue("keep this")
	m.composer.SetCursor(0)

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	got := updated.(model)
	if len(got.pendingAttachments) != 0 {
		t.Fatalf("chip should drop at cursor 0, still %#v", got.pendingAttachments)
	}
	if got.composer.Value() != "keep this" {
		t.Fatalf("draft = %q, want it left intact", got.composer.Value())
	}
}

func TestBackspaceInsideDraftDoesNotRemoveChip(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "shot.png", kind: "image", path: "/x/shot.png"}}
	m.composer.SetValue("hello")
	m.composer.SetCursor(5)

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	got := updated.(model)
	if len(got.pendingAttachments) != 1 {
		t.Fatalf("mid-draft backspace removed the chip: %#v", got.pendingAttachments)
	}
	if got.composer.Value() != "hell" {
		t.Fatalf("composer = %q, want one character deleted", got.composer.Value())
	}
}

func TestInlineImageTokenAtomicBackspaceAndSendStripping(t *testing.T) {
	m, writer := attachModel(t)
	m.pendingAttachments = []pendingAttachment{
		{token: "[Image #1]", name: "keep.png", kind: "image", path: "/x/keep.png", mediaType: "image/png", bytes: 12},
		{token: "[Image #2]", name: "drop.png", kind: "image", path: "/x/drop.png", mediaType: "image/png", bytes: 12},
	}
	m.composer.SetValue("[Image #1] [Image #2]")
	m.composer.CursorEnd()

	// Single backspace at the end of [Image #2] deletes the whole token atomically
	// and drops its attachment from pendingAttachments.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	got := updated.(model)
	if got.composer.Value() != "[Image #1] " {
		t.Fatalf("composer after atomic backspace = %q, want %q", got.composer.Value(), "[Image #1] ")
	}
	if len(got.pendingAttachments) != 1 || got.pendingAttachments[0].name != "keep.png" {
		t.Fatalf("pendingAttachments after deleting [Image #2] = %#v", got.pendingAttachments)
	}

	// Sending with only [Image #1] strips the placeholder token and sends the attachment.
	sentModel, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := sentModel.(model)
	runCmd(cmd)
	req := writer.requested("conversation.send")
	if !strings.Contains(req, `"text":""`) || !strings.Contains(req, `"path":"/x/keep.png"`) {
		t.Fatalf("image-only send request = %q", req)
	}
	if strings.Contains(req, "[Image #1]") {
		t.Fatalf("placeholder token leaked into send request: %q", req)
	}
	if len(sent.pendingAttachments) != 0 || sent.composer.Value() != "" {
		t.Fatalf("composer/attachments did not reset after send: %q %#v", sent.composer.Value(), sent.pendingAttachments)
	}
}

func TestLargePasteInsertsInlineTokenAndExpandsOnSend(t *testing.T) {
	m, writer := attachModel(t)
	large := "line1\nline2\nline3\nline4\nline5\nline6"

	updated, _ := m.Update(pasteBatch(large))
	got := updated.(model)
	if got.composer.Value() != "[Pasted text #1 +6 lines] " {
		t.Fatalf("large paste composer = %q, want [Pasted text #1 +6 lines] ", got.composer.Value())
	}

	got.composer.InsertString("please review")
	sentModel, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := sentModel.(model)
	runCmd(cmd)

	req := writer.requested("conversation.send")
	if !strings.Contains(req, "line1\\nline2\\nline3\\nline4\\nline5\\nline6 please review") {
		t.Fatalf("expanded paste missing from send request: %q", req)
	}
	if len(sent.pastedBlocks) != 0 || sent.nextPasteToken != 0 {
		t.Fatalf("pastedBlocks did not reset after send: %#v", sent.pastedBlocks)
	}
}

func TestConversationGetUserAttachmentsDecodeAndRenderBadges(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.loading = false
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"

	payload, _ := json.Marshal(map[string]any{
		"conversation": map[string]any{
			"agent_id": "agent-1",
			"messages": []map[string]any{
				{
					"role": "user",
					"text": "check this screenshot",
					"attachments": []map[string]any{
						{"path": "/state/attachments/agent-1/shot.png", "media_type": "image/png", "sha256": "abc", "bytes": 33792},
					},
				},
				{
					"role": "user",
					"text": "",
					"attachments": []map[string]any{
						{"path": "/state/attachments/agent-1/only.png", "media_type": "image/png", "sha256": "def"},
					},
				},
			},
		},
	})
	m.applyResponse(protocolMessage{Result: payload}, requestContext{method: "conversation.get", agentID: "agent-1"})
	m.resize()
	m.refreshConversation()

	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "check this screenshot") || !strings.Contains(view, "[Image · shot.png (33.0KB)]") {
		t.Fatalf("user message with text+attachment missing badge:\n%s", view)
	}
	if !strings.Contains(view, "❯ [Image · only.png]") {
		t.Fatalf("image-only user message missing badge:\n%s", view)
	}
}

func TestAttachProtocolResponseSettlesChip(t *testing.T) {
	m, writer := attachModel(t)
	runCmd(m.attachImageBytes("shot.png", "image/png", pngFixture))

	line := writer.requested("conversation.attach")
	if line == "" {
		t.Fatal("expected a conversation.attach request")
	}
	var sent struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal([]byte(line), &sent); err != nil || sent.ID == "" {
		t.Fatalf("attach request %q: %v", line, err)
	}

	result, _ := json.Marshal(map[string]any{
		"path": "/state/attachments/agent-1/abc.png", "media_type": "image/png", "sha256": "abc", "bytes": len(pngFixture),
	})
	m.applyProtocol(protocolMessage{Type: "response", ID: sent.ID, Result: result})
	if len(m.pendingAttachments) != 1 {
		t.Fatalf("chips = %#v", m.pendingAttachments)
	}
	if chip := m.pendingAttachments[0]; chip.uploading || chip.path == "" || chip.sha256 != "abc" {
		t.Fatalf("chip did not settle through applyProtocol: %#v", chip)
	}
}

func TestUncorrelatedAttachResponseStillSettlesChip(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{{name: "shot.png", kind: "image", mediaType: "image/png", bytes: 21, uploading: true}}

	result, _ := json.Marshal(map[string]any{
		"path": "/state/attachments/agent-1/abc.png", "media_type": "image/png", "sha256": "abc", "bytes": 21,
	})
	m.applyProtocol(protocolMessage{Type: "response", ID: "missing", Result: result})
	if chip := m.pendingAttachments[0]; chip.uploading || chip.path == "" {
		t.Fatalf("uncorrelated attach result must still settle: %#v", chip)
	}
}

func TestDisconnectDropsUploadingChips(t *testing.T) {
	m, _ := attachModel(t)
	m.pendingAttachments = []pendingAttachment{
		{name: "done.png", kind: "image", path: "/x/done.png"},
		{name: "shot.png", kind: "image", uploading: true},
	}
	m.applyProtocol(protocolMessage{Type: "error", Event: "backend.exited", Error: "Elixir backend stopped"})
	if len(m.pendingAttachments) != 1 || m.pendingAttachments[0].name != "done.png" {
		t.Fatalf("only the finished chip should survive disconnect: %#v", m.pendingAttachments)
	}
	if !strings.Contains(m.status, "uploading") && !strings.Contains(m.status, "attach") {
		t.Fatalf("status = %q, want an upload-lost notice", m.status)
	}
}

func chipScreenPos(t *testing.T, m model, needle string) (row, col int) {
	t.Helper()
	lines := strings.Split(xansi.Strip(m.View()), "\n")
	for y, line := range lines {
		if idx := strings.Index(line, needle); idx >= 0 {
			return y, idx + framePadX
		}
	}
	t.Fatalf("chip %q not found in view:\n%s", needle, strings.Join(lines, "\n"))
	return 0, 0
}

// A stale Wayland socket (SSH session, dead compositor) makes wl-paste block
// forever. Ctrl+V runs on the synchronous update loop, so an unbounded helper
// froze the whole terminal: the probe must return on its deadline instead.
func TestClipboardHelperReturnsAtItsDeadline(t *testing.T) {
	started := time.Now()
	if _, err := runClipboardCommand(80*time.Millisecond, "sleep", "20"); err == nil {
		t.Fatal("a helper past its deadline must report an error")
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("clipboard helper blocked for %s past its deadline", elapsed)
	}
}

func TestCtrlVWithHangingClipboardStaysResponsive(t *testing.T) {
	previousImage, previousReader, previousTimeout := readClipboardImage, clipboardTextReader, clipboardTimeout
	defer func() {
		readClipboardImage, clipboardTextReader, clipboardTimeout = previousImage, previousReader, previousTimeout
	}()
	clipboardTimeout = 60 * time.Millisecond
	readClipboardImage = func() []byte { return nil }
	release := make(chan struct{})
	finished := make(chan struct{})
	defer func() {
		close(release)
		<-finished
	}()
	clipboardTextReader = func() (string, error) {
		defer close(finished)
		<-release
		return "never arrives", nil
	}

	m, writer := attachModel(t)
	done := make(chan model, 1)
	go func() {
		updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlV})
		runCmd(cmd)
		done <- updated.(model)
	}()

	select {
	case got := <-done:
		if got.composer.Value() != "" {
			t.Fatalf("composer = %q, want nothing inserted from a hung clipboard", got.composer.Value())
		}
		if len(got.pendingAttachments) != 0 {
			t.Fatalf("pending chips = %#v, want none", got.pendingAttachments)
		}
		if !strings.Contains(got.status, "clipboard") {
			t.Fatalf("status = %q, want an explanation naming the clipboard", got.status)
		}
		if writer.requested("conversation.attach") != "" {
			t.Fatal("a hung clipboard must not upload anything")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Ctrl+V blocked the update loop on a hung clipboard helper")
	}
}

// An empty clipboard used to be a silent no-op, which reads as "attachments
// are broken" — especially over SSH, where the user's clipboard is on another
// machine entirely.
func TestCtrlVWithNothingOnClipboardExplainsWhy(t *testing.T) {
	previousImage, previousText := readClipboardImage, readClipboardText
	defer func() { readClipboardImage, readClipboardText = previousImage, previousText }()
	readClipboardImage = func() []byte { return nil }
	readClipboardText = func() (string, error) { return "", errors.New("no clipboard helper") }

	m, _ := attachModel(t)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlV})
	got := applyCmds(updated.(model), cmd)

	if len(got.pendingAttachments) != 0 {
		t.Fatalf("pending chips = %#v, want none", got.pendingAttachments)
	}
	if !strings.Contains(got.status, "clipboard") || !strings.Contains(strings.ToLower(got.status), "remote") {
		t.Fatalf("status = %q, want a remote-clipboard explanation", got.status)
	}
}

// boundedClipboardText is the fallback the composer uses for text pastes; it
// must degrade to "nothing to paste" rather than wedge on a stuck helper.
func TestBoundedClipboardTextTimesOut(t *testing.T) {
	previousReader, previousTimeout := clipboardTextReader, clipboardTimeout
	defer func() { clipboardTextReader, clipboardTimeout = previousReader, previousTimeout }()
	clipboardTimeout = 50 * time.Millisecond
	release := make(chan struct{})
	finished := make(chan struct{})
	defer func() {
		close(release)
		<-finished
	}()
	clipboardTextReader = func() (string, error) {
		defer close(finished)
		<-release
		return "late", nil
	}

	text, err := boundedClipboardText()
	if err == nil || text != "" {
		t.Fatalf("boundedClipboardText() = %q, %v; want a timeout error", text, err)
	}
}

// A display-server helper with no server to talk to must not be run at all:
// a stale Wayland socket makes wl-paste block until its deadline, so every
// Ctrl+V in an SSH session would pay a full timeout for a clipboard it can
// never read.
func TestClipboardProbeSkipsUnreachableDisplayHelpers(t *testing.T) {
	t.Setenv("WAYLAND_DISPLAY", "")
	t.Setenv("DISPLAY", "")

	start := time.Now()
	if data := probeClipboardImage(); data != nil {
		t.Fatalf("probe returned %d bytes without a reachable display server", len(data))
	}
	if elapsed := time.Since(start); elapsed >= clipboardTimeout {
		t.Fatalf("probe waited %s on unreachable helpers; expected an immediate skip", elapsed)
	}
}

func TestClipboardHelpersBecomeReachableWithADisplay(t *testing.T) {
	t.Setenv("WAYLAND_DISPLAY", "wayland-0")
	t.Setenv("DISPLAY", ":0")

	for _, name := range []string{"wl-paste", "xclip"} {
		if !clipboardHelperReachable(name) {
			t.Fatalf("%s must be attempted when its display server is present", name)
		}
	}
}

func TestAttachmentErrorRendersInlineAboveComposer(t *testing.T) {
	m, _ := attachModel(t)
	m.attachmentError = "Cannot attach file.png: 20MB exceeds 10MB limit"
	view := xansi.Strip(m.renderAttachmentChips())
	if !strings.Contains(view, "Cannot attach file.png") {
		t.Fatalf("attachment error missing from chip line: %q", view)
	}
	if m.attachmentRows() != 1 {
		t.Fatalf("attachment error must reserve 1 row above composer, got %d", m.attachmentRows())
	}
	updated, _, _ := m.handleKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'h'}})
	if updated.attachmentError != "" {
		t.Fatalf("typing should clear attachment error, got %q", updated.attachmentError)
	}
}
func TestLargePasteWithTrailingNewlineReconcilesQueuedEchoWithoutDuplicating(t *testing.T) {
	m, writer := attachModel(t)
	m.loading = true
	m.generationStarted = time.Now()
	pasted := "  ## 1. The game\r\n\r\nline2\r\nline3\r\nline4\r\nline5\r\n"
	wantTrimmed := "## 1. The game\n\nline2\nline3\nline4\nline5"

	updated, _ := m.Update(pasteBatch(pasted))
	sentModel, cmd := updated.(model).Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := sentModel.(model)
	runCmd(cmd)

	if len(sent.queuedInbox) != 1 {
		t.Fatalf("optimistic queuedInbox len = %d, want 1", len(sent.queuedInbox))
	}
	if sent.queuedInbox[0].body != wantTrimmed {
		t.Fatalf("optimistic queued body = %q, want %q", sent.queuedInbox[0].body, wantTrimmed)
	}
	if req := writer.requested("conversation.send"); !strings.Contains(req, "## 1. The game\\n\\nline2\\nline3\\nline4\\nline5") || strings.Contains(req, "\\r") {
		t.Fatalf("unexpected conversation.send payload: %q", req)
	}

	// Server trims outbound text (dispatch.ex String.trim/1) and echoes inbox.queued.
	sent.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    sent.activeAgentID,
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Text: wantTrimmed},
	})
	if len(sent.queuedInbox) != 1 {
		t.Fatalf("queuedInbox duplicated after inbox.queued echo: got %d rows (%#v)", len(sent.queuedInbox), sent.queuedInbox)
	}
}

func TestLargePasteWithTrailingNewlineReconcilesIdleMessageWithoutDuplicating(t *testing.T) {
	m, _ := attachModel(t)
	pasted := "line1\r\nline2\r\nline3\r\nline4\r\nline5\r\nline6\r\n"
	wantTrimmed := "line1\nline2\nline3\nline4\nline5\nline6"

	updated, _ := m.Update(pasteBatch(pasted))
	sentModel, cmd := updated.(model).Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := sentModel.(model)
	runCmd(cmd)

	if len(sent.messages) != 1 || sent.messages[0].body != wantTrimmed {
		t.Fatalf("optimistic messages = %#v, want single trimmed message", sent.messages)
	}

	sent.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "message.created",
		AgentID: sent.activeAgentID,
		Message: &apiMessage{Role: "user", Text: wantTrimmed},
	})
	if len(sent.messages) != 1 {
		t.Fatalf("messages duplicated after message.created echo: got %d rows", len(sent.messages))
	}
}

func TestWhitespaceOnlyLargePasteDoesNotSend(t *testing.T) {
	m, writer := attachModel(t)
	updated, _ := m.Update(pasteBatch("\n\n\n\n\n\n"))
	sentModel, cmd := updated.(model).Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := sentModel.(model)
	runCmd(cmd)

	if req := writer.requested("conversation.send"); req != "" {
		t.Fatalf("whitespace-only paste should not send, got %q", req)
	}
	if len(sent.messages) != 0 || len(sent.queuedInbox) != 0 {
		t.Fatalf("whitespace-only paste should not append optimistic rows: msgs=%d queued=%d", len(sent.messages), len(sent.queuedInbox))
	}
}
