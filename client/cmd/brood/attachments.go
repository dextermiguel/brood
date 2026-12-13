package main

// Attachment intake for the composer. Two surfaces feed it, mirroring common
// TUI conventions:
//
//   - drag & drop: the terminal pastes the dropped image file's path as one
//     bracketed-paste batch; pasted batches that resolve to existing image files
//     become pending chips instead of raw path text (update.go). Non-image
//     files paste their path as text so they are referenced by path instead
//     of attaching or inlining the entire file;
//   - Ctrl+V: an explicit paste first probes the OS clipboard for image
//     bytes and attaches them, falling back to inserting clipboard text
//     (pasting path references or prose as text directly into the composer).
//
// Images upload immediately over conversation.attach — the daemon can sit on
// the far side of a TCP gateway, so local paths are meaningless to it and the
// bytes travel base64 in the request.

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// pendingAttachment is one staged attachment waiting to ride the next send.
type pendingAttachment struct {
	token string // inline composer placeholder, e.g. "[Image #1]"
	name  string
	kind  string // "image" or "text"
	// Image chips: durable store metadata from the conversation.attach
	// response; uploading is true until it arrives.
	path      string
	mediaType string
	sha256    string
	bytes     int
	uploading bool
	// Text chips: the snippet inlined below the typed message at send time.
	text string
}

// maxImageAttachmentBytes mirrors the server's Attachments.max_intake_bytes
// so oversize files are refused locally without uploading 20 MiB first.
const maxImageAttachmentBytes = 20 * 1024 * 1024

// Injectable clipboard probes so tests never depend on host clipboard tools.
var (
	readClipboardImage = probeClipboardImage
	readClipboardText  = boundedClipboardText
)

// isImageFile reports whether path points to an existing regular image file
// supported by Brood (png, jpeg, gif, webp) within the intake size budget.
func isImageFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || info.Size() > maxImageAttachmentBytes {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var header [16]byte
	n, err := f.Read(header[:])
	if err != nil && n == 0 {
		return false
	}
	return detectImageMediaType(header[:n]) != ""
}

// parsePastedPaths interprets a bracketed-paste batch as image file paths. It
// returns nil — meaning "not image paths, insert as text" — unless every
// whitespace-separated token resolves to an existing regular image file.
// Tokens may be shell-quoted, backslash-escaped, file:// URIs, or ~-prefixed,
// which is how terminals spell drag & dropped files. Non-image files return
// nil so their paths insert into the composer as text references instead of
// attaching the entire file.
func parsePastedPaths(pasted string) []string {
	trimmed := strings.TrimSpace(pasted)
	if trimmed == "" || strings.ContainsRune(trimmed, 0) {
		return nil
	}
	tokens := splitPathTokens(trimmed)
	if len(tokens) == 0 {
		return nil
	}
	paths := make([]string, 0, len(tokens))
	for _, token := range tokens {
		path := normalizePathToken(token)
		if path == "" || !isImageFile(path) {
			return nil
		}
		paths = append(paths, path)
	}
	return paths
}

// splitPathTokens splits on unescaped whitespace, honoring single quotes,
// double quotes, and backslash escapes. Unbalanced quoting is not a path list.
func splitPathTokens(s string) []string {
	var tokens []string
	var current strings.Builder
	wrote := false
	quote := rune(0)
	escaped := false
	flush := func() {
		if wrote {
			tokens = append(tokens, current.String())
			current.Reset()
			wrote = false
		}
	}
	for _, r := range s {
		switch {
		case escaped:
			current.WriteRune(r)
			wrote = true
			escaped = false
		case r == '\\':
			escaped = true
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				current.WriteRune(r)
				wrote = true
			}
		case r == '\'' || r == '"':
			quote = r
			wrote = true
		case r == ' ' || r == '\t' || r == '\n' || r == '\r':
			flush()
		default:
			current.WriteRune(r)
			wrote = true
		}
	}
	flush()
	if quote != 0 || escaped {
		return nil
	}
	return tokens
}

// normalizePathToken resolves the spellings terminals use for dropped files.
func normalizePathToken(token string) string {
	if strings.HasPrefix(token, "file://") {
		parsed, err := url.Parse(token)
		if err != nil || parsed.Path == "" {
			return ""
		}
		token = parsed.Path
	}
	if token == "~" || strings.HasPrefix(token, "~/") {
		home, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		token = filepath.Join(home, strings.TrimPrefix(token, "~"))
	}
	return token
}

