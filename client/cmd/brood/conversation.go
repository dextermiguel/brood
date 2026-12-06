package main

// conversationData is the pure, presentation-free description of the
// transcript: the rendered entries in order, their roles (which drive
// inter-entry spacing), and the peer keys that make rows expandable (ctrl+p).
// deriveConversation builds it in one place so the renderer and the padding
// math can never disagree about which rows exist.
type conversationData struct {
	entries  []string
	roles    []string
	peerKeys []string
	// sources is the durable message behind each entry, in the same order.
	// The inline commit frontier reads it to decide whether an entry is
	// finished enough to print into native scrollback (inline.go).
	sources []message
	// messageEntries counts the entries derived from durable messages; the
	// remainder are pinned peer-steering rows, which are never committable.
	messageEntries int
}

// deriveConversation walks the durable messages against the render memo and
// appends the pinned peer-steering rows. The memo is keyed by message
// identity (the full message value): stable transcript rows must not be sent
// back through Glamour on every streamed delta, so the final assistant row —
// the only one whose value changes while streaming — is the only one
// re-rendered; settled rows compare equal and reuse their terminal text.
// render is injected so the derivation itself stays pure and testable.
func deriveConversation(messages, steer []message, memo []renderedMessage, render func(message) string) (conversationData, []renderedMessage) {
	return deriveConversationAt(messages, steer, memo, func(_ int, entry message) string {
		return render(entry)
	})
}

func deriveConversationAt(messages, steer []message, memo []renderedMessage, render func(int, message) string) (conversationData, []renderedMessage) {
	if len(memo) > len(messages) {
		memo = memo[:len(messages)]
	}
	d := conversationData{
		entries:  make([]string, 0, len(messages)+len(steer)),
		roles:    make([]string, 0, len(messages)+len(steer)),
		peerKeys: make([]string, 0, len(messages)+len(steer)),
	}
	keep := func(entry message, peerKey, rendered string) {
		if rendered == "" {
			return
		}
		d.entries = append(d.entries, rendered)
		d.roles = append(d.roles, entry.role)
		d.peerKeys = append(d.peerKeys, peerKey)
		d.sources = append(d.sources, entry)
	}
	for index, entry := range messages {
		paired := compactionPairKey(messages, index)
		if index < len(memo) && memo[index].message == entry && memo[index].paired == paired {
			keep(entry, memo[index].peerKey, memo[index].rendered)
			continue
		}
		rendered := render(index, entry)
		peerKey := peerMessageKey(entry)
		if index < len(memo) {
			memo[index] = renderedMessage{message: entry, paired: paired, peerKey: peerKey, rendered: rendered}
		} else {
			memo = append(memo, renderedMessage{message: entry, paired: paired, peerKey: peerKey, rendered: rendered})
		}
		keep(entry, peerKey, rendered)
	}
	d.messageEntries = len(d.entries)
	// Direct peer steering is durable conversation traffic. User steering and
	// queued work render in the independently pinned bottom dock.
	for _, entry := range steer {
		if entry.role != "PeerSteering" {
			continue
		}
		d.entries = append(d.entries, render(-1, entry))
		d.roles = append(d.roles, entry.role)
		d.peerKeys = append(d.peerKeys, peerMessageKey(entry))
		d.sources = append(d.sources, entry)
	}
	return d, memo
}

// renderConversation is the pure renderer: conversationData in, one joined
// transcript string out.
func renderConversation(d conversationData) string {
	return joinTranscriptEntries(d.entries, d.roles)
}

// transcriptPaddingRows is the pure bottom-anchor math: when the rendered
// conversation is shorter than the viewport, this many blank lines pad above
// it so the newest message sits against the composer.
func transcriptPaddingRows(contentLines, viewportHeight int) int {
	if viewportHeight <= 0 || contentLines >= viewportHeight {
		return 0
	}
	return viewportHeight - contentLines
}
