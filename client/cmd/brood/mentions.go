package main

import (
	"encoding/json"
	"path/filepath"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
)

const mentionMenuLimit = 8

type projectFile struct {
	Path string `json:"path"`
	Kind string `json:"kind"`
}

type mentionQuery struct {
	start int
	end   int
	query string
	ok    bool
}

func mentionPathRune(r rune) bool {
	return unicode.IsLetter(r) || unicode.IsDigit(r) || r == '.' || r == '_' || r == '+' || r == '-' || r == '/'
}

func mentionTokenAt(value string, cursor int) mentionQuery {
	runes := []rune(value)
	if cursor < 0 {
		cursor = 0
	}
	if cursor > len(runes) {
		cursor = len(runes)
	}
	at := -1
	for i := cursor - 1; i >= 0; i-- {
		if runes[i] == '@' {
			at = i
			break
		}
		if !mentionPathRune(runes[i]) {
			return mentionQuery{}
		}
	}
	if at < 0 {
		return mentionQuery{}
	}
	if at > 0 && !unicode.IsSpace(runes[at-1]) {
		return mentionQuery{}
	}
	end := at + 1
	for end < len(runes) && mentionPathRune(runes[end]) {
		end++
	}
	if cursor < at || cursor > end {
		return mentionQuery{}
	}
	return mentionQuery{start: at, end: end, query: string(runes[at+1 : end]), ok: true}
}

func rankMentionMatches(files []projectFile, query string, limit int) []projectFile {
	if limit <= 0 {
		limit = mentionMenuLimit
	}
	query = strings.ToLower(query)
	if query == "" {
		sorted := append([]projectFile(nil), files...)
		sort.SliceStable(sorted, func(i, j int) bool {
			if len(sorted[i].Path) != len(sorted[j].Path) {
				return len(sorted[i].Path) < len(sorted[j].Path)
			}
			return sorted[i].Path < sorted[j].Path
		})
		if len(sorted) > limit {
			return sorted[:limit]
		}
		return sorted
	}
	type scored struct {
		file projectFile
		rank int
	}
	hits := make([]scored, 0, len(files))
	for _, file := range files {
		path := strings.ToLower(file.Path)
		base := strings.ToLower(filepath.Base(file.Path))
		rank := 0
		switch {
		case strings.HasPrefix(base, query):
			rank = 1
		case strings.HasPrefix(path, query):
			rank = 2
		case strings.Contains(base, query):
			rank = 3
		case strings.Contains(path, query):
			rank = 4
		default:
			continue
		}
		hits = append(hits, scored{file: file, rank: rank})
	}
	sort.SliceStable(hits, func(i, j int) bool {
		if hits[i].rank != hits[j].rank {
			return hits[i].rank < hits[j].rank
		}
		return hits[i].file.Path < hits[j].file.Path
	})
	if len(hits) > limit {
		hits = hits[:limit]
	}
	out := make([]projectFile, len(hits))
	for i, hit := range hits {
		out[i] = hit.file
	}
	return out
}

func (m model) composerCursorIndex() int {
	value := m.composer.Value()
	if value == "" {
		return 0
	}
	lines := strings.Split(value, "\n")
	line := m.composer.Line()
	if line < 0 {
		line = 0
	}
	if line >= len(lines) {
		return utf8.RuneCountInString(value)
	}
	index := 0
	for i := 0; i < line; i++ {
		index += utf8.RuneCountInString(lines[i]) + 1
	}
	offset := m.composer.LineInfo().CharOffset
	lineRunes := utf8.RuneCountInString(lines[line])
	if offset < 0 {
		offset = 0
	}
	if offset > lineRunes {
		offset = lineRunes
	}
	return index + offset
}

func (m model) activeMentionToken() mentionQuery {
	return mentionTokenAt(m.composer.Value(), m.composerCursorIndex())
}

func (m model) mentionMenuSignature() string {
	token := m.activeMentionToken()
	if !token.ok {
		return ""
	}
	matches := rankMentionMatches(m.projectFiles, token.query, mentionMenuLimit)
	parts := make([]string, len(matches)+1)
	parts[0] = token.query
	for i, file := range matches {
		parts[i+1] = file.Path
	}
	return strings.Join(parts, "\n")
}

func (m model) mentionSuggestions() []projectFile {
	token := m.activeMentionToken()
	if !token.ok {
		return nil
	}
	return rankMentionMatches(m.projectFiles, token.query, mentionMenuLimit)
}

