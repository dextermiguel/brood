package main

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/alecthomas/chroma/v2"
	"github.com/alecthomas/chroma/v2/lexers"
	"github.com/alecthomas/chroma/v2/styles"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// diffFileEntry is one per-file unified patch as captured by the server's
// WorktreeDiff: status is one of "added", "modified", "deleted", "renamed"
// or "binary"; truncated reports that the server clipped the patch body
// against its per-file/total budgets while counts stayed honest.
//
// The client crops each patch further: horizontally to the viewport width and
// vertically to its own display budget, so a capped patch renders with a
// "(truncated)" marker rather than overflowing the row.

type diffFileEntry struct {
	Path      string `json:"path"`
	Status    string `json:"status"`
	Added     int    `json:"added"`
	Removed   int    `json:"removed"`
	Patch     string `json:"patch"`
	Truncated bool   `json:"truncated"`
}

// The transcript message carries the diff as this canonical JSON encoding so
// the render memo can keep comparing full message values with == (slices are
// not comparable). diffFileEntry field order is fixed, so the encoding is
// stable: identical payloads encode identically and memoize.
func encodeDiffFiles(files []diffFileEntry) string {
	if len(files) == 0 {
		return ""
	}
	encoded, err := json.Marshal(files)
	if err != nil {
		return ""
	}
	return string(encoded)
}

func decodeDiffFiles(encoded string) []diffFileEntry {
	if encoded == "" {
		return nil
	}
	var files []diffFileEntry
	if json.Unmarshal([]byte(encoded), &files) != nil {
		return nil
	}
	return files
}

// Client-side line budgets sit under the server's caps as a second fence:
// transcripts captured before phase 1 (or hand-edited stores) can carry
// uncapped patches, and the view must never render thousands of rows.
const (
	diffPerFileLineBudget = 200
	diffTotalLineBudget   = 2000
)

type diffLineKind int

const (
	diffLineAdded diffLineKind = iota
	diffLineRemoved
	diffLineContext
	diffLineHunk
)

// diffLineData is one hunk row without markup: kind says how to style it,
// text is the content after the leading +/‑/space marker.
type diffLineData struct {
	kind diffLineKind
	text string
}

// diffFileData describes one file's block before styling.
type diffFileData struct {
	path      string
	status    string
	added     int
	removed   int
	lines     []diffLineData
	truncated bool // the server clipped this file's patch body
	cropLines int  // hunk lines skipped by the client budget
}

// diffViewData is the pure, presentation-free description of a diff block:
// the header summary carries the counts, each file carries its per-file
// header and hunks, and the budgets are already applied so the renderer only
// decides how it looks.
type diffViewData struct {
	files     []diffFileData
	fileCount int // header summary: files touched
	added     int // insertions across files
	removed   int // deletions across files
	moreTotal int // hunk lines skipped across files after the total budget
}

// deriveDiffView applies the per-file and total line budgets to the captured
// payload, marking crops so the renderer can append "+X more lines".
func deriveDiffView(files []diffFileEntry) diffViewData {
	d := diffViewData{fileCount: len(files)}
	remaining := diffTotalLineBudget
	for _, file := range files {
		d.added += file.Added
		d.removed += file.Removed
		fd := diffFileData{
			path:      file.Path,
			status:    file.Status,
			added:     file.Added,
			removed:   file.Removed,
			truncated: file.Truncated,
		}
		lines := parsePatchLines(file.Patch)
		if remaining <= 0 {
			d.moreTotal += len(lines)
			d.files = append(d.files, fd)
			continue
		}
		available := min(diffPerFileLineBudget, remaining)
		shown := min(available, len(lines))
		fd.lines = lines[:shown]
		if dropped := len(lines) - shown; dropped > 0 {
			fd.cropLines = dropped
		}
		remaining -= shown
		d.files = append(d.files, fd)
	}
	return d
}

