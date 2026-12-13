package main

import (
	"fmt"
	"sort"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

// selectActiveAgent points the roster cursor at the open conversation. It
// never adopts a conversation: roster order is a display concern (archived
// subagents can sort first), so defaulting to index 0 opened an arbitrary
// stale agent at boot. An unknown or absent target means a blank terminal.
func (m *model) setRequestedAgent(agentID string) {
	m.activeAgentID = agentID
	m.requestedAgentID = agentID
	m.requestedAgentCheckedAll = false
	m.requestedAgentLookupPending = false
	m.refreshAgentsForRequested = false
}

func (m model) awaitingRequestedAgentLookup() bool {
	return m.requestedAgentID != "" &&
		m.activeAgentID == m.requestedAgentID &&
		!m.showAllAgents &&
		!m.requestedAgentCheckedAll
}

func (m model) protectingRequestedAgent() bool {
	return m.requestedAgentID != "" &&
		m.activeAgentID == m.requestedAgentID &&
		(m.requestedAgentLookupPending || (!m.showAllAgents && !m.requestedAgentCheckedAll))
}

func (m *model) selectActiveAgent() {
	for index, agent := range m.agents {
		if agent.ID != m.activeAgentID {
			continue
		}
		// A scoped terminal must not adopt an agent that belongs to another
		// project (or an unscoped legacy/channel agent): treat an out-of-scope
		// target as absent so it is forgotten and the terminal opens blank.
		if !m.showAllAgents && !m.agentInScope(agent) {
			break
		}
		m.selectedAgent = index
		if m.requestedAgentID == agent.ID {
			m.requestedAgentID = ""
			m.requestedAgentCheckedAll = false
			m.requestedAgentLookupPending = false
		}
		return
	}
	if m.activeAgentID != "" {
		if m.creatingAgent {
			// A roster snapshot taken before this create landed does not mean
			// the new agent is gone; keep the target it is about to become.
			return
		}
		if m.protectingRequestedAgent() {
			// An explicitly requested agent (e.g. --agent across restart) may
			// belong to another project; keep activeAgentID protected until the
			// authoritative show_all=true agents.list response arrives.
			m.clampAgentSelection()
			return
		}
		// The remembered agent is not in this project's roster: forget it so a
		// later boot does not keep chasing it, and fall back to blank.
		forgetLastAgent(m.lastAgentFile)
		m.enterBlankConversation("")
		return
	}
	m.clampAgentSelection()
}

// highlightOpenAgent points the roster cursor at the conversation already on
// screen. selectedAgent is a sticky browse cursor: roster refreshes follow it
// by ID so mid-list navigation is not yanked back to the open agent. Opening
// the list is a new visit, though, and without this the highlight lands on
// whoever was last browsed — or on an arbitrary row after a create — instead
// of the current agent. An archived open conversation is revealed so it can
// stay highlighted; this must not call selectActiveAgent, which forgets a
// missing boot target and blanks the terminal.
func (m *model) highlightOpenAgent() {
	if m.activeAgentID == "" {
		m.clampAgentSelection()
		return
	}
	for _, agent := range m.agents {
		if agent.ID != m.activeAgentID {
			continue
		}
		if agent.Archived {
			m.showArchivedAgents = true
		}
		if agent.Subagent {
			m.showSubagents = true
		}
		if m.selectAgent(agent.ID) {
			return
		}
	}
	m.clampAgentSelection()
}

// enterBlankConversation is the honest empty state: no agent open, nothing
// created, composer focused. The agent is allocated lazily by the first send
// (commands.go sendMessage), so launching in a project the user has never
// used here costs neither an unwanted agent nor a stranger's conversation.
func (m *model) enterBlankConversation(status string) {
	m.creatingAgent = false
	if m.displayedAgentID != "" {
		m.inlineResetFrontier()
		m.resetUserHistory()
	}
	m.activeAgentID = ""
	m.requestedAgentID = ""
	m.requestedAgentCheckedAll = false
	m.requestedAgentLookupPending = false
	m.refreshAgentsForRequested = false
	m.orchestrator = false
	m.pendingOrchestrator = nil
	m.orchestratorUpdateInFlight = false
	m.allowOutsideWorkdir = false
	m.displayedAgentID = ""
	m.messages = nil
	m.summaryJumpActive = false
	m.todos = nil
	m.queuedMessages = 0
	m.queuedInbox = nil
	m.steerCount = 0
	m.steerInbox = nil
	m.optimisticSteers = 0
	m.clearQueueSync()
	m.generationStarted = time.Time{}
	m.loading = false
	m.retrieving = false
	m.loadAfterAgentList = false
	m.createAfterAgentList = false
	m.status = status
	m.composer.Focus()
	m.clampAgentSelection()
}

// adoptLegacyLastAgent resolves the pre-scoping record for the one project
// that actually owns it. Ownership cannot be read off the file, so it is
// confirmed against the roster: the agent must declare this exact project
// root. An unscoped agent is visible from every project and is therefore
// ambiguous - it is dropped rather than resurrected everywhere. A claim
// supersedes the global file so no second project can inherit it.
func (m *model) adoptLegacyLastAgent() {
	candidate := m.legacyAgentID
	if candidate == "" {
		return
	}
	m.legacyAgentID = ""
	if m.projectRoot == "" || m.activeAgentID != "" {
		return
	}
	for _, agent := range m.agents {
		if agent.ID != candidate || agent.ProjectRoot != m.projectRoot {
			continue
		}
		if agent.Subagent || agent.ChannelOwner != "" {
			break
		}
		m.activeAgentID = candidate
		saveLastAgent(m.lastAgentFile, candidate)
		consumeLegacyLastAgent()
		return
	}
}

// selectedAgentID resolves the highlighted roster row to its stable ID; the
// index alone is meaningless across refreshes because the list re-sorts.
func (m model) selectedAgentID() string {
	if m.selectedAgent >= 0 && m.selectedAgent < len(m.agents) {
		return m.agents[m.selectedAgent].ID
	}
	return ""
}

func (m model) agentNameOrID(agentID string) string {
	if agentID == "" {
		return ""
	}
	return m.agentDisplayName(agentID)
}

func (m model) agentPresent(agentID string) bool {
	for _, agent := range m.agents {
		if agent.ID == agentID {
			return true
		}
	}
	return false
}

func (m *model) selectAgent(agentID string) bool {
	for index, agent := range m.agents {
		if agent.ID == agentID {
			m.selectedAgent = index
			return true
		}
	}
	return false
}

// deleteFallbackAgent returns the next visible roster neighbor, wrapping to
// the prior row only at the end. Include archived rows so /delete has the same
// deterministic behavior whether or not the list currently shows them.
func (m model) deleteFallbackAgent(agentID string) string {
	ordered := m
	ordered.showArchivedAgents = true
	entries := ordered.agentListEntries()
	for position, entry := range entries {
		if m.agents[entry.index].ID != agentID {
			continue
		}
		if position+1 < len(entries) {
			return m.agents[entries[position+1].index].ID
		}
		if position > 0 {
			return m.agents[entries[position-1].index].ID
		}
	}
	return ""
}

// prepareDelete remembers a stable roster neighbor before the server removes
// an agent. Agent lists are sorted independently on every refresh, so an index
// alone can point at an unrelated conversation after deletion.
func (m *model) prepareDelete(agentID string) {
	m.deleteAgentID = agentID
	m.deleteFallbackAgentID = m.deleteFallbackAgent(agentID)
	m.deleteFallbackPending = true
	m.deletedActiveAgent = agentID == m.activeAgentID
}

func (m *model) cancelDeletePreparation() {
	m.deleteAgentID = ""
	m.deleteFallbackAgentID = ""
	m.deleteFallbackPending = false
	m.deleteRefreshRequested = false
	m.deletedActiveAgent = false
}

// reconcileDeleteSelection runs against the post-delete inventory. Deleting a
// background conversation leaves the displayed conversation untouched while
// retaining the cursor at the recorded neighbor. Deleting the open one moves
// to that same neighbor and requests its authoritative snapshot. Streamed
// inventories can arrive before the delete response, so retain that identity
// until the refresh requested for this deletion has completed.
func (m *model) reconcileDeleteSelection(refreshComplete bool, previousSelected string) {
	if !m.deleteFallbackPending {
		// Roster refreshes arrive constantly while agents run (status
		// broadcasts, metadata updates) and re-sort the list. Snapping the
		// highlight to the active agent on every refresh yanks the selection
		// away mid-navigation, so re-resolve the user's current row by ID and
		// only fall back to the active agent when that row is gone.
		if m.requestedAgentID == "" && m.agentPresent(m.activeAgentID) && m.selectAgent(previousSelected) {
			return
		}
		m.selectActiveAgent()
		return
	}

	fallback := m.deleteFallbackAgentID
	selected := m.selectAgent(fallback)
	if !selected {
		m.clampAgentSelection()
	}

	activeStillPresent := false
	for _, agent := range m.agents {
		if agent.ID == m.activeAgentID {
			activeStillPresent = true
			break
		}
	}
	if m.deletedActiveAgent || !activeStillPresent {
		if !selected && len(m.agents) > 0 {
			fallback = m.agents[m.selectedAgent].ID
		}
		m.activeAgentID = fallback
		m.displayedAgentID = ""
		m.loadAfterAgentList = fallback != ""
		m.deletedActiveAgent = false
	}
	if refreshComplete {
		m.deleteFallbackAgentID = ""
		m.deleteFallbackPending = false
		m.deleteRefreshRequested = false
	}
}

// rememberAgent records the conversation the terminal should reopen at boot.
// Subagent conversations never qualify: peeking at a worker must not make it
// the boot target - workers archive themselves and their transcripts read as
// random conversations on the next launch.
func (m *model) rememberAgent(agentID string) {
	for _, agent := range m.agents {
		if agent.ID == agentID && agent.Subagent {
			return
		}
	}
	saveLastAgent(m.lastAgentFile, agentID)
}

// openPendingAgent immediately detaches terminal-only state from the previous
// agent while its canonical snapshot is loading. In particular, a running
// agent's generation timestamp must never make the target appear to be
// thinking (or make Escape cancel it) before its snapshot arrives.
func (m *model) openPendingAgent(agentID, status string) {
	m.orchestrator = false
	m.pendingOrchestrator = nil
	m.orchestratorUpdateInFlight = false
	m.allowOutsideWorkdir = false
	for _, agent := range m.agents {
		if agent.ID == agentID {
			m.orchestrator = agent.Orchestrator
			m.allowOutsideWorkdir = agent.AllowOutsideWorkdir
			break
		}
	}
	m.activeAgentID = agentID
	if agentID != m.requestedAgentID {
		m.requestedAgentID = ""
		m.requestedAgentCheckedAll = false
		m.requestedAgentLookupPending = false
		m.refreshAgentsForRequested = false
	}
	m.displayedAgentID = ""
	m.messages = nil
	m.summaryJumpActive = false
	m.clearMarkdownCheckpoint()
	// Inline history is already printed and can never be re-emitted: mark the
	// switch with a separator and start the new conversation below it.
	m.inlineResetFrontier()
	m.resetUserHistory()
	m.todos = nil
	m.queuedMessages = 0
	m.queuedInbox = nil
	m.steerCount = 0
	m.steerInbox = nil
	m.optimisticSteers = 0
	m.clearQueueSync()
	m.historyOmitted = 0
	m.historyLoading = false
	m.loading = true
	m.retrieving = true
	m.status = status
	m.generationStarted = time.Time{}
	m.receiving = false
	m.reasoning = false
	m.currentThought = ""
	m.toolActivity = ""
	m.incomingChars = 0
	m.spinnerFrame = 0
	m.resetComposer()
	m.clearMessageHistoryNavigation()
	m.pinnedToBottom = true
	m.layoutConversation()
	m.refreshConversation()
	m.syncPinnedScroll()
}

// neighborAgent steps the selection through the list in display order, which
// differs from m.agents order once trees nest and inactive agents sink. The
// walk wraps: down on the last row lands on the first, up on the first lands
// on the last, so a long swarm never dead-ends at either edge.
func (m model) neighborAgent(step int) int {
	entries := m.agentListEntries()
	if len(entries) == 0 {
		return 0
	}
	position := 0
	for at, entry := range entries {
		if entry.index == m.selectedAgent {
			position = at
			break
		}
	}
	wrapped := (position+step)%len(entries) + len(entries)
	return entries[wrapped%len(entries)].index
}

// agentsListCmd refreshes the roster in the terminal's current scope. The
// daemon answers with this connection's project by default; show_all is the
// roster's explicit, temporary reveal of every project's agents.
func (m model) agentsListCmd() tea.Cmd {
	if m.showAllAgents {
		return requestCmd(m.backend, "agents.list", map[string]any{"show_all": true})
	}
	return requestCmd(m.backend, "agents.list", nil)
}

// agentInScope reports whether an agent belongs to this terminal's project.
// A gateway session (no scope of its own) sees everything. A scoped terminal
// sees only agents that declare its exact project root: unscoped agents
// (legacy, channel-owned) are hidden by default and surface only through the
// roster's explicit show-all reveal.
func (m model) agentInScope(agent agentSummary) bool {
	return m.projectRoot == "" || agent.ProjectRoot == m.projectRoot
}

// unreadCount reports an agent's unread replies as the list should show them.
// Subagents communicate their results to their parent; their replies are
// not terminal-user notifications and must not affect list badges or order.
// Archived conversations are filed away: a late completion or peer send must
// not badge them, promote them into Active, or inflate the footer total.
// The conversation this terminal is attached to is read by definition, even in
// the window between opening it and rendering its snapshot: activeAgentID
// covers that window, displayedAgentID covers a rendered transcript whose agent
// the terminal has since stopped tracking as active.
func (m model) unreadCount(agent agentSummary) int {
	if agent.Subagent || agent.ChannelOwner == "telegram" || agent.Archived {
		return 0
	}
	if agent.ID == m.displayedAgentID || (m.activeAgentID != "" && agent.ID == m.activeAgentID) {
		return 0
	}
	if agent.Unread > 0 {
		return 1
	}
	return 0
}

// nextUnreadAgent returns the next unread user-facing conversation in roster
// display order. Archived rows are never unread, so they do not need to be
// revealed for the shortcut to match the footer total.
func (m model) nextUnreadAgent() (int, bool) {
	entries := m.agentListEntries()
	if len(entries) == 0 {
		return 0, false
	}

	position := -1
	for at, entry := range entries {
		if m.agents[entry.index].ID == m.displayedAgentID {
			position = at
			break
		}
	}
	for offset := 1; offset <= len(entries); offset++ {
		entry := entries[(position+offset)%len(entries)]
		if m.unreadCount(m.agents[entry.index]) > 0 {
			return entry.index, true
		}
	}
	return 0, false
}

type agentListEntry struct {
	index      int
	treePrefix string
	nested     bool
}

func (m *model) clampAgentSelection() {
	entries := m.agentListEntries()
	if len(entries) == 0 {
		m.selectedAgent = 0
		return
	}
	for _, entry := range entries {
		if entry.index == m.selectedAgent {
			return
		}
	}
	m.selectedAgent = entries[0].index
}

func (m model) agentListEntries() []agentListEntry {
	return m.agentListEntriesAt(time.Now())
}

func (m model) agentListEntriesAt(_ time.Time) []agentListEntry {
	indices := make([]int, 0, len(m.agents))
	for index, agent := range m.agents {
		if agent.Archived && !m.showArchivedAgents {
			continue
		}
		if agent.Subagent && !m.showSubagents {
			continue
		}
		if !m.showAllAgents && !m.agentInScope(agent) {
			continue
		}
		indices = append(indices, index)
	}

	// Conversations form one inbox-like list. Unread work leads, followed by
	// newest meaningful transcript activity. Status never creates a section or
	// changes rank, and streamed deltas do not churn last_active_at, so rows stay
	// stable while a response is arriving and move only when a turn starts or
	// settles.
	sort.SliceStable(indices, func(i, j int) bool {
		left, right := m.agents[indices[i]], m.agents[indices[j]]
		leftActivity, rightActivity := agentActivityTime(left), agentActivityTime(right)
		if !leftActivity.Equal(rightActivity) {
			if leftActivity.IsZero() {
				return false
			}
			if rightActivity.IsZero() {
				return true
			}
			return leftActivity.After(rightActivity)
		}
		return left.ID < right.ID
	})

	if !m.showSubagents {
		entries := make([]agentListEntry, 0, len(indices))
		for _, index := range indices {
			entries = append(entries, agentListEntry{index: index})
		}
		return entries
	}

	visibleByID := make(map[string]int, len(indices))
	for _, index := range indices {
		if id := m.agents[index].ID; id != "" {
			visibleByID[id] = index
		}
	}

	childrenOf := make(map[string][]int)
	roots := make([]int, 0, len(indices))
	for _, index := range indices {
		agent := m.agents[index]
		if agent.Subagent && agent.ParentID != "" {
			if parentIdx, ok := visibleByID[agent.ParentID]; ok && parentIdx != index {
				childrenOf[agent.ParentID] = append(childrenOf[agent.ParentID], index)
				continue
			}
		}
		roots = append(roots, index)
	}

	entries := make([]agentListEntry, 0, len(indices))
	visited := make(map[int]bool, len(indices))
	var appendChildren func(parentID, ancestorPrefix string)
	appendChildren = func(parentID, ancestorPrefix string) {
		children := childrenOf[parentID]
		for i, childIdx := range children {
			if visited[childIdx] {
				continue
			}
			visited[childIdx] = true
			isLast := i == len(children)-1
			connector := "├─ "
			childAncestorPrefix := ancestorPrefix + "│  "
			if isLast {
				connector = "└─ "
				childAncestorPrefix = ancestorPrefix + "   "
			}
			entries = append(entries, agentListEntry{
				index:      childIdx,
				treePrefix: ancestorPrefix + connector,
				nested:     true,
			})
			appendChildren(m.agents[childIdx].ID, childAncestorPrefix)
		}
	}
	for _, rootIdx := range roots {
		if visited[rootIdx] {
			continue
		}
		visited[rootIdx] = true
		entries = append(entries, agentListEntry{index: rootIdx})
		appendChildren(m.agents[rootIdx].ID, "")
	}
	return entries
}

// worktreeLabel is the roster sort key and right-column tag for a linked
// worktree. Empty means the agent is on the checkout; it is never a group
// header.
func worktreeLabel(agent agentSummary) string {
	if strings.TrimSpace(agent.WorkRoot) == "" {
		return ""
	}
	if branch := strings.TrimSpace(agent.GitBranch); branch != "" {
		return branch
	}
	return "worktree"
}

// anyAgentBusy reports whether the roster has anything a stop-all could
// actually stop: a live run or a supervised background job. Background jobs
// only count while the backend is up, matching how the rows label them.
func (m model) anyAgentBusy() bool {
	for _, agent := range m.agents {
		if agent.Status == "running" {
			return true
		}
		if !m.backendStopped && agent.BackgroundJobCount > 0 {
			return true
		}
	}
	return false
}

// stopAllSummary states what the stop actually reached, so a user can tell a
// real interruption from a no-op without reading every row.
func stopAllSummary(runs, jobs int) string {
	switch {
	case runs == 0 && jobs == 0:
		return "Nothing was running"
	case jobs == 0:
		return fmt.Sprintf("Stopped %s", plural(runs, "run", "runs"))
	case runs == 0:
		return fmt.Sprintf("Stopped %s", plural(jobs, "background job", "background jobs"))
	default:
		return fmt.Sprintf("Stopped %s and %s",
			plural(runs, "run", "runs"), plural(jobs, "background job", "background jobs"))
	}
}

func plural(count int, singular, plural string) string {
	if count == 1 {
		return fmt.Sprintf("%d %s", count, singular)
	}
	return fmt.Sprintf("%d %s", count, plural)
}

func (m model) agentStatusIcon(status string) string {
	switch status {
	case "running":
		return agentWorkingStyle.Render(spinnerFrames[m.spinnerFrame%len(spinnerFrames)])
	case "error", "failed", "blocked":
		return toolFailureStyle.Render("!")
	default:
		return ""
	}
}

// agentActivityLabel is the right-column recency stamp from the same
// last_active_at clock that orders the list.
func agentActivityTime(agent agentSummary) time.Time {
	stamp, err := time.Parse(time.RFC3339Nano, agent.LastActiveAt)
	if err != nil {
		stamp, _ = time.Parse(time.RFC3339, agent.LastActiveAt)
	}
	return stamp
}

func agentActivityLabel(agent agentSummary, now time.Time) string {
	return relativeTime(agent.LastActiveAt, now)
}

func relativeTime(iso string, now time.Time) string {
	if iso == "" {
		return ""
	}
	stamp, err := time.Parse(time.RFC3339Nano, iso)
	if err != nil {
		stamp, err = time.Parse(time.RFC3339, iso)
		if err != nil {
			return ""
		}
	}
	elapsed := now.Sub(stamp)
	if elapsed < 0 {
		elapsed = 0
	}
	switch {
	case elapsed < time.Minute:
		return "just now"
	case elapsed < time.Hour:
		return fmt.Sprintf("%dm ago", int(elapsed.Minutes()))
	case elapsed < 24*time.Hour:
		return fmt.Sprintf("%dh ago", int(elapsed.Hours()))
	case elapsed < 30*24*time.Hour:
		days := int(elapsed.Hours() / 24)
		if days < 1 {
			days = 1
		}
		return fmt.Sprintf("%dd ago", days)
	case elapsed < 365*24*time.Hour:
		months := int(elapsed.Hours() / 24 / 30)
		if months < 1 {
			months = 1
		}
		return fmt.Sprintf("%dmo ago", months)
	default:
		years := int(elapsed.Hours() / 24 / 365)
		if years < 1 {
			years = 1
		}
		return fmt.Sprintf("%dy ago", years)
	}
}

func (m model) listWidth() int {
	if m.width <= 0 {
		return 80
	}
	return m.contentWidth()
}

// openAgentSearch opens a focused roster search without changing the active
// conversation. Search includes archived agents so every durable conversation
// remains reachable from the global shortcut.
func (m model) openAgentSearch() (model, tea.Cmd) {
	m.showAgentList = false
	m.showAgentSearch = true
	m.agentSearch.SetValue("")
	m.agentSearch.Width = max(1, m.listWidth()-2)
	m.composer.Blur()
	m.clampAgentSearchSelection()
	return m, m.agentSearch.Focus()
}

func (m model) closeAgentSearch() model {
	m.showAgentSearch = false
	m.agentSearch.Blur()
	m.composer.Focus()
	return m
}

// agentSearchEntries preserves roster order while filtering only the fields
// people use to identify an agent: its name and its routing description.
func (m model) agentSearchEntries() []int {
	ordered := m
	ordered.showArchivedAgents = true
	query := strings.ToLower(strings.TrimSpace(m.agentSearch.Value()))
	matches := make([]int, 0, len(m.agents))
	for _, entry := range ordered.agentListEntries() {
		agent := m.agents[entry.index]
		haystack := strings.ToLower(agent.Name + "\n" + agent.Description)
		if query == "" || strings.Contains(haystack, query) {
			matches = append(matches, entry.index)
		}
	}
	return matches
}

func (m *model) clampAgentSearchSelection() {
	entries := m.agentSearchEntries()
	if len(entries) == 0 {
		m.selectedAgent = 0
		return
	}
	for _, index := range entries {
		if index == m.selectedAgent {
			return
		}
	}
	m.selectedAgent = entries[0]
}

func (m model) neighborSearchAgent(step int) int {
	entries := m.agentSearchEntries()
	if len(entries) == 0 {
		return 0
	}
	position := 0
	for at, index := range entries {
		if index == m.selectedAgent {
			position = at
			break
		}
	}
	wrapped := (position+step)%len(entries) + len(entries)
	return entries[wrapped%len(entries)]
}

func (m model) handleAgentSearchKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.String() {
	case "esc":
		return m.closeAgentSearch(), nil
	case "up":
		m.selectedAgent = m.neighborSearchAgent(-1)
		return m, nil
	case "down":
		m.selectedAgent = m.neighborSearchAgent(1)
		return m, nil
	case "enter", "right":
		entries := m.agentSearchEntries()
		if len(entries) == 0 {
			return m, nil
		}
		return m.openAgent(m.selectedAgent)
	}
	var cmd tea.Cmd
	m.agentSearch, cmd = m.agentSearch.Update(msg)
	m.clampAgentSearchSelection()
	return m, cmd
}