// detectImageMediaType mirrors the server's magic-byte detection (png, jpeg,
// gif, webp) so unsupported binaries are refused without an upload.
func detectImageMediaType(data []byte) string {
	switch {
	case bytes.HasPrefix(data, []byte("\x89PNG\r\n\x1a\n")):
		return "image/png"
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case bytes.HasPrefix(data, []byte("GIF87a")), bytes.HasPrefix(data, []byte("GIF89a")):
		return "image/gif"
	case len(data) >= 12 && bytes.HasPrefix(data, []byte("RIFF")) && bytes.Equal(data[8:12], []byte("WEBP")):
		return "image/webp"
	}
	return ""
}

type attachFileResultMsg struct {
	path      string
	name      string
	mediaType string
	data      []byte
	text      string
	kind      string
	status    string
}

func (m *model) attachFile(path string) tea.Cmd {
	return readAttachFileCmd(path)
}

func readAttachFileCmd(path string) tea.Cmd {
	return func() tea.Msg { return readAttachFile(path) }
}

func readAttachFile(path string) attachFileResultMsg {
	name := filepath.Base(path)
	info, err := os.Stat(path)
	if err != nil {
		return attachFileResultMsg{path: path, name: name, status: "Cannot attach " + name + ": " + err.Error()}
	}
	if info.Size() > maxImageAttachmentBytes {
		return attachFileResultMsg{
			path: path, name: name,
			status: fmt.Sprintf("Cannot attach %s: %s exceeds the %s image limit", name, humanSize(int(info.Size())), humanSize(maxImageAttachmentBytes)),
		}
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return attachFileResultMsg{path: path, name: name, status: "Cannot attach " + name + ": " + err.Error()}
	}
	if mediaType := detectImageMediaType(data); mediaType != "" {
		return attachFileResultMsg{path: path, name: name, kind: "image", mediaType: mediaType, data: data}
	}
	return attachFileResultMsg{
		path: path, name: name,
		status: "Cannot attach " + name + ": only images (png, jpeg, gif, webp) can be attached; reference text files by path instead",
	}
}

func (m model) handleAttachFileResult(msg attachFileResultMsg) (model, tea.Cmd) {
	if msg.status != "" {
		m.status = msg.status
		return m, nil
	}
	if msg.kind == "image" {
		return m, m.attachImageBytes(msg.name, msg.mediaType, msg.data)
	}
	return m, nil
}

// attachImageBytes stages an image chip and starts its upload. The chip stays
// "uploading" until the conversation.attach response returns store metadata.
func (m *model) attachImageBytes(name, mediaType string, data []byte) tea.Cmd {
	if len(data) > maxImageAttachmentBytes {
		m.status = fmt.Sprintf("Cannot attach %s: %s exceeds the %s image limit", name, humanSize(len(data)), humanSize(maxImageAttachmentBytes))
		m.attachmentError = fmt.Sprintf("Cannot attach %s: %s exceeds %s limit", name, humanSize(len(data)), humanSize(maxImageAttachmentBytes))
		m.layoutConversation()
		return nil
	}
	if m.activeAgentID == "" {
		// The blank terminal has no agent to own the durable bytes yet.
		m.status = "Send a message to start the conversation first, then attach the image"
		m.attachmentError = "Start a conversation first, then attach"
		m.layoutConversation()
		return nil
	}
	m.attachmentError = ""
	m.nextImageToken++
	token := fmt.Sprintf("[Image #%d]", m.nextImageToken)
	m.pendingAttachments = append(m.pendingAttachments, pendingAttachment{
		token: token, name: name, kind: "image", mediaType: mediaType, bytes: len(data), uploading: true,
	})
	m.insertInlineToken(token)
	m.status = "Uploading " + name + "…"
	return requestCmd(m.backend, "conversation.attach", map[string]any{
		"agent_id": m.activeAgentID,
		"name":     name,
		"data":     base64.StdEncoding.EncodeToString(data),
	})
}

