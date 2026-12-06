package main

import "strings"

func isSummaryFoldKey(key string) bool {
	return strings.HasPrefix(key, "Summary\x00")
}

func allKeysExpanded(expanded map[string]bool, keys []string) bool {
	for _, key := range keys {
		if !expanded[key] {
			return false
		}
	}
	return true
}

const (
	compactionExpandedStatus       = "Compaction summary expanded · ctrl+p to collapse"
	compactionExpandedInlineStatus = "Compaction summary expanded"
)

func (m model) collectFoldableKeys() (otherKeys, summaryKeys []string, committedFolded bool) {
	classify := func(entry message) {
		key := peerMessageKey(entry)
		if key == "" {
			return
		}
		if isSummaryFoldKey(key) {
			summaryKeys = append(summaryKeys, key)
		} else {
			otherKeys = append(otherKeys, key)
		}
	}
	if m.inline && m.committedThrough > 0 {
		frontier := clamp(m.committedThrough, 0, len(m.conv.sources))
		for _, entry := range m.conv.sources[:frontier] {
			if peerMessageKey(entry) != "" {
				committedFolded = true
				break
			}
		}
		for _, entry := range m.conv.sources[frontier:] {
			classify(entry)
		}
		return otherKeys, summaryKeys, committedFolded
	}
	for _, entry := range m.messages {
		classify(entry)
	}
	for _, entry := range m.steerInbox {
		classify(entry)
	}
	return otherKeys, summaryKeys, false
}

func (m model) latestCompactionSummary() (message, bool) {
	for i := len(m.messages) - 1; i >= 0; i-- {
		entry := m.messages[i]
		if isSummaryFoldKey(peerMessageKey(entry)) {
			return entry, true
		}
	}
	return message{}, false
}

func (m *model) revealExpandedCompactionSummary() {
	target, ok := m.latestCompactionSummary()
	if !ok || m.inline {
		m.refreshFollowingBottom()
		return
	}
	prevPinned := m.pinnedToBottom
	prevY := m.conversation.YOffset
	m.updateConversationHeight()
	m.refreshConversation()
	start, end, ok := m.entrySpanContentLines(target)
	if !ok {
		m.syncPinnedScroll()
		return
	}
	vpHeight := max(1, m.conversation.Height)
	targetY := m.conversation.YOffset
	if start < targetY || start >= targetY+vpHeight {
		targetY = start
	} else if end > targetY+vpHeight {
		revealY := min(start, end-vpHeight)
		if revealY > targetY {
			targetY = revealY
		}
	}
	m.pinnedToBottom = false
	m.conversation.SetYOffset(targetY)
	m.pinnedToBottom = m.conversation.AtBottom()
	if (prevPinned && !m.pinnedToBottom) || m.conversation.YOffset != prevY {
		m.summaryJumpActive = true
		m.summaryJumpReturnPinned = prevPinned
		m.summaryJumpReturnY = prevY
		m.summaryJumpTargetY = m.conversation.YOffset
	}
}

// togglePeerExpansion cycles folded envelopes from the keyboard. A click on
// one card toggles just that card (fold.go). When peer or system envelopes
// coexist with a compaction summary, ctrl+p expands peers/notes first (so
// peeking at peer traffic never floods the viewport with a large summary),
// expands and reveals summaries on the next press, and collapses everything on
// the next. In inline mode, entries already printed to terminal scrollback are
// immutable and skipped so ctrl+p never wastes a dead keypress on them.
func (m *model) togglePeerExpansion() {
	otherKeys, summaryKeys, committedFolded := m.collectFoldableKeys()
	if len(otherKeys) == 0 && len(summaryKeys) == 0 {
		if committedFolded {
			m.status = "Folded messages are already in scrollback"
		} else {
			m.status = "No folded messages to expand"
		}
		return
	}

	var toExpand []string
	expandingSummaries := false
	switch {
	case len(otherKeys) > 0 && !allKeysExpanded(m.expandedPeers, otherKeys):
		toExpand = otherKeys
	case len(summaryKeys) > 0 && !allKeysExpanded(m.expandedPeers, summaryKeys):
		toExpand = summaryKeys
		expandingSummaries = true
	}
	if len(toExpand) == 0 {
		m.expandedPeers = nil
		m.renderedMessages = nil
		if m.status == compactionExpandedStatus || m.status == compactionExpandedInlineStatus {
			m.status = "Connected"
		}
		restoreJump := m.summaryJumpActive && m.conversation.YOffset == m.summaryJumpTargetY
		returnPinned := m.summaryJumpReturnPinned
		returnY := m.summaryJumpReturnY
		m.summaryJumpActive = false
		if restoreJump && !m.inline {
			if returnPinned {
				m.pinnedToBottom = true
				m.refreshFollowingBottom()
				return
			}
			m.pinnedToBottom = false
			m.updateConversationHeight()
			m.refreshConversation()
			m.conversation.SetYOffset(returnY)
			m.pinnedToBottom = m.conversation.AtBottom()
			return
		}
		m.refreshFollowingBottom()
		return
	}
	if m.expandedPeers == nil {
		m.expandedPeers = make(map[string]bool)
	}
	for _, key := range toExpand {
		m.expandedPeers[key] = true
	}
	m.renderedMessages = nil
	if expandingSummaries {
		if m.inline {
			m.status = compactionExpandedInlineStatus
		} else {
			m.status = compactionExpandedStatus
		}
		m.revealExpandedCompactionSummary()
		return
	}
	m.refreshFollowingBottom()
}
