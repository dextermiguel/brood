package main

import "strings"

// entrySpan is one rendered conversation entry's content-line range, in the
// same coordinates as the joined transcript (no padding, no "older messages"
// header). start is the header row; [start, end) covers the card body.
type entrySpan struct {
	index int
	start int
	end   int
}

// conversationEntrySpans is the data-layer map from transcript lines onto
// entries. It walks conversationData the same way renderConversation joins
// it: a single "\n" between activity rows is just the line break, not an
// extra blank, so an expanded REPL/diff cannot steal later tool cards.
func conversationEntrySpans(d conversationData) []entrySpan {
	spans := make([]entrySpan, 0, len(d.entries))
	line := 0
	for index, rendered := range d.entries {
		if index > 0 {
			line += strings.Count(transcriptSeparator(d.roles[index-1], d.roles[index]), "\n")
		}
		height := 0
		if rendered != "" {
			height = strings.Count(rendered, "\n") + 1
		}
		spans = append(spans, entrySpan{index: index, start: line, end: line + height})
		if height > 0 {
			line += height - 1
		}
	}
	return spans
}

// contentLineOrigin is the first content line of the joined transcript
// inside the viewport: bottom-anchor padding plus the "older messages"
// header when history is omitted.
func (m model) contentLineOrigin() int {
	origin := m.transcriptPadding
	if m.historyOmitted > 0 {
		origin += strings.Count(m.moreAboveGridline(), "\n") + 1
	}
	return origin
}

// entryAtContentLine maps a selection content-line onto the source behind
// that row. Padding, the "older messages" header, and inter-entry
// separators are not sources.
func (m model) entryAtContentLine(line int) (message, int, bool) {
	start, ok := m.entryStartContentLineAt(line)
	if !ok {
		return message{}, -1, false
	}
	entry := m.conv.sources[start.index]
	return entry, indexOfMessage(m.messages, entry), true
}

type entryLineHit struct {
	index  int
	start  int
	header bool
}

func (m model) entryStartContentLineAt(line int) (entryLineHit, bool) {
	origin := m.contentLineOrigin()
	if line < origin {
		return entryLineHit{}, false
	}
	local := line - origin
	for _, span := range conversationEntrySpans(m.conv) {
		if local >= span.start && local < span.end {
			return entryLineHit{
				index:  span.index,
				start:  origin + span.start,
				header: local == span.start,
			}, true
		}
	}
	return entryLineHit{}, false
}

func (m model) entrySpanContentLines(target message) (int, int, bool) {
	origin := m.contentLineOrigin()
	for _, span := range conversationEntrySpans(m.conv) {
		if span.index < len(m.conv.sources) && m.conv.sources[span.index] == target {
			return origin + span.start, origin + span.end, true
		}
	}
	return 0, 0, false
}

func (m model) entryStartContentLine(target message) (int, bool) {
	start, _, ok := m.entrySpanContentLines(target)
	return start, ok
}

// keepEntryOnScreen re-renders then puts the entry's header on the same
// viewport row it occupied before the fold. Following-the-bottom would
// yank the camera whenever a card grew or shrank.
func (m *model) keepEntryOnScreen(entry message, screenRow int) {
	m.pinnedToBottom = false
	m.updateConversationHeight()
	m.refreshConversation()
	start, ok := m.entryStartContentLine(entry)
	if ok {
		m.conversation.SetYOffset(start - screenRow)
	}
	m.pinnedToBottom = m.conversation.AtBottom()
}