// completeAttachmentUpload folds a conversation.attach response into its chip.
// An empty name completes the oldest still-uploading chip so a response that
// lost its request context (reconnect race) can still settle.
func (m *model) completeAttachmentUpload(name, path, mediaType, sha256 string, bytes int) {
	for index := range m.pendingAttachments {
		chip := &m.pendingAttachments[index]
		if !chip.uploading {
			continue
		}
		if name != "" && chip.name != name {
			continue
		}
		chip.uploading = false
		chip.path = path
		chip.mediaType = mediaType
		chip.sha256 = sha256
		if bytes > 0 {
			chip.bytes = bytes
		}
		if name == "" {
			name = chip.name
		}
		m.status = "Attached " + name
		return
	}
}

// failAttachmentUpload drops the chip whose upload the server refused.
func (m *model) failAttachmentUpload(name, reason string) {
	for index := range m.pendingAttachments {
		if m.pendingAttachments[index].uploading && (name == "" || m.pendingAttachments[index].name == name) {
			tok := m.pendingAttachments[index].token
			m.pendingAttachments = append(m.pendingAttachments[:index], m.pendingAttachments[index+1:]...)
			m.removeInlineTokenFromComposer(tok)
			break
		}
	}
	m.status = "Attachment failed: " + reason
	m.attachmentError = "Attachment failed: " + reason
	m.layoutConversation()
}

// failUploadingAttachments drops every chip still waiting on the daemon, so a
// disconnect cannot leave a permanent "uploading…" row.
func (m *model) failUploadingAttachments(reason string) {
	if !m.attachmentUploadPending() {
		return
	}
	kept := make([]pendingAttachment, 0, len(m.pendingAttachments))
	for _, chip := range m.pendingAttachments {
		if !chip.uploading {
			kept = append(kept, chip)
		} else {
			m.removeInlineTokenFromComposer(chip.token)
		}
	}
	m.pendingAttachments = kept
	m.status = reason
	m.layoutConversation()
}

// removePendingAttachment drops the chip at index (click or backspace).
func (m *model) removePendingAttachment(index int) {
	if index < 0 || index >= len(m.pendingAttachments) {
		return
	}
	removed := m.pendingAttachments[index]
	m.pendingAttachments = append(m.pendingAttachments[:index], m.pendingAttachments[index+1:]...)
	m.status = "Removed attachment " + removed.name
	m.layoutConversation()
}

func (m *model) removeNewestAttachment() bool {
	if len(m.pendingAttachments) == 0 {
		return false
	}
	m.removePendingAttachment(len(m.pendingAttachments) - 1)
	return true
}

// attachmentUploadPending reports whether any chip still awaits its metadata;
// sending before that would drop the image from the message.
func (m model) attachmentUploadPending() bool {
	for _, chip := range m.pendingAttachments {
		if chip.uploading {
			return true
		}
	}
	return false
}

// imageAttachmentPayload is the stored-metadata list conversation.send carries.
func imageAttachmentPayload(chips []pendingAttachment) []map[string]string {
	payload := make([]map[string]string, 0, len(chips))
	for _, chip := range chips {
		if chip.kind == "image" && chip.path != "" {
			payload = append(payload, map[string]string{
				"path": chip.path, "media_type": chip.mediaType, "sha256": chip.sha256,
			})
		}
	}
	return payload
}

// appendTextAttachments inlines every text chip below the typed message as a
// fenced snippet headed by its filename.
func appendTextAttachments(text string, chips []pendingAttachment) string {
	for _, chip := range chips {
		if chip.kind != "text" {
			continue
		}
		snippet := "```" + chip.name + "\n" + strings.TrimRight(chip.text, "\n") + "\n```"
		if strings.TrimSpace(text) == "" {
			text = snippet
		} else {
			text += "\n\n" + snippet
		}
	}
	return text
}

const (
	largePasteLineThreshold = 5
	largePasteCharThreshold = 400
)

func (m *model) insertInlineToken(token string) {
	if token == "" {
		return
	}
	val := []rune(m.composer.Value())
	cursor := clamp(m.composerCursorIndex(), 0, len(val))
	insert := token + " "
	if cursor > 0 && !isASCIIWhitespace(val[cursor-1]) {
		insert = " " + insert
	}
	m.composer.InsertString(insert)
	m.syncComposerHeight()
	m.layoutConversation()
}

func isASCIIWhitespace(r rune) bool {
	return r == ' ' || r == '\t' || r == '\n' || r == '\r'
}

func (m *model) removeInlineTokenFromComposer(token string) {
	if token == "" {
		return
	}
	val := m.composer.Value()
	if !strings.Contains(val, token) {
		return
	}
	next := stripInlineTokenText(val, []string{token})
	m.composer.SetValue(next)
	m.composer.CursorEnd()
	m.syncComposerHeight()
}