// parsePatchLines extracts the hunk body from a unified patch: everything up
// to and including the "+++ " header line is scaffolding, then added (+),
// removed (−) and context rows follow. "@@" hunk headers get their own kind
// and "\ No newline" markers stay as context so the reader keeps their
// bearings; stray rows
// ("Binary files ... differ") contribute nothing.
func parsePatchLines(patch string) []diffLineData {
	var lines []diffLineData
	headersDone := false
	for _, raw := range strings.Split(patch, "\n") {
		if !headersDone {
			if strings.HasPrefix(raw, "+++ ") {
				headersDone = true
			}
			continue
		}
		switch {
		case strings.HasPrefix(raw, "@@"):
			lines = append(lines, diffLineData{kind: diffLineHunk, text: raw})
		case strings.HasPrefix(raw, "+"):
			lines = append(lines, diffLineData{kind: diffLineAdded, text: strings.TrimPrefix(raw, "+")})
		case strings.HasPrefix(raw, "-"):
			lines = append(lines, diffLineData{kind: diffLineRemoved, text: strings.TrimPrefix(raw, "-")})
		case strings.HasPrefix(raw, " "):
			lines = append(lines, diffLineData{kind: diffLineContext, text: strings.TrimPrefix(raw, " ")})
		case strings.HasPrefix(raw, "\\"):
			lines = append(lines, diffLineData{kind: diffLineContext, text: raw})
		default:
			// Empty trailing row or stray scaffolding: not hunk content.
		}
	}
	return lines
}

// renderDiffView is the pure renderer: view model in, one indented, styled,
// width-clipped block out. The block opens with the counts summary (the tool
// row's old bare annotation, promoted to header) and then per-file headers
// and hunks.
func renderDiffView(d diffViewData, width int) string {
	if len(d.files) == 0 {
		return ""
	}
	width = max(1, width)
	rows := []string{diffBlockLine(width, diffStat(d.added, d.removed))}
	for _, file := range d.files {
		rows = append(rows, renderDiffFile(file, width)...)
	}
	if d.moreTotal > 0 {
		rows = append(rows, diffBlockLine(width, reasoningStyle.Render(fmt.Sprintf("+%d more lines", d.moreTotal))))
	}
	return strings.Join(rows, "\n")
}

func renderDiffFile(file diffFileData, width int) []string {
	rows := []string{diffBlockLine(width, diffFileHeader(file))}
	// Hunk rows are painted to the full content width (viewport minus the
	// block indent) so the added/removed bands read as bands, not as ragged
	// highlights that stop at the end of the code.
	content := max(1, width-diffBlockIndentWidth)
	highlighter := newDiffHighlighter(file.path, file.lines)
	for index, line := range file.lines {
		var segments []diffSegment
		if highlighter != nil {
			segments = highlighter.segments[index]
		}
		for _, wrapped := range renderDiffLine(line, content, segments) {
			rows = append(rows, diffBlockLine(width, wrapped))
		}
	}
	if file.cropLines > 0 {
		rows = append(rows, diffBlockLine(width, reasoningStyle.Render(fmt.Sprintf("+%d more lines", file.cropLines))))
	}
	return rows
}

// diffBlockIndent sits under the tool call row; every block line carries it.
const (
	diffBlockIndent      = "  "
	diffBlockIndentWidth = len(diffBlockIndent)
)

// diffBlockLine indents the block under the tool call and clips it to the
// viewport width, ANSI-aware so styling survives the cut. Banded hunk rows are
// already exactly the content width, so this is a no-op fence for them and the
// real clip for headers and markers.
func diffBlockLine(width int, styled string) string {
	if width <= diffBlockIndentWidth {
		return strings.Repeat(" ", max(0, width))
	}
	return xansi.Truncate(diffBlockIndent+styled, width, "…")
}

func diffFileHeader(file diffFileData) string {
	label := ""
	switch file.status {
	case "added":
		label = " (added)"
	case "deleted":
		label = " (deleted)"
	case "renamed":
		label = " (renamed)"
	case "binary":
		label = " (binary)"
	}
	header := file.path + label
	if file.status != "binary" {
		header += " · " + diffStat(file.added, file.removed)
	}
	if file.truncated {
		header += " · " + reasoningStyle.Render("(truncated)")
	}
	return header
}

