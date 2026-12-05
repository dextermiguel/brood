package main

// togglePeerExpansion flips every folded peer envelope between its collapsed
// annotation and its full body. A click on
// one card toggles just that card (fold.go). Ctrl+P remains the all-or-nothing
// keyboard path so every peer body is reachable without a pointer.
func (m *model) togglePeerExpansion() {
	keys := make([]string, 0)
	allExpanded := true
	collect := func(entries []message) {
		for _, entry := range entries {
			key := peerMessageKey(entry)
			if key == "" {
				continue
			}
			keys = append(keys, key)
			if !m.expandedPeers[key] {
				allExpanded = false
			}
		}
	}
	collect(m.messages)
	collect(m.steerInbox)
	if len(keys) == 0 {
		m.status = "No folded messages to expand"
		return
	}
	if allExpanded {
		m.expandedPeers = nil
		m.renderedMessages = nil
		m.refreshFollowingBottom()
		return
	}
	if m.expandedPeers == nil {
		m.expandedPeers = make(map[string]bool)
	}
	for _, key := range keys {
		m.expandedPeers[key] = true
	}
	m.renderedMessages = nil
	m.refreshFollowingBottom()
}