// revealExpandedEntry keeps an expanded item's header on its screen row unless
// the expanded body extends past the viewport bottom, in which case it scrolls
// down just enough to reveal the expanded content (capped at the header line so
// items taller than the viewport keep their header visible at the top).
func (m *model) revealExpandedEntry(entry message, screenRow int, atBottomOfViewport bool) {
	m.pinnedToBottom = false
	m.updateConversationHeight()
	m.refreshConversation()
	start, end, ok := m.entrySpanContentLines(entry)
	if !ok {
		m.pinnedToBottom = m.conversation.AtBottom()
		return
	}
	targetY := start - screenRow
	vpHeight := max(1, m.conversation.Height)
	if atBottomOfViewport && end > targetY+vpHeight {
		revealY := min(start, end-vpHeight)
		if revealY > targetY {
			targetY = revealY
		}
	}
	m.conversation.SetYOffset(targetY)
	m.pinnedToBottom = m.conversation.AtBottom()
}

// foldRailColumns is the left-edge hit target on an expanded card body.
// Content text starts at transcriptAlign, so columns 0..transcriptAlign-1
// are chrome (chevron, rail, gutter) and never steal drag-select.
func foldRailHit(column int) bool {
	return column >= 0 && column < transcriptAlign
}

func (m model) entryFoldableExpanded(entry message) bool {
	if isToolEntry(entry) {
		return m.toolCallExpanded(entry, indexOfMessage(m.messages, entry))
	}
	key := peerMessageKey(entry)
	return key != "" && m.expandedPeers[key]
}

func foldAnchorKey(entry message, index int) string {
	if isToolEntry(entry) {
		return "tool\x00" + toolKey(entry, index)
	}
	if key := peerMessageKey(entry); key != "" {
		return "peer\x00" + key
	}
	return ""
}

// toggleFoldAtContentLine expands or collapses the foldable card under
// this content cell. The header row is always a fold control. Body rows
// — REPL script, diffs, envelope payloads — toggle only on the left
// rail; clicks on the contents stay selection. Prose, padding, and
// one-line notes are not foldable. The chrome never includes a model
// name.
func (m *model) toggleFoldAtContentLine(line, column int) bool {
	hit, ok := m.entryStartContentLineAt(line)
	if !ok {
		return false
	}
	entry := m.conv.sources[hit.index]
	wasExpanded := m.entryFoldableExpanded(entry)
	if !hit.header && !(wasExpanded && foldRailHit(column)) {
		return false
	}
	index := indexOfMessage(m.messages, entry)
	anchor := foldAnchorKey(entry, index)
	vpHeight := max(1, m.conversation.Height)
	atBottomOfViewport := hit.index == len(m.conv.sources)-1 || hit.start >= m.conversation.YOffset+vpHeight-3
	screenRow := hit.start - m.conversation.YOffset
	savedY, haveSaved := 0, false
	if wasExpanded && anchor != "" && m.foldScrollY != nil {
		savedY, haveSaved = m.foldScrollY[anchor]
	}

	if isToolEntry(entry) {
		if index < 0 {
			return false
		}
		m.toggleToolKey(toolKey(entry, index))
	} else {
		key := peerMessageKey(entry)
		if key == "" {
			return false
		}
		if m.expandedPeers == nil {
			m.expandedPeers = make(map[string]bool)
		}
		if m.expandedPeers[key] {
			delete(m.expandedPeers, key)
		} else {
			m.expandedPeers[key] = true
		}
		if isSummaryFoldKey(key) {
			m.summaryJumpActive = false
		}
	}
	m.renderedMessages = nil
	if !wasExpanded {
		m.revealExpandedEntry(entry, screenRow, atBottomOfViewport)
		if anchor != "" {
			if m.foldScrollY == nil {
				m.foldScrollY = make(map[string]int)
			}
			m.foldScrollY[anchor] = m.conversation.YOffset
		}
		return true
	}
	if haveSaved {
		delete(m.foldScrollY, anchor)
		m.pinnedToBottom = false
		m.updateConversationHeight()
		m.refreshConversation()
		m.conversation.SetYOffset(savedY)
		m.pinnedToBottom = m.conversation.AtBottom()
		return true
	}
	m.keepEntryOnScreen(entry, screenRow)
	return true
}