// renderDiffLine restores the unified-diff marker, applies line and token
// styling, then word-wraps the styled text to the available content width.
// Banded rows are padded after wrapping so every continuation keeps the added,
// removed, or hunk background through the edge of the viewport.
func renderDiffLine(line diffLineData, width int, segments []diffSegment) []string {
	width = max(1, width)
	marker, style, banded := " ", diffContextStyle, true
	switch line.kind {
	case diffLineAdded:
		marker, style = "+", diffAddedLineStyle
	case diffLineRemoved:
		marker, style = "-", diffRemovedLineStyle
	case diffLineHunk:
		style = diffHunkStyle
	default:
		banded = false
	}

	var styled string
	if len(segments) > 0 {
		var out strings.Builder
		expanded := make([]diffSegment, 0, len(segments)+1)
		expanded = append(expanded, diffSegment{text: marker})
		for _, segment := range segments {
			expanded = append(expanded, diffSegment{text: expandDiffTabs(segment.text), color: segment.color})
		}
		for _, segment := range expanded {
			segmentStyle := style
			if segment.color != "" {
				segmentStyle = style.Foreground(segment.color)
			}
			out.WriteString(segmentStyle.Render(segment.text))
		}
		styled = out.String()
	} else {
		styled = style.Render(marker + expandDiffTabs(line.text))
	}

	wrapped := strings.Split(xansi.Wrap(styled, width, ""), "\n")
	for index, row := range wrapped {
		row = xansi.Truncate(row, width, "")
		if banded {
			padding := width - xansi.StringWidth(row)
			if padding > 0 {
				row += style.UnsetForeground().Render(strings.Repeat(" ", padding))
			}
		}
		if strings.Contains(row, "\x1b[") && !strings.HasSuffix(row, "\x1b[0m") {
			row += "\x1b[0m"
		}
		wrapped[index] = row
	}
	return wrapped
}

// expandDiffTabs replaces tabs with spaces so background bands remain solid
// and terminal cell widths stay predictable.
func expandDiffTabs(text string) string {
	if !strings.Contains(text, "\t") {
		return text
	}
	return strings.ReplaceAll(text, "\t", "    ")
}

// diffStat is the git porcelain shortstat: +added −removed in the same
// green/red as hunk markers. Tool-row stats and the expanded diff header
// share it so the two can never drift apart.
func diffStat(added, removed int) string {
	return diffAddedStyle.Render("+"+strconv.Itoa(added)) +
		" " + diffRemovedStyle.Render("−"+strconv.Itoa(removed))
}

// fileLineSummary is the fallback when a tool reports files/lines but
// carries no per-side payload to split into +/−.
func fileLineSummary(files, lines int) string {
	fileLabel, lineLabel := "files", "lines"
	if files == 1 {
		fileLabel = "file"
	}
	if lines == 1 {
		lineLabel = "line"
	}
	return fmt.Sprintf("%d %s, %d %s", files, fileLabel, lines, lineLabel)
}

// --- token-level syntax highlighting -----------------------------------
//
// Diff rows carry real source, so they get real token colors: chroma
// tokenises the file's new-side and old-side text (whole hunks at once, so
// multi-line strings and block comments keep their state across rows), and
// each token is painted with lipgloss so the added/removed band survives
// underneath the foreground. The +/- marker is never handed to the lexer.
//
// Anything unknown or malformed falls back to exactly the pre-highlighting
// rendering: bands plus near-white text. Highlighting must never break a diff.

// diffSyntaxStyle is the chroma style the tokens are colored from. Monokai's
// palette is bright enough to read on the deep green (256-color 22) and deep
// red (52) bands; anything still too dim is lifted by diffTokenColor.
const diffSyntaxStyle = "monokai"