// activeSubagentAncestors returns the ids of every agent with a running or
// compacting (non-archived) subagent anywhere below it. It reads the whole roster, so the
// answer is the same whether workers are shown or hidden in the list. The
// ParentID walk is guarded against self-links and cycles.
func (m model) activeSubagentAncestors() map[string]bool {
	parents := make(map[string]string, len(m.agents))
	for _, agent := range m.agents {
		// Only subagent links count as delegation; other lineage (forks,
		// handoffs) must not propagate a worker's activity.
		if agent.Subagent && agent.ParentID != "" {
			parents[agent.ID] = agent.ParentID
		}
	}
	ancestors := map[string]bool{}
	for _, agent := range m.agents {
		if !agent.Subagent || agent.ParentID == "" || agent.Archived {
			continue
		}
		if agent.Status != "running" && agent.Status != "compacting" {
			continue
		}
		seen := map[string]bool{agent.ID: true}
		for id := agent.ParentID; id != "" && !seen[id]; id = parents[id] {
			seen[id] = true
			ancestors[id] = true
		}
	}
	return ancestors
}

func (m model) agentSearchView() string {
	now := time.Now()
	d := agentListData{width: m.listWidth()}
	entries := m.agentSearchEntries()
	delegated := m.activeSubagentAncestors()
	for _, index := range entries {
		agent := m.agents[index]
		label := agent.Name
		if label == "" {
			label = agent.ID
		}
		row := agentRowData{
			selected: index == m.selectedAgent,
			status:   agent.Status,
			spinner:  spinnerFrames[m.spinnerFrame%len(spinnerFrames)],
			label:    label,
			unread:   m.unreadCount(agent),
			template: strings.TrimSpace(agent.Template),
			model:    agentModelLabel(agent),
			detail:   agentDetailLabel(agent),
			worktree: worktreeLabel(agent),
			activity: agentActivityLabel(agent, now),

			subagentWorking: delegated[agent.ID],
		}
		if row.selected {
			d.selectedRow = len(d.lines)
		}
		d.lines = append(d.lines, agentListLine{kind: agentLineRow, row: row})
	}
	if len(entries) == 0 {
		d.lines = append(d.lines, agentListLine{kind: agentLineHint, text: "No agents match your search."})
	}
	return m.overlayFrame(renderAgentList(d), d.selectedRow, m.agentSearch.View(), "search", m.agentRuntimeSummary())
}