func (m *model) stagePastedText(text string) bool {
	normalized := strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
	breaks := strings.Count(normalized, "\n")
	if breaks < largePasteLineThreshold && len(normalized) < largePasteCharThreshold {
		return false
	}
	m.nextPasteToken++
	token := fmt.Sprintf("[Pasted text #%d]", m.nextPasteToken)
	if breaks > 0 {
		token = fmt.Sprintf("[Pasted text #%d +%d lines]", m.nextPasteToken, breaks+1)
	}
	if m.pastedBlocks == nil {
		m.pastedBlocks = make(map[string]string)
	}
	m.pastedBlocks[token] = normalized
	m.insertInlineToken(token)
	return true
}

func (m *model) syncInlineTokens() {
	val := m.composer.Value()
	if len(m.pendingAttachments) > 0 {
		kept := make([]pendingAttachment, 0, len(m.pendingAttachments))
		for _, chip := range m.pendingAttachments {
			if chip.token == "" || strings.Contains(val, chip.token) {
				kept = append(kept, chip)
			}
		}
		m.pendingAttachments = kept
	}
	for tok := range m.pastedBlocks {
		if !strings.Contains(val, tok) {
			delete(m.pastedBlocks, tok)
		}
	}
}

func (m *model) setComposerCursorIndex(index int) {
	val := m.composer.Value()
	runes := []rune(val)
	index = clamp(index, 0, len(runes))
	prefix := string(runes[:index])
	line := strings.Count(prefix, "\n")
	column := index
	if last := strings.LastIndex(prefix, "\n"); last >= 0 {
		column = len([]rune(prefix[last+1:]))
	}
	for m.composer.Line() > line {
		m.composer.CursorUp()
	}
	for m.composer.Line() < line {
		m.composer.CursorDown()
	}
	m.composer.SetCursor(column)
}

func (m *model) deleteInlineTokenBeforeCursor() bool {
	val := m.composer.Value()
	runes := []rune(val)
	cursor := clamp(m.composerCursorIndex(), 0, len(runes))
	if cursor == 0 {
		return false
	}
	before := string(runes[:cursor])
	tokens := make([]string, 0, len(m.pendingAttachments)+len(m.pastedBlocks))
	for _, chip := range m.pendingAttachments {
		if chip.token != "" {
			tokens = append(tokens, chip.token)
		}
	}
	for tok := range m.pastedBlocks {
		if tok != "" {
			tokens = append(tokens, tok)
		}
	}
	for _, tok := range tokens {
		if strings.HasSuffix(before, tok) {
			tokRunes := len([]rune(tok))
			start := cursor - tokRunes
			updated := append([]rune{}, runes[:start]...)
			updated = append(updated, runes[cursor:]...)
			m.composer.SetValue(string(updated))
			m.setComposerCursorIndex(start)
			m.syncInlineTokens()
			m.syncComposerHeight()
			m.layoutConversation()
			return true
		}
	}
	return false
}

func stripInlineTokenText(text string, tokens []string) string {
	out := text
	for _, tok := range tokens {
		if tok == "" {
			continue
		}
		out = strings.ReplaceAll(out, " "+tok+" ", " ")
		out = strings.ReplaceAll(out, tok+" ", "")
		out = strings.ReplaceAll(out, " "+tok, "")
		out = strings.ReplaceAll(out, tok, "")
	}
	return strings.TrimSpace(out)
}

func (m model) prepareOutboundAttachmentsAndText(raw string) (string, []pendingAttachment) {
	active := make([]pendingAttachment, 0, len(m.pendingAttachments))
	tokens := make([]string, 0, len(m.pendingAttachments))
	for _, chip := range m.pendingAttachments {
		if chip.token == "" || strings.Contains(raw, chip.token) {
			active = append(active, chip)
			if chip.token != "" {
				tokens = append(tokens, chip.token)
			}
		}
	}
	out := stripInlineTokenText(raw, tokens)
	for tok, content := range m.pastedBlocks {
		if tok != "" && strings.Contains(out, tok) {
			out = strings.ReplaceAll(out, tok, content)
		}
	}
	return out, active
}

