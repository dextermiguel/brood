package main

import tea "github.com/charmbracelet/bubbletea"

// wheelScrollLines is the transcript movement one wheel notch produces. Three
// lines matches what emulators send natively and keeps a long reply readable
// without overshooting a short one.
const wheelScrollLines = 3

// overlayVisible reports whether a full-screen surface owns the frame. Wheel
// gestures must not scroll the transcript hidden behind an overlay.
func (m model) overlayVisible() bool {
	return m.showAgentSearch || m.showClaudeSessionChoice ||
		m.showAgentList ||
		m.showRewind ||
		m.showLogin || m.showSettings || m.showHelp || m.showVersion || m.showModelList || m.showBoard || m.showWorktreeList
}

// handleMouse routes wheel events to the transcript and left-button events to
// the in-app selection (selection.go). Mouse reporting exists for the wheel:
// without it the emulator translates wheel motion into arrow keys, which are
// the composer's history binding, so scrolling the conversation walked the
// draft through old messages instead. That same capture takes plain
// click-drag away from the emulator, which is why selection cannot be left to
// it: the app implements it.
// Inline mode never enables mouse reporting at all (main.go): not capturing
// the mouse IS the feature — the emulator keeps the wheel, the scrollbar and
// plain click-drag selection. This handler stays inert there for defence in
// depth if a terminal reports mouse events anyway.
func (m model) handleMouse(msg tea.MouseMsg) (model, tea.Cmd) {
	if m.inline || m.overlayVisible() {
		return m, nil
	}
	switch msg.Button {
	case tea.MouseButtonWheelUp:
		if !m.sel.dragging {
			m.clearSelection()
		}
		return m, m.scrollTranscript(-wheelScrollLines)
	case tea.MouseButtonWheelDown:
		if !m.sel.dragging {
			m.clearSelection()
		}
		return m, m.scrollTranscript(wheelScrollLines)
	default:
		if msg.Button == tea.MouseButtonLeft && msg.Action == tea.MouseActionPress {
			if index, ok := m.hitAttachmentChip(msg.X, msg.Y); ok {
				m.removePendingAttachment(index)
				return m, nil
			}
		}
		if cmd, consumed := m.handleSelectionMouse(msg); consumed {
			return m, cmd
		}
	}
	return m, nil
}

// scrollTranscript moves the conversation viewport by whole lines and updates
// follow mode, so scrolling away pins the view and scrolling back to the
// bottom resumes following new output — the same contract PgUp/PgDn honors.
func (m *model) scrollTranscript(lines int) tea.Cmd {
	if lines < 0 {
		m.conversation.LineUp(-lines)
	} else {
		m.conversation.LineDown(lines)
	}
	m.noteUserScroll()
	return m.maybeFetchOlderHistory()
}