// agentListView renders the conversation list inside the conversation chrome so the
// top bar and Agents ← navbar never move or recolor between views.
// handleAgentListKey drives the agent list overlay. Keys it does not claim
// fall through to the normal composer bindings.
func (m model) handleAgentListKey(msg tea.KeyMsg) (model, tea.Cmd, bool) {
	m.clampAgentSelection()
	entries := m.agentListEntries()
	switch msg.String() {
	case "up", "k":
		m.selectedAgent = m.neighborAgent(-1)
		return m, nil, true
	case "down", "j":
		m.selectedAgent = m.neighborAgent(1)
		return m, nil, true
	case "a":
		m.showArchivedAgents = !m.showArchivedAgents
		m.clampAgentSelection()
		return m, nil, true
	case "w":
		m.showSubagents = !m.showSubagents
		m.clampAgentSelection()
		return m, nil, true
	case "p":
		// Reveal every project's agents, or return to this one. The roster is
		// scoped server-side, so the toggle has to refetch rather than filter.
		m.showAllAgents = !m.showAllAgents
		m.clampAgentSelection()
		return m, m.agentsListCmd(), true
	case "x":
		if len(entries) == 0 {
			return m, nil, true
		}
		agent := m.agents[m.selectedAgent]
		m.prepareDelete(agent.ID)
		if agent.Status == "running" {
			m.cancelDeletePreparation()
			m.status = "Stop the run before deleting"
			return m, nil, true
		}
		m.status = "Deleting agent…"
		return m, requestCmd(m.backend, "agents.delete", map[string]string{"agent_id": m.deleteAgentID}), true
	case "s":
		// Swarm-wide stop: whichever agent owns the work, the roster is
		// where a user sees all of it at once.
		if !m.anyAgentBusy() {
			m.status = "Nothing running to stop"
			return m, nil, true
		}
		m.status = "Stopping all runs…"
		return m, requestCmd(m.backend, "agents.stop_all", map[string]string{}), true
	case "left", "esc":
		if m.activeAgentID != "" {
			m.showAgentList = false
			return m, markReadCmd(m.backend, m.activeAgentID), true
		}
		return m, nil, true
	case "ctrl+o":
		if len(entries) == 0 {
			return m, nil, true
		}
		agent := m.agents[m.selectedAgent]
		m.status = "Copied agent id " + agent.ID
		return m, tea.Batch(copyToClipboardCmd(agent.ID), m.startCopyFlash(copyFlashAgentRow)), true
	case "n", "N":
		return m.openNewAgentTerminal()
	case "right", "enter":
		if len(m.agents) == 0 {
			return m.openNewAgentTerminal()
		}
		if len(entries) == 0 {
			return m, nil, true
		}
		next, cmd := m.openAgent(m.selectedAgent)
		return next, cmd, true
	}
	return m, nil, false
}