func apiAttachmentsFromPending(chips []pendingAttachment) []apiAttachment {
	out := make([]apiAttachment, 0, len(chips))
	for _, chip := range chips {
		if chip.kind == "image" && (chip.path != "" || chip.name != "") {
			out = append(out, apiAttachment{
				Path:      chip.path,
				MediaType: chip.mediaType,
				Sha256:    chip.sha256,
				Name:      chip.name,
				Bytes:     chip.bytes,
			})
		}
	}
	return out
}

func encodeAttachments(items []apiAttachment) string {
	if len(items) == 0 {
		return ""
	}
	raw, err := json.Marshal(items)
	if err != nil {
		return ""
	}
	return string(raw)
}

func decodeAttachments(raw string) []apiAttachment {
	if raw == "" {
		return nil
	}
	var items []apiAttachment
	if err := json.Unmarshal([]byte(raw), &items); err != nil {
		return nil
	}
	return items
}

// attachmentRows is 1 only when an inline attachment error is shown above the
// composer; pending images live inline inside the composer as [Image #N].
func (m model) attachmentRows() int {
	if m.attachmentError != "" {
		return 1
	}
	return 0
}

// attachmentRemoveMark is the clickable dismiss control on each chip.
const attachmentRemoveMark = "×"

const attachmentChipSep = " · "

// renderAttachmentChips draws inline attachment errors above the composer.
func (m model) renderAttachmentChips() string {
	if m.attachmentError == "" {
		return ""
	}
	return toolRunningStyle.Render("⚠ " + m.attachmentError)
}

func (m model) attachmentChipLine() string {
	parts := make([]string, 0, len(m.pendingAttachments))
	for _, chip := range m.pendingAttachments {
		parts = append(parts, attachmentChipLabel(chip)+" "+attachmentRemoveMark)
	}
	return strings.Join(parts, attachmentChipSep)
}

func attachmentChipLabel(chip pendingAttachment) string {
	label := "📎 " + chip.name
	switch {
	case chip.uploading:
		label += " (uploading…)"
	case chip.kind == "image":
		label += " (" + chip.mediaType + ", " + humanSize(chip.bytes) + ")"
	default:
		label += " (text, " + humanSize(chip.bytes) + ")"
	}
	return label
}

type attachmentChipHit struct {
	index int
	start int
	end   int
}

// attachmentChipHits is the content-column range of each chip, including its ×.
func (m model) attachmentChipHits() []attachmentChipHit {
	hits := make([]attachmentChipHit, 0, len(m.pendingAttachments))
	col := 0
	for index, chip := range m.pendingAttachments {
		if index > 0 {
			col += xansi.StringWidth(attachmentChipSep)
		}
		label := attachmentChipLabel(chip) + " " + attachmentRemoveMark
		width := xansi.StringWidth(label)
		hits = append(hits, attachmentChipHit{index: index, start: col, end: col + width})
		col += width
	}
	return hits
}

// attachmentChipScreenRow is the frame row the chip line paints on, or false
// when chips are not shown (none pending, ask panel, overlays).
func (m model) attachmentChipScreenRow() (int, bool) {
	if m.attachmentRows() == 0 || m.inputPanelActive() || m.inline || m.height <= 0 {
		return 0, false
	}
	// padFrame adds framePadBottom under the footer. Above that: status,
	// composer (box + status gap), then the chip row.
	row := m.height - framePadBottom - m.statusRows() - m.composerRows() - m.attachmentRows()
	if row < 0 {
		return 0, false
	}
	return row, true
}

func (m model) hitAttachmentChip(x, y int) (int, bool) {
	return -1, false
}

func humanSize(bytes int) string {
	switch {
	case bytes >= 1024*1024:
		return fmt.Sprintf("%.1fMB", float64(bytes)/(1024*1024))
	case bytes >= 1024:
		return fmt.Sprintf("%.1fKB", float64(bytes)/1024)
	}
	return fmt.Sprintf("%dB", bytes)
}

// handleClipboardPaste is the explicit Ctrl+V path: image bytes on the OS
// clipboard become a chip; otherwise clipboard text inserts into the draft
// (covering terminals that do not translate Ctrl+V into a paste batch).
type clipboardPasteResultMsg struct {
	gen     int
	image   []byte
	text    string
	textErr error
}

func clipboardPasteCmd(gen int) tea.Cmd {
	return func() tea.Msg {
		if data := readClipboardImage(); len(data) > 0 {
			return clipboardPasteResultMsg{gen: gen, image: data}
		}
		text, err := readClipboardText()
		return clipboardPasteResultMsg{gen: gen, text: text, textErr: err}
	}
}