func (m model) showingMentionMenu() bool {
	if m.showingCommandMenu() {
		return false
	}
	token := m.activeMentionToken()
	if !token.ok {
		return false
	}
	if m.mentionDismissed != "" && m.mentionDismissed == m.mentionMenuSignature() {
		return false
	}
	return len(m.mentionSuggestions()) > 0
}

func (m *model) dismissMentionMenu() {
	m.mentionDismissed = m.mentionMenuSignature()
	m.mentionSelected = 0
}

func (m model) selectedMention(matches []projectFile) projectFile {
	if len(matches) == 0 {
		return projectFile{}
	}
	idx := m.mentionSelected
	if idx < 0 {
		idx = 0
	}
	if idx >= len(matches) {
		idx = len(matches) - 1
	}
	return matches[idx]
}

func (m *model) moveMentionSelection(delta int) bool {
	matches := m.mentionSuggestions()
	if len(matches) == 0 {
		return false
	}
	idx := m.mentionSelected
	if idx < 0 {
		idx = 0
	}
	if idx >= len(matches) {
		idx = len(matches) - 1
	}
	idx += delta
	if idx < 0 {
		idx = len(matches) - 1
	}
	if idx >= len(matches) {
		idx = 0
	}
	m.mentionSelected = idx
	return true
}

func (m *model) setComposerRuneCursor(index int) {
	value := m.composer.Value()
	runes := []rune(value)
	if index < 0 {
		index = 0
	}
	if index > len(runes) {
		index = len(runes)
	}
	prefix := string(runes[:index])
	line := strings.Count(prefix, "\n")
	column := index
	if last := strings.LastIndex(prefix, "\n"); last >= 0 {
		column = utf8.RuneCountInString(prefix[last+1:])
	}
	m.composer.SetValue(value)
	for m.composer.Line() > line {
		m.composer.CursorUp()
	}
	for m.composer.Line() < line {
		m.composer.CursorDown()
	}
	m.composer.SetCursor(column)
}

func mentionInsertPath(file projectFile) string {
	if file.Kind == "dir" && !strings.HasSuffix(file.Path, "/") {
		return file.Path + "/"
	}
	return file.Path
}

func (m *model) replaceMentionToken(path string) bool {
	token := m.activeMentionToken()
	if !token.ok {
		return false
	}
	runes := []rune(m.composer.Value())
	insert := "@" + path
	next := string(runes[:token.start]) + insert + string(runes[token.end:])
	m.composer.SetValue(next)
	m.setComposerRuneCursor(token.start + utf8.RuneCountInString(insert))
	m.mentionSelected = 0
	m.mentionDismissed = ""
	m.syncComposerHeight()
	return true
}

func (m model) completeMention() (model, bool) {
	if !m.showingMentionMenu() {
		return m, false
	}
	selected := m.selectedMention(m.mentionSuggestions())
	if selected.Path == "" {
		return m, false
	}
	if !m.replaceMentionToken(mentionInsertPath(selected)) {
		return m, false
	}
	return m, true
}

func (m model) acceptMentionMenu() (model, tea.Cmd, bool) {
	if !m.showingMentionMenu() {
		return m, nil, false
	}
	next, ok := m.completeMention()
	if !ok {
		return m, nil, true
	}
	return next, nil, true
}

func (m model) mentionMenu() string {
	if !m.showingMentionMenu() {
		return ""
	}
	matches := m.mentionSuggestions()
	selected := m.selectedMention(matches).Path
	rows := make([]string, 0, len(matches))
	for _, file := range matches {
		style := commandStyle
		marker := "  "
		if file.Path == selected {
			style = commandMatchStyle
			marker = "❯ "
		}
		label := file.Path
		hint := "file"
		if file.Kind == "dir" {
			hint = "directory"
		}
		rows = append(rows, style.Render(marker+label)+"  "+hintStyle.Render(hint))
	}
	return strings.Join(rows, "\n")
}

func (m model) mentionMenuHeight() int {
	if !m.showingMentionMenu() {
		return 0
	}
	return len(m.mentionSuggestions())
}

func (m *model) applyProjectFiles(raw json.RawMessage) {
	var result struct {
		Files []projectFile `json:"files"`
	}
	if err := json.Unmarshal(raw, &result); err != nil {
		m.projectFilesLoading = false
		return
	}
	m.projectFiles = result.Files
	m.projectFilesLoading = false
}

func (m *model) maybeRequestProjectFiles() tea.Cmd {
	token := m.activeMentionToken()
	if !token.ok || len(m.projectFiles) > 0 || m.projectFilesLoading || m.backend == nil {
		return nil
	}
	m.projectFilesLoading = true
	return requestCmd(m.backend, "project.files", nil)
}