// openAgent switches directly to one roster entry. A previously opened
// conversation renders from its durable cache immediately, then reconciles in
// the background so revisiting it never flashes an empty retrieval screen.
func (m model) openAgent(index int) (model, tea.Cmd) {
	return m.loadAgent(index, true)
}

// openUnreadAgent waits for a fresh snapshot instead of showing a cache. An
// unread agent's cache is stale by definition; allowing another right-arrow
// before reconciliation could mark a reply read without ever displaying it.
func (m model) openUnreadAgent(index int) (model, tea.Cmd) {
	return m.loadAgent(index, false)
}

func (m model) loadAgent(index int, useCache bool) (model, tea.Cmd) {
	if index < 0 || index >= len(m.agents) {
		return m, nil
	}
	// A pending create belongs to the view we left, not this conversation.
	m.creatingAgent = false
	m.saveAgentDraft()
	m.saveConversationView()
	m.selectedAgent = index
	agentID := m.agents[index].ID
	m.pendingDraftAgentID = agentID
	cached, hasCache := m.conversationCache[agentID]
	alreadyOpen := m.displayedAgentID == agentID
	if useCache && hasCache && conversationCacheUsable(cached) {
		// The roster is an overlay: this conversation is still the live
		// transcript. Re-applying the last snapshot would regress tokens
		// and wipe events that landed while the list was open. Leave the
		// live view in place and let conversation.get reconcile.
		if alreadyOpen {
			m.activeAgentID = agentID
			m.showAgentList = false
		} else {
			// Restore the painted tail immediately. Do not blank first: that is
			// what made a cache hit feel like a reload. The get below reconciles.
			if !m.restoreConversationView(agentID) {
				m.renderedMessages = nil
			}
			m.setConversation(cached)
		}
	} else if alreadyOpen && useCache {
		m.activeAgentID = agentID
	} else {
		m.openPendingAgent(agentID, "Loading agent…")
	}
	m.showAgentList = false
	m.showAgentSearch = false
	m.agentSearch.Blur()
	m.composer.Focus()
	return m, requestCmd(m.backend, "conversation.get", conversationGetParams(agentID, 0))
}

// openNewAgentTerminal switches to a blank terminal before the backend has
// allocated its ID. Closing the list synchronously makes the key feel
// immediate; loading blocks a second n while the create request is in flight.
func (m model) openNewAgentTerminal() (model, tea.Cmd, bool) {
	if m.creatingAgent {
		return m, nil, true
	}
	m.showAgentList = false
	m.saveAgentDraft()
	m.pendingDraftAgentID = ""
	m.openPendingAgent("", "Connecting…")
	m.creatingAgent = true
	spin := m.startSpinner()
	return m, tea.Batch(requestCmd(m.backend, "agents.create", nil), spin), true
}

func (m model) activeAgentArchived() bool {
	for _, agent := range m.agents {
		if agent.ID == m.activeAgentID {
			return agent.Archived
		}
	}
	return false
}
