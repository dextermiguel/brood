package main

import (
	"github.com/charmbracelet/lipgloss"
)

// Palette: black/slate surfaces with a red accent for navigation, prompts,
// and live agents; amber marks in-flight work; muted green marks success.
// Failure stays a distinct rose-red so it doesn't collapse into brand red.
const (
	accentColor  = "196" // bright red: navigation, prompts, running agents
	accentDeep   = "52"  // deep red/maroon: accent backgrounds
	successColor = "114" // muted green: completed work
	// Claude Code's dark-theme accents, lifted verbatim from its palette
	// (success rgb(78,186,101), warning rgb(255,193,7)): saturated enough to
	// read as accents, softer than the raw ANSI brights they replaced. Under
	// an ANSI256 profile they downgrade to indexes 71 and 214.
	completionColor = "#4eba65" // Claude Code success green: completion accents
	attentionColor  = "#ffc107" // Claude Code warning amber: in-flight work, unread badges
	// Diff hunk bands: saturated enough to read as "added"/"removed" at a
	// glance, dark enough that near-white code stays legible on top.
	diffAddedBg   = "22" // deep green: added-line band
	diffRemovedBg = "52" // deep red: removed-line band
)

var (
	userStyle        = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor)).Bold(true)
	userMessageStyle = lipgloss.NewStyle().Background(lipgloss.Color("236")).Foreground(lipgloss.Color("255"))
	bodyStyle        = lipgloss.NewStyle().Foreground(lipgloss.Color("255")).Bold(true)
	divider          = lipgloss.NewStyle().Foreground(lipgloss.Color("240"))
	hintStyle        = lipgloss.NewStyle().Foreground(lipgloss.Color("250"))
	// offsetStyle is a step off the divider and the hint gray: chrome
	// metadata (provider, model, permission) sits on a rule without
	// competing with body text or fading into the box border.
	offsetStyle    = lipgloss.NewStyle().Foreground(lipgloss.Color("244"))
	commandStyle   = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor)).Bold(true)
	reasoningStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("245"))
	// Memory and system notes are quiet annotations, not alerts. They share
	// the exact style of peer envelopes and reasoning — aliased, not copied,
	// so no transcript annotation can ever drift back to brand red and read
	// as an error. Red in the transcript means failure, nothing else.
	memoryStyle      = reasoningStyle
	systemStyle      = reasoningStyle
	toolCodeStyle    = lipgloss.NewStyle().Foreground(lipgloss.Color("255"))
	toolRunningStyle = lipgloss.NewStyle().Foreground(lipgloss.Color(attentionColor))
	toolSuccessStyle = lipgloss.NewStyle().Foreground(lipgloss.Color(successColor))
	toolFailureStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("203"))
	// One color per meaning in the TODO block: done work shares the tool-call
	// ✓ style (aliased so the greens can never drift apart), accent red marks
	// only the current item's glyph, and task text keeps the terminal's normal
	// color — the current task is set apart by bold alone.
	todoDoneStyle = toolSuccessStyle
	// completionStyle announces finished work loudly: a saturated bold green
	// shared by the copy confirmation and the plan's "X/Y done" progress so
	// the two accents can never drift apart.
	completionStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color(completionColor)).Bold(true)
	copyNoticeStyle  = completionStyle
	todoHeaderStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color("245"))
	todoCurrentStyle = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor)).Bold(true)
	todoTaskStyle    = lipgloss.NewStyle().Bold(true)
	todoPendingStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("250"))
	// Peer messages share the reasoning dim: routine fleet traffic reads at
	// the same quiet level as thinking, never as the user speaking.
	peerMessageStyle = reasoningStyle
	// Diff blocks (diffview.go) reuse the palette: the per-file header counts
	// share the settled green of completed tools and the rose of failures,
	// context and the block header stay at the quiet reasoning gray.
	diffAddedStyle   = toolSuccessStyle
	diffRemovedStyle = toolFailureStyle
	diffContextStyle = reasoningStyle
	diffHeaderStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color("250"))
	// Hunk rows read like a patch in an editor: added and removed lines get a
	// full-width color band (deep green / deep red) so the eye tracks change by
	// shape rather than by squinting at the leading marker, and hunk headers get
	// a neutral slate band that separates them from both. The foregrounds stay
	// near-white for contrast against the saturated backgrounds.
	diffAddedLineStyle   = lipgloss.NewStyle().Background(lipgloss.Color(diffAddedBg)).Foreground(lipgloss.Color("231"))
	diffRemovedLineStyle = lipgloss.NewStyle().Background(lipgloss.Color(diffRemovedBg)).Foreground(lipgloss.Color("231"))
	diffHunkStyle        = lipgloss.NewStyle().Background(lipgloss.Color("236")).Foreground(lipgloss.Color("250"))
	agentWorkingStyle    = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor))
	agentUnreadStyle     = lipgloss.NewStyle().Foreground(lipgloss.Color(attentionColor)).Bold(true)
	// agentDelegatedStyle marks an idle agent whose subagents are still working:
	// amber, so it never reads as the agent's own (red) run.
	agentDelegatedStyle = lipgloss.NewStyle().Foreground(lipgloss.Color(attentionColor))
)

var priorityStyles = map[string]lipgloss.Style{
	"P0": lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor)).Bold(true),
	"P1": lipgloss.NewStyle().Foreground(lipgloss.Color(attentionColor)),
	"P2": lipgloss.NewStyle().Foreground(lipgloss.Color("245")),
}

var commandMatchStyle = lipgloss.NewStyle().Background(lipgloss.Color(accentDeep)).Foreground(lipgloss.Color("255")).Bold(true)