// diffTokenMinBrightness lifts near-black token colors (Monokai's comment
// grey, punctuation on some styles) so they stay legible inside a band.
const diffTokenMinBrightness = 0.55

// diffSegment is one run of a hunk row sharing a foreground; an empty color
// means "keep the row's own foreground".
type diffSegment struct {
	text  string
	color lipgloss.Color
}

// diffHighlighter holds the token segments for one file's shown hunk lines,
// keyed by their index in diffFileData.lines.
type diffHighlighter struct {
	segments map[int][]diffSegment
}

// newDiffHighlighter tokenises a file's hunk body. It returns nil whenever the
// language is unknown or tokenisation fails, which makes every caller fall
// straight back to the plain rendering.
func newDiffHighlighter(path string, lines []diffLineData) *diffHighlighter {
	if len(lines) == 0 {
		return nil
	}
	lexer := lexers.Match(path)
	if lexer == nil {
		return nil
	}
	lexer = chroma.Coalesce(lexer)
	style := styles.Get(diffSyntaxStyle)
	if style == nil {
		return nil
	}
	h := &diffHighlighter{segments: make(map[int][]diffSegment, len(lines))}
	// New side: added rows plus the context that frames them. Old side:
	// removed rows, with the same context restoring the lexer's state.
	// Context is assigned from the new side only so it is colored once.
	newSide := func(k diffLineKind) bool { return k == diffLineAdded || k == diffLineContext }
	oldSide := func(k diffLineKind) bool { return k == diffLineRemoved || k == diffLineContext }
	if !h.tokenise(lexer, style, lines, newSide, newSide) {
		return nil
	}
	if !h.tokenise(lexer, style, lines, oldSide, func(k diffLineKind) bool { return k == diffLineRemoved }) {
		return nil
	}
	if len(h.segments) == 0 {
		return nil
	}
	return h
}

// tokenise runs one side of the diff through the lexer as a single document
// and maps the token stream back onto the individual rows.
func (h *diffHighlighter) tokenise(
	lexer chroma.Lexer, style *chroma.Style, lines []diffLineData,
	include, assign func(diffLineKind) bool,
) bool {
	var indices []int
	var texts []string
	for index, line := range lines {
		if include(line.kind) {
			indices = append(indices, index)
			texts = append(texts, line.text)
		}
	}
	if len(indices) == 0 {
		return true
	}
	iterator, err := lexer.Tokenise(nil, strings.Join(texts, "\n"))
	if err != nil || iterator == nil {
		return false
	}
	rows := make([][]diffSegment, len(indices))
	row := 0
	for _, token := range iterator.Tokens() {
		color := diffTokenColor(style, token.Type)
		for pieceIndex, piece := range strings.Split(token.Value, "\n") {
			if pieceIndex > 0 {
				row++
			}
			if row >= len(rows) {
				// Chroma normalises trailing newlines; anything past the
				// last row is scaffolding, not content.
				break
			}
			if piece != "" {
				rows[row] = append(rows[row], diffSegment{text: piece, color: color})
			}
		}
		if row >= len(rows) {
			break
		}
	}
	for offset, index := range indices {
		if !assign(lines[index].kind) {
			continue
		}
		// The segments must reproduce the row exactly; a mismatch means the
		// mapping drifted, and a drifted row is worse than an uncolored one.
		var joined strings.Builder
		for _, segment := range rows[offset] {
			joined.WriteString(segment.text)
		}
		if joined.String() != lines[index].text {
			continue
		}
		h.segments[index] = rows[offset]
	}
	return true
}

// diffTokenColor resolves a token type to a legible foreground, or "" when the
// style leaves the token unstyled.
func diffTokenColor(style *chroma.Style, token chroma.TokenType) lipgloss.Color {
	colour := style.Get(token).Colour
	if !colour.IsSet() {
		return ""
	}
	if colour.Brightness() < diffTokenMinBrightness {
		colour = colour.ClampBrightness(diffTokenMinBrightness, 1)
	}
	return lipgloss.Color(colour.String())
}