func (m model) handleClipboardPaste() (model, tea.Cmd) {
	m.clipboardGen++
	m.status = "Reading clipboard…"
	return m, clipboardPasteCmd(m.clipboardGen)
}

func (m model) handleClipboardPasteResult(msg clipboardPasteResultMsg) (model, tea.Cmd) {
	if msg.gen != m.clipboardGen {
		return m, nil
	}
	if len(msg.image) > 0 {
		mediaType := detectImageMediaType(msg.image)
		if mediaType == "" {
			m.status = "Clipboard image is not a supported format (png, jpeg, gif, webp)"
			m.attachmentError = "Clipboard image is not a supported format (png, jpeg, gif, webp)"
			m.layoutConversation()
			return m, nil
		}
		name := "clipboard" + extensionFor(mediaType)
		cmd := m.attachImageBytes(name, mediaType, msg.image)
		m.layoutConversation()
		return m, cmd
	}
	if msg.textErr == nil && msg.text != "" {
		normalized := strings.ReplaceAll(strings.ReplaceAll(msg.text, "\r\n", "\n"), "\r", "\n")
		if !m.stagePastedText(normalized) {
			m.composer.InsertString(normalized)
			m.syncComposerHeight()
			m.layoutConversation()
		}
		m.status = ""
		m.attachmentError = ""
		return m, nil
	}
	m.status = "Nothing on this machine's clipboard — a remote session cannot read your local clipboard; copy the image here and drop or paste its path instead"
	m.attachmentError = "Nothing on this machine's clipboard"
	m.layoutConversation()
	return m, nil
}

func extensionFor(mediaType string) string {
	switch mediaType {
	case "image/png":
		return ".png"
	case "image/jpeg":
		return ".jpg"
	case "image/gif":
		return ".gif"
	case "image/webp":
		return ".webp"
	}
	return ".bin"
}

// clipboardHelperReachable reports whether a display-server helper has a
// server to talk to. A stale Wayland/X socket left by a logged-out session
// makes wl-paste/xclip block until their deadline, so an SSH session with no
// DISPLAY or WAYLAND_DISPLAY pays a full timeout on every keypress for a
// clipboard it can never read. Installed but unreachable is "no clipboard".
func clipboardHelperReachable(name string) bool {
	switch name {
	case "wl-paste", "wl-copy":
		return os.Getenv("WAYLAND_DISPLAY") != ""
	case "xclip", "xsel":
		return os.Getenv("DISPLAY") != ""
	}
	return true
}

// probeClipboardImage pulls raw image bytes off the OS clipboard. Like
// copyToClipboard (clipboard.go), every route fails fast and silently: a
// missing helper simply means "no image", and Ctrl+V falls back to text.
func probeClipboardImage() []byte {
	type probe struct {
		name string
		args []string
	}
	var probes []probe
	switch runtime.GOOS {
	case "darwin":
		probes = []probe{
			{"pngpaste", []string{"-"}},
			{"osascript", []string{"-e", "get the clipboard as «class PNGf»"}},
		}
	default:
		probes = []probe{
			{"wl-paste", []string{"-t", "image/png"}},
			{"xclip", []string{"-selection", "clipboard", "-t", "image/png", "-o"}},
		}
	}
	for _, p := range probes {
		if _, err := exec.LookPath(p.name); err != nil {
			continue
		}
		if !clipboardHelperReachable(p.name) {
			continue
		}
		out, err := runClipboardCommand(clipboardTimeout, p.name, p.args...)
		if err != nil || len(out) == 0 {
			continue
		}
		if detectImageMediaType(out) != "" {
			return out
		}
		if p.name == "osascript" {
			if decoded := decodeAppleScriptData(out); detectImageMediaType(decoded) != "" {
				return decoded
			}
		}
	}
	return nil
}

// decodeAppleScriptData unwraps osascript's «data PNGf<hex>» clipboard dump.
func decodeAppleScriptData(out []byte) []byte {
	text := strings.TrimSpace(string(out))
	start := strings.Index(text, "PNGf")
	if start < 0 {
		return nil
	}
	text = strings.TrimSuffix(text[start+len("PNGf"):], "»")
	decoded, err := hex.DecodeString(strings.TrimSpace(text))
	if err != nil {
		return nil
	}
	return decoded
}
