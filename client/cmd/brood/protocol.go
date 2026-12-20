package main

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"
)

func (m *model) applyProtocol(envelope protocolMessage) {
	request := requestContext{}
	if (envelope.Type == "response" || (envelope.Type == "error" && envelope.ID != "")) && m.backend != nil {
		request, _ = m.backend.takeRequest(envelope.ID)
	}
	if request.method == "curator.get" || request.method == "curator.set" {
		m.receiveCurator(envelope, request)
		return
	}
	if envelope.Type == "error" {
		if request.method == "daemon.restart_terminals" && m.devUpdating && m.devUpdateTarget != "" && !m.devUpdateDaemonRestarting {
			warn := "could not notify peer terminals"
			if envelope.Error != "" {
				warn = fmt.Sprintf("could not notify peer terminals: %s", envelope.Error)
			}
			m.devUpdateWarning = appendDevUpdateWarning(m.devUpdateWarning, warn)
			m.devUpdateBroadcastID = 0
			m.devUpdateNeedsDaemonRestart = true
			m.status = "Restarting daemon… (" + warn + ")"
			return
		}
		if request.method == "conversation.steer" {
			m.rollbackOptimisticSteer()
		}
		if request.method == "conversation.steer" || request.method == "conversation.unqueue" || request.method == "conversation.unsteer" || envelope.ID == "" {
			m.clearQueueSync()
		}
		if request.method == "agents.create" || request.method == "conversation.new" || request.method == "conversation.fork" || request.method == "worktree.create" || envelope.ID == "" {
			m.pendingOrchestrator = nil
		}
		if request.method == "agents.update" || envelope.ID == "" {
			m.orchestratorUpdateInFlight = false
		}
		if envelope.ID == "" || (request.method == "agents.update" && m.pendingPersistent != nil && m.pendingPersistent.requestID == envelope.ID) {
			m.pendingPersistent = nil
		}
		if request.method == "agents.list" {
			m.requestedAgentLookupPending = false
		}
		backendExit := envelope.Event == "backend.exited" || envelope.Event == "backend.restarting" || envelope.Error == "Elixir backend stopped"
		devUpdateInFlight := m.devUpdating && (m.devUpdateTarget == "" || m.devUpdateBroadcastID != 0 || m.devUpdateDaemonRestarting || m.devUpdateNeedsDaemonRestart)
		if envelope.ID == "" && !backendExit && !devUpdateInFlight {
			m.devUpdating = false
			m.devUpdateTarget = ""
			m.devUpdateWarning = ""
			m.devUpdateBroadcastID = 0
			m.devUpdateNeedsDaemonRestart = false
			m.devUpdateDaemonRestarting = false
		}
		m.creatingAgent = false
		m.retrieving = false
		m.loading = false
		if !m.devUpdating {
			m.updating = false
		}
		m.status = envelope.Error
		if backendExit {
			m.backendStopped = true
			m.curatorPanel = curatorPanel{open: m.curatorPanel.open}
			// Every agent process lived inside this BEAM. Invalidate cached live
			// states so list/search overlays cannot advertise stale work.
			for index := range m.agents {
				if status := m.agents[index].Status; status == "running" || status == "compacting" {
					m.agents[index].Status = "inactive"
				}
				m.agents[index].BackgroundJobCount = 0
			}
			m.jobsList = nil
			m.schedules = nil
			// In-flight image uploads die with the socket; drop their chips
			// so the composer cannot stay on "uploading…" after reconnect.
			m.failUploadingAttachments("Lost the connection while uploading — attach the image again")
			// A staged update deliberately exits the daemon (exit 75); the
			// supervisor relaunches it. Render that as an expected restart.
			if m.updateRestarting {
				m.status = updateRestartingStatus
			}
		}
		return
	}
	if envelope.Type == "response" {
		m.applyResponse(envelope, request)
		return
	}
	if (envelope.Event == "assistant.cancelled" || envelope.Event == "assistant.failed") &&
		m.compactingBelongsTo(envelope.AgentID) {
		m.clearCompacting()
	}
	if envelope.Event == "agent.updated" {
		m.onAgentUpdated(envelope)
		return
	}
	if envelope.Event == "agents.updated" {
		m.onAgentsUpdated(envelope)
		return
	}
	if envelope.AgentID != "" && envelope.AgentID != m.activeAgentID {
		if envelope.Event == "metadata.updated" && envelope.Metadata != nil {
			// /limit is per-model. A sibling conversation must not keep a
			// stale cached window until the user happens to reopen it.
			m.cacheConversationContextLimit(envelope.AgentID, *envelope.Metadata)
		}
		if envelope.Event == "conversation.replaced" && envelope.Conversation != nil {
			if m.conversationCache == nil {
				m.conversationCache = make(map[string]conversationPayload)
			}
			m.conversationCache[envelope.Conversation.AgentID] = *envelope.Conversation
			delete(m.conversationViews, envelope.Conversation.AgentID)
		} else {
			// Durable stream events must advance the switch cache. Otherwise
			// reopen paints the last visit and stays there until a later refresh.
			m.rememberConversationEvent(envelope.AgentID, envelope)
		}
		if envelope.Event == "conversation.compact_skipped" {
			if cached, ok := m.conversationCache[envelope.AgentID]; ok {
				cached.Status = "idle"
				m.conversationCache[envelope.AgentID] = cached
			}
		}
		if (envelope.Event == "conversation.replaced" || envelope.Event == "conversation.compact_skipped") &&
			m.compactingBelongsTo(envelope.AgentID) {
			m.clearCompacting()
		}
		// Keep fleet runtime state current even though transcript details belong
		// only to the open conversation. Without this, the footer stays stale
		// until opening the roster triggers agents.list.
		switch envelope.Event {
		case "run.started":
			m.setAgentRuntimeStatus(envelope.AgentID, "running")
		case "assistant.completed", "assistant.cancelled", "assistant.failed":
			m.setAgentRuntimeStatus(envelope.AgentID, "idle")
		case "conversation.compacting":
			m.setAgentRuntimeStatus(envelope.AgentID, "compacting")
		case "conversation.replaced", "conversation.compact_skipped":
			m.clearAgentCompactingStatus(envelope.AgentID)
		}
		// A finalized turn — or a turn that cannot continue without the user —
		// makes the agent unread exactly once. Stream deltas and intermediate
		// durable messages never affect unread state; agents.list later
		// reconciles this optimistic boolean with the durable server value.
		switch envelope.Event {
		case "assistant.completed", "question.pending", "secret.pending":
			m.bumpUnread(envelope.AgentID)
		}
		return
	}
	m.applyEvent(envelope)
}

// bumpUnread marks a background agent unread. Subagents report to their parent,
// channel-owned conversations notify their channel, and archived conversations
// are filed away, so none of those create a user-visible unread.
func (m *model) bumpUnread(agentID string) {
	// A finalized turn in another conversation invalidates any read this
	// terminal acknowledged for it earlier.
	if m.acknowledgedReadAgentID == agentID {
		m.acknowledgedReadAgentID = ""
	}
	for index := range m.agents {
		agent := m.agents[index]
		if agent.ID == agentID && !agent.Subagent && agent.ChannelOwner != "telegram" && !agent.Archived {
			m.agents[index].Unread = 1
			return
		}
	}
}

// applyResponse folds a request/response payload into the model.
func (m *model) applyResponse(envelope protocolMessage, request requestContext) {
	// board.snapshot carries cards/todos the shared result struct below has no
	// room for; decode it on its own rather than widen every response's shape.
	if request.method == "board.snapshot" {
		m.applyBoardSnapshot(envelope.Result)
		return
	}
	if request.method == "mesh.status" {
		m.applyMeshStatus(envelope.Result)
		return
	}
	if request.method == "processes.list" {
		m.applyProcessesList(envelope.Result)
		return
	}
	if request.method == "schedules.list" {
		m.applySchedulesList(envelope.Result)
		return
	}
	if request.method == "project.files" {
		m.applyProjectFiles(envelope.Result)
		return
	}
	if request.method == "daemon.restart_terminals" {
		if m.devUpdating && m.devUpdateTarget != "" && !m.devUpdateDaemonRestarting {
			var res struct {
				Broadcasted bool   `json:"broadcasted"`
				Error       string `json:"error"`
			}
			warn := ""
			if err := json.Unmarshal(envelope.Result, &res); err != nil {
				warn = fmt.Sprintf("could not notify peer terminals: invalid response (%v)", err)
			} else if res.Error != "" {
				warn = fmt.Sprintf("could not notify peer terminals: %s", res.Error)
			} else if !res.Broadcasted {
				warn = "could not notify peer terminals"
			}
			if warn != "" {
				m.devUpdateWarning = appendDevUpdateWarning(m.devUpdateWarning, warn)
				m.status = "Restarting daemon… (" + warn + ")"
			}
			m.devUpdateBroadcastID = 0
			m.devUpdateNeedsDaemonRestart = true
		}
		return
	}
	var result struct {
		Conversation *conversationPayload `json:"conversation"`
		Agents       []agentSummary       `json:"agents"`
		AgentNames   map[string]string    `json:"agent_names"`
		Agent        *agentSummary        `json:"agent"`
		Models       []modelStatus        `json:"models"`
		Auth         *authReport          `json:"auth"`
		Channels     []channelSummary     `json:"channels"`
		Channel      *channelSummary      `json:"channel"`
		DefaultModel *struct {
			Provider string `json:"provider"`
			Model    string `json:"model"`
		} `json:"default_model"`
		Defaults       *defaultsPayload `json:"defaults"`
		ProjectRoot    string           `json:"project_root"`
		ShowAll        bool             `json:"show_all"`
		AgentLimit     int              `json:"agent_limit"`
		LiveAgentCount int              `json:"live_agent_count"`
		Text           string           `json:"text"`
		Path           string           `json:"path"`
		MediaType      string           `json:"media_type"`
		Sha256         string           `json:"sha256"`
		Bytes          int              `json:"bytes"`
		Version        string           `json:"version"`
		QueueCount     int              `json:"queue_count"`
		StoppedRuns    int              `json:"stopped_runs"`
		StoppedJobs    int              `json:"stopped_jobs"`
		Index          int              `json:"index"`
		Error          string           `json:"error"`
		Worktrees      []worktreeInfo   `json:"worktrees"`
		Worktree       *worktreeInfo    `json:"worktree"`
	}
	if err := jsonUnmarshal(envelope.Result, &result); err != nil {
		m.loading = false
		m.status = err.Error()
		return
	}
	if result.Error != "" {
		if request.method == "secret.submit" || request.method == "secret.cancel" {
			m.secretSaving = false
			m.status = result.Error
			return
		}
		if request.method == "conversation.attach" {

			m.failAttachmentUpload(request.attachName, result.Error)
			return
		}
		if request.method == "conversation.handoff.commit" {
			m.clearHandoff(result.Error)
		}
		if request.method == "server.version" {
			m.versionRefreshing = false
			m.versionError = result.Error
			return
		}
		if (request.method == "agents.close" || request.method == "agents.delete") && request.agentID == m.deleteAgentID {
			m.cancelDeletePreparation()
		}
		if request.method == "conversation.compact" {
			if m.compactingBelongsTo(request.agentID) {
				m.clearCompacting()
				m.layoutConversation()
			}
			if request.agentID != "" && request.agentID != m.activeAgentID {
				return
			}
		}

		// A rejected credential belongs next to the field that produced it, not
		// in the status bar behind a closed overlay.
		if strings.HasPrefix(request.method, "auth.") && m.showLogin {
			m.loginSaving = false
			m.loginError = result.Error
			return
		}
		if strings.HasPrefix(request.method, "channels.") && m.channelEditing {
			m.channelSaving = false
			m.channelError = result.Error
			return
		}
		if request.method == "conversation.steer" {
			m.rollbackOptimisticSteer()
		}
		if request.method == "conversation.steer" || request.method == "conversation.unqueue" || request.method == "conversation.unsteer" {
			m.clearQueueSync()
		}
		if request.method == "models.pin" || request.method == "schedules.list" {
			lower := strings.ToLower(result.Error)
			if strings.Contains(lower, "unknown method") || strings.Contains(lower, "not implemented") {
				if request.method == "schedules.list" {
					m.jobsLoading = false
				}
				return
			}
		}
		m.loading = false
		m.status = result.Error
		// The remembered agent may have been deleted in a previous
		// session; fall back to whatever the live agent list offers
		// instead of stranding the UI on a nonexistent ID. Only the
		// server's agent-gone errors qualify: a transient failure (busy
		// daemon, restart window) must not trigger a fallback, because the
		// fallback conversation is then remembered durably and the user
		// returns to the wrong agent on every later boot.
		agentGone := result.Error == "unknown agent" || result.Error == "invalid agent id"
		if agentGone && request.method == "conversation.get" && request.agentID != "" && request.agentID == m.activeAgentID {
			// Do not adopt whatever conversation tops the roster - after agent
			// churn that is effectively random - and do not force a new agent
			// into existence either. A gone boot target opens the blank
			// terminal; the first send allocates the agent.
			forgetLastAgent(m.lastAgentFile)
			m.enterBlankConversation("")
		}
		return
	}
	if (request.method == "agents.close" || request.method == "agents.delete") && request.agentID == m.deleteAgentID {
		m.deleteAgentID = ""
		m.refreshAgentsAfterDelete = true
		m.deleteRefreshRequested = true
	}
	if request.method == "conversation.attach" ||
		(request.method == "" && result.Path != "" && result.Sha256 != "" && result.MediaType != "" && m.attachmentUploadPending()) {
		m.completeAttachmentUpload(request.attachName, result.Path, result.MediaType, result.Sha256, result.Bytes)
		return
	}
	if request.method == "session.scope" {
		// The daemon normalizes the reported directory; adopt its spelling so
		// roster comparisons and the per-project last-agent record agree.
		if result.ProjectRoot != "" {
			m.projectRoot = result.ProjectRoot
			m.lastAgentFile = lastAgentPathFor(result.ProjectRoot)
			// The daemon's spelling of the root can differ from the one this
			// process detected (symlinks, worktrees), so re-resolve the boot
			// target against the record the daemon's root actually keys.
			if m.activeAgentID == "" && m.displayedAgentID == "" && !m.creatingAgent {
				m.activeAgentID = loadLastAgentForRoot(result.ProjectRoot)
				m.legacyAgentID = legacyLastAgentCandidate(result.ProjectRoot)
			}
		}
		return
	}
	if request.method == "agents.list" && result.Agents != nil {
		if result.ShowAll {
			m.showAllAgents = true
			if m.requestedAgentID != "" {
				m.requestedAgentCheckedAll = true
				m.requestedAgentLookupPending = false
			}
		} else if !m.requestedAgentLookupPending {
			m.showAllAgents = false
		}
	}
	if request.method == "server.version" {
		m.serverVersion = result.Version
		m.versionRefreshing = false
		m.versionError = ""
		return
	}
	if request.method == "conversation.handoff.commit" && m.handoffTargetAgentID != "" {
		m.redirectAgentID = m.handoffTargetAgentID
		m.clearHandoff("Switching agent…")
	}
	if result.Channels != nil {
		m.channels = result.Channels
		if count := m.settingsRowCount(); m.settingsSelected >= count {
			m.settingsSelected = max(0, count-1)
		}
	}
	if result.Channel != nil {
		m.upsertChannel(*result.Channel)
	}
	if request.method == "channels.configure" || request.method == "channels.disable" {
		m.channelSaving = false
		m.channelEditing = false
		m.channelError = ""
		m.channelAllowedUserIDs = ""
		m.channelTokenFile = ""
		m.refreshChannels = true
		action := "configured"
		if request.method == "channels.disable" {
			action = "disabled"
		}
		m.status = channelLabel(m.channelName) + " channel " + action
		return
	}
	if result.Auth != nil {
		m.backend.auth = result.Auth
		m.auth = result.Auth
		m.clampLoginSelection()
		m.applyLoginTarget()
		if request.method == "auth.set" || request.method == "auth.delete" {
			provider, model := "", ""
			if result.DefaultModel != nil {
				provider, model = result.DefaultModel.Provider, result.DefaultModel.Model
			}
			m.applyCredentialChange(request.method, provider, model)
			return
		}
	}
	if result.Models != nil {
		m.modelsLoaded = true
		m.modelAvailability = make(map[string]modelStatus, len(result.Models))
		m.modelCatalog = make([]modelChoice, 0, len(result.Models))
		for _, status := range result.Models {
			m.modelAvailability[modelKey(status.Provider, status.Model)] = status
			m.modelCatalog = append(m.modelCatalog, modelChoice{status.Provider, status.Model, status.Hint})
		}
		if hint := m.unavailableProviderHint(); hint != "" {
			m.status = hint
		}
	}
	if result.Defaults != nil {
		m.applyDefaults(*result.Defaults)
	}
	if request.method == "worktree.list" {
		m.worktrees = result.Worktrees
		m.worktreeLoading = false
		if m.showWorktreeList && m.worktreeConfirm == nil {
			m.status = "Choose a worktree"
		}
	}
	if request.method == "worktree.create" && result.Worktree != nil {
		m.showWorktreeList = false
		m.worktreeConfirm = nil
		if result.Worktree.Created {
			m.status = "Created worktree " + result.Worktree.Branch
		} else {
			m.status = "Opened worktree " + result.Worktree.Branch
		}
	}

	if result.AgentLimit > 0 {
		m.agentLimit = result.AgentLimit
		m.liveAgentCount = result.LiveAgentCount
	}
	if result.Agents != nil && request.sequence >= m.agentRevision {
		previousSelected := m.selectedAgentID()
		previousAgents := m.agents
		m.agents = result.Agents
		m.syncAgentNames(previousAgents, m.agents, result.AgentNames)
		// The server keeps unread set until a read is acknowledged, so a
		// roster snapshot in flight while a turn finalized on screen would
		// otherwise badge the conversation this terminal is attached to.
		m.reconcileRosterUnread()
		m.reconcileDeleteSelection(request.method == "agents.list" && m.deleteRefreshRequested, previousSelected)
		if request.method == "agents.list" {
			if m.awaitingRequestedAgentLookup() {
				// An explicitly requested agent (e.g. --agent across restart)
				// was not in this project's scoped roster; widen to all
				// projects once before deciding whether to open or blank.
				m.showAllAgents = true
				m.requestedAgentCheckedAll = true
				m.requestedAgentLookupPending = true
				m.refreshAgentsForRequested = true
			} else if m.requestedAgentLookupPending {
				// Still waiting for the show_all=true agents.list response;
				// ignore an older scoped snapshot instead of blanking.
			} else if len(m.agents) == 0 {
				// An empty roster (or a roster without the remembered agent) is a
				// blank terminal, not a reason to manufacture a conversation the
				// user never asked for.
				forgetLastAgent(m.lastAgentFile)
				m.enterBlankConversation("")
			} else {
				m.adoptLegacyLastAgent()
				// A roster with agents but no remembered target is still a
				// blank launch. Without this the boot state ("Connecting…",
				// loading) never clears, because nothing below opens a
				// conversation, and the terminal wedges before first input.
				if m.activeAgentID == "" && m.displayedAgentID == "" && !m.creatingAgent && m.loading {
					m.enterBlankConversation("")
				}
			}
		}

		if request.method == "agents.list" && !m.refreshAgentsForRequested && !m.requestedAgentLookupPending && m.displayedAgentID == "" && m.activeAgentID != "" {
			m.loadAfterAgentList = true
		}
	}
	if request.method == "agents.create" || request.method == "conversation.new" || request.method == "conversation.fork" || request.method == "worktree.create" {
		m.creatingAgent = false
	}
	if request.method == "agents.stop_all" {
		m.status = stopAllSummary(result.StoppedRuns, result.StoppedJobs)
	}
	var persistentAck *pendingPersistentUpdate
	if request.method == "agents.update" && m.pendingPersistent != nil && m.pendingPersistent.requestID == envelope.ID {
		persistentAck = m.pendingPersistent
		m.pendingPersistent = nil
		if persistentAck.enable && persistentAck.previousEffort != "" {
			if m.savedOrdinaryEffort == nil {
				m.savedOrdinaryEffort = map[string]string{}
			}
			m.savedOrdinaryEffort[persistentAck.restoreKey] = persistentAck.previousEffort
		}
	}
	if result.Agent != nil {
		// agents.create and agents.update both answer with an agent
		// summary; replace in place on update so the list has no
		// duplicates.
		prevName := m.agentDisplayName(result.Agent.ID)
		replaced := false
		for index := range m.agents {
			if m.agents[index].ID == result.Agent.ID {
				m.agents[index] = *result.Agent
				replaced = true
			}
		}
		if !replaced {
			m.agents = append(m.agents, *result.Agent)
		}
		m.recordAgentName(prevName, *result.Agent)
		if request.method == "agents.create" || request.method == "conversation.new" || request.method == "conversation.fork" || request.method == "worktree.create" {
			m.activeAgentID = result.Agent.ID
			m.agentRevision = max(m.agentRevision, request.sequence)
		}
		// /archive opens the roster; a summary on this reply must not bounce
		// the user back into the conversation they just hid.
		if request.method != "agents.archive" {
			m.showAgentList = false
		}
		if result.Agent.ID == m.activeAgentID {
			if result.Agent.Provider != "" {
				m.provider = result.Agent.Provider
			}
			m.fastMode = result.Agent.FastMode
			if request.method == "agents.update" {
				m.orchestratorUpdateInFlight = false
			}
			if result.Agent.Effort != "" {
				m.effort = result.Agent.Effort
			}
			if m.pendingOrchestrator == nil {
				m.orchestrator = result.Agent.Orchestrator
			}
			m.permissionMode = result.Agent.PermissionMode
			m.allowOutsideWorkdir = result.Agent.AllowOutsideWorkdir
			if result.Agent.Model != "" {
				m.model = result.Agent.Model
				m.status = fmt.Sprintf("%s/%s · %s", m.provider, m.model, m.effort)
			}
			if result.Agent.ContextLimit > 0 {
				m.contextLimit = result.Agent.ContextLimit
			}
			m.cacheModelContextLimit(result.Agent.Provider, result.Agent.Model, result.Agent.ContextLimit)
			if persistentAck != nil {
				applied := result.Agent.Effort
				if applied == "" {
					applied = persistentAck.targetEffort
				}
				m.effort = applied
				if applied == "persistent" {
					m.status = "Persistent mode enabled for " + result.Agent.Model
					m.appendSystemReceipt("Persistent mode enabled for " + result.Agent.Model)
				} else {
					m.status = "Effort set to " + applied + " · remembered for " + result.Agent.Model
					m.appendSystemReceipt("Effort set to " + applied + " for " + result.Agent.Model)
				}
			}
		}
	}
	// conversation.unqueue answers with the popped text: put it back into the
	// composer for editing (the inbox.popped event already removed its row).
	if request.method == "conversation.steer" || request.method == "conversation.unqueue" || request.method == "conversation.unsteer" {
		m.clearQueueSync()
	}
	if request.method == "conversation.unqueue" && result.Text != "" {
		// A reply for a conversation the user has since left must not reach the
		// composer of the one now open. The pop itself still reconciles through
		// inbox.popped on the ordered event stream.
		// The blank terminal's empty id is a real mismatch, not a reason to
		// waive the check: leaking A's popped text there would deliver it to
		// whichever agent the next send creates.
		if request.agentID != "" && request.agentID != m.activeAgentID {
			return
		}
		// Reconcile from the response as well as inbox.popped. Transport tasks
		// are concurrent, so either may arrive first; onInboxPopped is idempotent
		// against the authoritative queue count.
		m.onInboxPopped(protocolMessage{Index: result.Index, QueueCount: result.QueueCount})
		// This is a round trip: ↑ fired on an empty composer, but the user may
		// have started typing before the reply landed. Their live draft wins —
		// overwriting it is the "composer randomly became an older message"
		// bug. Nothing is lost, because a queued message was sent and so is
		// already recallable from history.
		if strings.TrimSpace(m.composer.Value()) != "" {
			m.status = "Recalled a queued message — your draft was kept, press ↑ to reach it"
			m.layoutConversation()
			return
		}
		m.composer.SetValue(result.Text)
		m.composer.CursorEnd()
		m.clearMessageHistoryNavigation()
		m.syncComposerHeight()
		m.layoutConversation()
		return
	}
	if result.Conversation != nil && m.acceptsConversationResponse(request, *result.Conversation) {
		if request.method == "conversation.get" && request.historyBefore > 0 {
			m.prependConversationHistory(*result.Conversation)
		} else {
			m.setConversation(*result.Conversation)
		}
	}
}

// applyEvent fans a stream event out to its handler. Adding an event means
// adding one case here and one function; existing handlers stay untouched.
func (m *model) applyEvent(envelope protocolMessage) {
	if envelope.AgentID != "" {
		m.rememberConversationEvent(envelope.AgentID, envelope)
	}
	switch envelope.Event {
	case "handoff.requested":
		m.onHandoffRequested(envelope)
	case "handoff.committed":
		m.onHandoffCommitted(envelope)
	case "conversation.compacting":
		m.onConversationCompacting(envelope)
	case "conversation.compact_skipped":
		m.onConversationCompactSkipped(envelope)
	case "conversation.replaced":
		m.onConversationReplaced(envelope)
	case "metadata.updated":
		m.onMetadataUpdated(envelope)
	case "todos.updated":
		m.onTodosUpdated(envelope)
	case "mesh.changed":
		if envelope.Mesh != nil {
			changed := meshRemoteNamesChanged(m.mesh, *envelope.Mesh)
			m.mesh = *envelope.Mesh
			if changed {
				m.invalidateTranscriptNames()
			}
		}
	case "schedules.changed":
		m.schedules = envelope.Schedules
		m.clampJobsSelection()
	case "memory.updated":
		m.onMemoryUpdated(envelope)
	case "goal.updated":
		m.onGoalUpdated(envelope)
	case "inbox.queued":
		m.onInboxQueued(envelope)
	case "inbox.steering":
		m.onInboxSteering(envelope)
	case "inbox.unsteered":
		m.onInboxUnsteered(envelope)
	case "inbox.popped":
		m.onInboxPopped(envelope)
	case "inbox.drained":
		m.onInboxDrained(envelope)
	case "run.started":
		m.onRunStarted(envelope)
	case "message.created":
		m.onMessageCreated(envelope)
	case "question.pending":
		m.setPendingQuestion(envelope.Question)
		// An idle Brood.ask is a finalized, question-halted turn: the server
		// marks the agent unread for detached terminals. The picker is on
		// screen here, so acknowledge it like any other finalization.
		m.markAttachedConversationRead(envelope.AgentID)
	case "question.cleared":
		m.clearPendingQuestion()
	case "secret.pending":
		m.setPendingSecret(envelope.Secret)
		m.markAttachedConversationRead(envelope.AgentID)
	case "secret.cleared":
		m.clearPendingSecret()
	case "secret.stored":
		m.clearPendingSecret()
	case "manual_approval.pending":
		m.queueManualApproval(manualApprovalPayload{
			CallID:      envelope.CallID,
			Tool:        envelope.Tool,
			Description: envelope.Description,
			Source:      envelope.Source,
			Reason:      envelope.Reason,
		})
	case "manual_approval.resolved":
		m.dropManualApproval(envelope.CallID)
	case "permission.approval.started":
		m.onPermissionClassifierStarted(envelope)
	case "permission.approval.completed":
		m.onPermissionClassifierCompleted(envelope)
	case "tool.call.delta":
		m.onToolCallDelta(envelope)
	case "tool.discarded":
		m.onToolDiscarded(envelope)
	case "tool.started":
		m.onToolStarted(envelope)
	case "tool.output":
		m.onToolOutput(envelope)
	case "tool.completed":
		m.onToolCompleted(envelope)
	case "reasoning.part":
		m.onReasoningPart(envelope)
	case "reasoning.delta":
		m.onReasoningDelta(envelope)
	case "assistant.delta":
		m.onAssistantDelta(envelope)
	case "message.completed":
		m.onMessageCompleted(envelope)
	case "assistant.completed":
		m.onAssistantCompleted(envelope)
	case "assistant.cancelled":
		m.onAssistantCancelled(envelope)
	case "assistant.failed":
		m.onAssistantFailed(envelope)
	case "update_progress":
		m.onUpdateProgress(envelope)
	case "update_failed":
		m.onUpdateFailed(envelope)
	case "update_current":
		m.onUpdateCurrent(envelope)
	case "update_staged":
		m.onUpdateStaged(envelope)
	case "terminal_installed":
		m.onTerminalInstalled(envelope)
	case "terminal_restart":
		m.onTerminalRestart(envelope)
	case "update_available":
		if m.backend == nil || !m.backend.remote {
			m.updateAvailable = envelope.Version
		}
	}
}

func (m *model) onAgentUpdated(envelope protocolMessage) {
	if envelope.Agent == nil {
		return
	}
	prevName := m.agentDisplayName(envelope.Agent.ID)
	for index := range m.agents {
		if m.agents[index].ID == envelope.Agent.ID {
			m.agents[index] = *envelope.Agent
			m.recordAgentName(prevName, *envelope.Agent)
			m.reconcileRosterUnread()
			return
		}
	}
	m.agents = append(m.agents, *envelope.Agent)
	m.recordAgentName(prevName, *envelope.Agent)
	m.reconcileRosterUnread()
}

func (m *model) onAgentsUpdated(envelope protocolMessage) {
	previousSelected := m.selectedAgentID()
	previousAgents := m.agents
	m.agents = envelope.Agents
	m.syncAgentNames(previousAgents, m.agents, envelope.AgentNames)
	m.reconcileRosterUnread()
	if envelope.AgentLimit > 0 {
		m.agentLimit = envelope.AgentLimit
	}
	m.liveAgentCount = envelope.LiveAgentCount
	m.reconcileDeleteSelection(false, previousSelected)
}

func jsonUnmarshal(data []byte, value any) error { return json.Unmarshal(data, value) }

// acceptsConversationResponse rejects stale replies from requests for an
// agent that is no longer selected. Protocol responses can arrive out of order.
func (m *model) acceptsConversationResponse(request requestContext, conversation conversationPayload) bool {
	if request.method == "agents.create" || request.method == "conversation.new" || request.method == "conversation.fork" || request.method == "worktree.create" {
		return true
	}
	// A newest-page GET may have captured the turn before a replacement.
	// Its smaller raw history cannot supersede the newer boundary and run
	// state. Older-page replies are reconciled separately by absolute offset.
	if request.method == "conversation.get" && request.historyBefore == 0 &&
		conversation.HistoryTotal > 0 && conversation.HistoryTotal < m.conversationCache[conversation.AgentID].HistoryTotal {
		return false
	}
	// Mutation responses are never authoritative conversation snapshots. Their
	// inbox and transcript transitions arrive on the ordered event stream. A
	// delayed send/steer response can predate inbox.drained yet arrive after the
	// run settles; applying it would resurrect an already-delivered queued row.
	if request.method == "conversation.send" || request.method == "conversation.steer" ||
		request.method == "conversation.unsteer" || request.method == "conversation.compact" {
		return false
	}
	if request.agentID == "" {
		return true
	}
	if m.activeAgentID == "" {
		return false
	}
	return request.agentID == m.activeAgentID && (conversation.AgentID == "" || conversation.AgentID == m.activeAgentID)
}

// runStartTime resolves a server-reported run start, falling back to the
// caller's clock for an older daemon or a malformed timestamp.
func runStartTime(reported string, fallback time.Time) time.Time {
	if reported == "" {
		return fallback
	}

	parsed, err := time.Parse(time.RFC3339, reported)
	if err != nil {
		return fallback
	}

	return parsed.Local()
}

func (m *model) setConversation(conversation conversationPayload) {
	// Pending chips belong to the conversation they were staged in: image
	// bytes are stored under that agent, so a switch drops them.
	if conversation.AgentID != "" && m.displayedAgentID != "" && conversation.AgentID != m.displayedAgentID {
		m.pendingAttachments = nil
	}
	if conversation.AgentID != "" && conversation.AgentID != m.displayedAgentID {
		m.summaryJumpActive = false
	}
	if conversation.AgentID != "" {
		m.activeAgentID = conversation.AgentID
		if m.conversationCache == nil {
			m.conversationCache = make(map[string]conversationPayload)
		}
		// Keep the last authoritative snapshot for each visited conversation.
		// A later switch renders this immediately while a fresh snapshot still
		// travels over the protocol and reconciles any background changes.
		m.conversationCache[conversation.AgentID] = conversation
	}
	m.applyMetadata(conversation)
	m.runMode = conversation.RunMode
	m.claudeSessionCompatible = conversation.ClaudeSessionCompatible
	m.claudeSessionModel = conversation.ClaudeSessionModel
	incoming := fromAPI(conversation.Messages)
	live := liveTurnEntries(conversation)
	// Same open transcript extended by a snapshot: keep the user's scroll pin.
	// Agent switches and full replacements re-enter follow mode.
	// The rows the open transcript already holds for this unsettled turn are
	// not in the snapshot's stored transcript, so they must not take part in
	// the prefix comparison: a streamed draft counted as history makes every
	// mid-turn snapshot look like a different conversation and wipes the live
	// turn off the screen.
	base, liveTail := splitLiveTail(m.messages, incoming)
	sameAgent := conversation.AgentID == m.displayedAgentID
	sameOpen := sameAgent && persistentPrefix(base, incoming)
	if sameOpen {
		history := appendNewPersistentMessages(base, incoming)
		// The live rows already on screen start here. Reconciliation is scoped
		// to that window so a live buffer can only ever match the row it came
		// from, never a settled row of the same role sitting in history.
		liveFrom := len(history)
		// A cache captured mid-turn still lists a call as running. The snapshot
		// that follows stores it as completed, so the peeled live card would be
		// re-attached below its own settled row and stay there: mergeLiveTurn
		// reconciles and appends but never removes, and indexOfLiveTool refuses
		// to fold a live buffer into a settled card.
		tail := dropSettledLiveTools(history, liveTail)
		m.messages = mergeLiveTurn(append(history, tail...), live, liveFrom)
	} else if sameAgent {
		// A newest-N refresh of the open conversation: keep already-loaded
		// older rows when the incoming window overlaps the end we have.
		if history, ok := mergeHistoryWindow(base, incoming); ok {
			liveFrom := len(history)
			tail := dropSettledLiveTools(history, liveTail)
			m.messages = mergeLiveTurn(append(history, tail...), live, liveFrom)
		} else {
			m.messages = append(incoming, live...)
			m.pinnedToBottom = true
			m.historyOmitted = conversation.HistoryOmitted
			m.inlineResetFrontier()
		}
	} else {
		m.messages = append(incoming, live...)
		m.pinnedToBottom = true
		m.historyOmitted = conversation.HistoryOmitted
		// A wholesale replacement invalidates the inline print frontier: the
		// rows above it belong to a transcript that is no longer on screen.
		m.inlineResetFrontier()
	}
	m.syncUserHistory()
	m.displayedAgentID = conversation.AgentID
	// An authoritative snapshot rendered on screen is locally read. A
	// conversation.get also advances the durable marker, while live replies are
	// followed by conversation.read. Mirror the visible state immediately so
	// repeated right-arrow presses continue to the next unread conversation
	// without waiting for another agents.list response.
	for index := range m.agents {
		if m.agents[index].ID == conversation.AgentID {
			m.agents[index].Unread = 0
			break
		}
	}
	m.rememberAgent(conversation.AgentID)
	m.todos = conversation.Todos
	m.clearQueueSync()
	m.optimisticSteers = 0
	m.queuedInbox = fromAPI(userQueueMessages(conversation.QueuedMessages))
	for index := range m.queuedInbox {
		m.queuedInbox[index].role = queuedRole(m.queuedInbox[index].role)
	}
	m.queuedMessages = len(m.queuedInbox)
	m.steerCount = len(conversation.SteeredMessages)
	m.steerInbox = fromAPI(userQueueMessages(conversation.SteeredMessages))
	for index := range m.steerInbox {
		if m.steerInbox[index].role == "Peer" {
			m.steerInbox[index].role = "PeerSteering"
		} else {
			m.steerInbox[index].role = "Steering"
		}
	}
	m.steerCount = userSteerCount(m.steerInbox)
	m.retrieving = false
	m.historyFillBlocked = false
	// Settle leftover spinners only when this snapshot is idle and we are not
	// already in a newer run: a delayed cancel snapshot must not freeze a tool
	// the user has since started.
	wasGenerating := m.isGenerating()
	m.loading = conversation.Status == "running"
	switch conversation.Status {
	case "compacting":
		m.setAgentRuntimeStatus(conversation.AgentID, "compacting")
	case "running":
		m.setAgentRuntimeStatus(conversation.AgentID, "running")
	case "idle":
		m.setAgentRuntimeStatus(conversation.AgentID, "idle")
	default:
		m.clearAgentCompactingStatus(conversation.AgentID)
	}
	switch conversation.Status {
	case "compacting":
		m.startCompacting(conversation.AgentID)
	case "idle", "running":
		if m.compactingBelongsTo(conversation.AgentID) {
			m.clearCompacting()
		}
	}
	if m.loading {
		m.turnCancelled = false
	}
	if !m.loading && !wasGenerating {
		m.settleCancelledTurn()
	}
	if m.loading && (m.generationStarted.IsZero() || !sameAgent) {
		// The run may have started long before this snapshot: opening or
		// reopening a conversation must show the true elapsed time. A switch
		// between two running agents must also replace the previous agent's
		// clock instead of preserving it just because generationStarted is set.
		m.generationStarted = runStartTime(conversation.RunStartedAt, time.Now())
		m.spinnerFrame = 0
	} else if !m.loading {
		m.generationStarted = time.Time{}
	}
	m.applyLiveTurnIndicators(conversation)
	m.status = "Connected"
	// The snapshot is authoritative for pending-question state: switching to
	// an agent with a live ask opens the picker, and a snapshot without one
	// closes any stale overlay.
	m.setPendingQuestion(conversation.PendingQuestion)
	m.setPendingSecret(conversation.PendingSecret)
	m.setPendingManualApprovals(conversation.PendingManualApprovals)

	if m.pendingDraftAgentID == conversation.AgentID {
		m.restoreAgentDraft(conversation.AgentID)
		m.pendingDraftAgentID = ""
	}
	if sameOpen && countPersistent(base) == 0 {
		m.historyOmitted = conversation.HistoryOmitted
	}
	m.layoutConversation()
	m.refreshConversation()
	m.syncPinnedScroll()
	m.saveConversationView()
}

// dropSettledLiveTools removes re-attached live cards for calls the incoming
// history already stores as completed. Keying on "settled in this history"
// rather than "missing from the snapshot's live tools" is deliberate: a call
// opened by tool.started after the snapshot was taken is absent from that list
// too, but has no settled twin, so it must survive.
func dropSettledLiveTools(history, tail []message) []message {
	if len(tail) == 0 {
		return tail
	}
	settled := make(map[string]bool, len(history))
	for _, entry := range history {
		if entry.toolID != "" && (entry.role == "ToolSuccess" || entry.role == "ToolFailure" || entry.role == "ToolCancelled") {
			settled[entry.toolID] = true
		}
	}
	if len(settled) == 0 {
		return tail
	}
	kept := make([]message, 0, len(tail))
	for _, entry := range tail {
		if (entry.role == "ToolRunning" || entry.role == "ToolStreaming") && settled[entry.toolID] {
			continue
		}
		kept = append(kept, entry)
	}
	return kept
}

// isPersistent reports whether an entry also exists in the server's stored
// transcript. Tool rows count: snapshots interleave them with messages, so
// the merge below must line both kinds up or a mid-run snapshot (e.g. the
// cancel response) re-appends history the screen already shows.
func isPersistent(entry message) bool {
	switch entry.role {
	case "Memory":
		// Legacy memory.updated notifications have no stored counterpart.
		return entry.kind == "memory"
	case "You", "Peer", "Sent", "Brood", "System", "ToolSuccess", "ToolFailure", "ToolCancelled":
		return true
	case "Reasoning":
		// The server stores a reasoning row once its summary part closes; an
		// empty placeholder row has no durable counterpart yet.
		return strings.TrimSpace(entry.body) != ""
	}
	return false
}

func samePersistent(entry, incoming message) bool {
	return entry.role == incoming.role && entry.body == incoming.body && entry.code == incoming.code
}

func persistentPrefix(current, incoming []message) bool {
	persistent := make([]message, 0, len(current))
	for _, entry := range current {
		if isPersistent(entry) {
			persistent = append(persistent, entry)
		}
	}
	if len(persistent) > len(incoming) {
		return false
	}
	for index, entry := range persistent {
		if !samePersistent(entry, incoming[index]) {
			return false
		}
	}
	return true
}

func appendNewPersistentMessages(current, incoming []message) []message {
	count := 0
	for _, entry := range current {
		if isPersistent(entry) {
			count++
		}
	}
	return append(current, incoming[count:]...)
}

// cacheConversationContextLimit writes a background conversation's window into
// the switch cache so reopen paints the live per-model limit, not the value
// captured the last time this chat was open. It does not rewrite siblings:
// Responses usage events carry the catalog window, and fanning that out would
// snap every Grok chat back to 500k on each turn. /limit still fans out
// through rememberModelContextLimit.
func (m *model) cacheConversationContextLimit(agentID string, metadata conversationPayload) {
	if agentID == "" {
		return
	}
	cached, ok := m.conversationCache[agentID]
	if !ok || !conversationCacheUsable(cached) {
		// A metadata-only stub has no transcript. Painting it on reopen
		// would blank a conversation that already has a real view.
		return
	}
	if metadata.ContextLimit > 0 {
		cached.ContextLimit = metadata.ContextLimit
	}
	if metadata.Provider != "" {
		cached.Provider = metadata.Provider
	}
	if metadata.Model != "" {
		cached.Model = metadata.Model
	}
	if metadata.InputTokens > 0 {
		cached.InputTokens = metadata.InputTokens
	}
	cached.AgentID = agentID
	m.conversationCache[agentID] = cached
}

// conversationCacheUsable reports whether a cached payload is a real
// snapshot (or a live turn) rather than a metadata stub.
func conversationCacheUsable(cached conversationPayload) bool {
	if cached.AgentID == "" {
		return false
	}
	return len(cached.Messages) > 0 || cached.Draft != "" || len(cached.LiveTools) > 0 ||
		cached.Status == "running" || cached.Status == "compacting"
}

// rememberConversationEvent folds a stream event into an existing switch
// cache so reopen paints the current tail instead of the last snapshot.
// It never creates a cache entry: the first visit still goes through
// conversation.get.
func (m *model) rememberConversationEvent(agentID string, envelope protocolMessage) {
	if agentID == "" || m.conversationCache == nil {
		return
	}
	cached, ok := m.conversationCache[agentID]
	if !ok || cached.AgentID == "" {
		return
	}
	switch envelope.Event {
	case "message.created":
		if envelope.Message != nil {
			cached.Messages = appendCachedMessage(cached.Messages, *envelope.Message)
		}
	case "assistant.delta":
		cached.Draft += envelope.Text
		cached.Status = "running"
	case "run.started":
		cached.Status = "running"
	case "assistant.completed":
		cached.Status = "idle"
		cached.Draft = ""
		cached.LiveTools = nil
		if envelope.Message != nil && strings.TrimSpace(envelope.Message.Text) != "" {
			cached.Messages = appendCachedMessage(cached.Messages, *envelope.Message)
		}
		if envelope.Metadata != nil {
			applyCachedMetadata(&cached, *envelope.Metadata)
		}
	case "assistant.cancelled", "assistant.failed":
		cached.Status = "idle"
		cached.Draft = ""
		cached.LiveTools = nil
	case "metadata.updated":
		if envelope.Metadata != nil {
			applyCachedMetadata(&cached, *envelope.Metadata)
		}
	default:
		return
	}
	m.conversationCache[agentID] = cached
}

func applyCachedMetadata(cached *conversationPayload, metadata conversationPayload) {
	if metadata.InputTokens > 0 {
		cached.InputTokens = metadata.InputTokens
	}
	if metadata.ContextLimit > 0 {
		cached.ContextLimit = metadata.ContextLimit
	}
	if metadata.Provider != "" {
		cached.Provider = metadata.Provider
	}
	if metadata.Model != "" {
		cached.Model = metadata.Model
	}
	if metadata.CachedInputTokens > 0 {
		cached.CachedInputTokens = metadata.CachedInputTokens
	}
	if metadata.Orchestrator != nil {
		v := *metadata.Orchestrator
		cached.Orchestrator = &v
	}
}

func appendCachedMessage(messages []apiMessage, incoming apiMessage) []apiMessage {
	if n := len(messages); n > 0 {
		last := messages[n-1]
		if last.Role == incoming.Role && last.Text == incoming.Text && last.CallID == incoming.CallID {
			return messages
		}
	}
	return append(messages, incoming)
}

// cacheModelContextLimit rewrites every cached snapshot for this provider/model
// so two chats on the same model cannot disagree after /limit.
func (m *model) cacheModelContextLimit(provider, model string, limit int) {
	if limit <= 0 || model == "" {
		return
	}
	for id, cached := range m.conversationCache {
		if cached.Model != model {
			continue
		}
		if provider != "" && cached.Provider != "" && cached.Provider != provider {
			continue
		}
		cached.ContextLimit = limit
		m.conversationCache[id] = cached
	}
}

// rememberModelContextLimit is the optimistic /limit write: same model, every
// cached conversation, plus the install default when this is the default model.
func (m *model) rememberModelContextLimit(provider, model string, limit int, clear bool) {
	m.cacheModelContextLimit(provider, model, limit)
	if provider != m.defaultProvider || model != m.defaultModel {
		return
	}
	if clear {
		m.defaultContextLimit = 0
		return
	}
	m.defaultContextLimit = limit
}

func (m *model) applyMetadata(metadata conversationPayload) {
	m.allowOutsideWorkdir = metadata.AllowOutsideWorkdir != nil && *metadata.AllowOutsideWorkdir
	if metadata.Provider != "" {
		m.provider = metadata.Provider
	}
	if metadata.Model != "" {
		m.model = metadata.Model
	}
	if metadata.ContextLimit > 0 {
		m.contextLimit = metadata.ContextLimit
	}
	m.inputTokens = metadata.InputTokens
	if metadata.Effort != "" {
		m.effort = metadata.Effort
	}
	if metadata.ServiceTier != "" {
		m.serviceTier = metadata.ServiceTier
	}
	m.fastMode = metadata.FastMode
	if metadata.Orchestrator != nil && m.pendingOrchestrator == nil {
		m.orchestrator = *metadata.Orchestrator
	}
	if metadata.PermissionMode != "" {
		m.permissionMode = metadata.PermissionMode
	}
	// Only conversation snapshots and goal.updated events carry goal fields.
	// Provider metadata.updated payloads omit them and must not clear the UI.
	if metadata.GoalStatus != "" {
		m.goal = metadata.Goal
		m.goalStatus = metadata.GoalStatus
		m.goalTurns = metadata.GoalTurns
	}
	m.applyContextAccounting(metadata.Context)
}

// applyContextAccounting resolves the server's context accounting into the
// render-ready model fields, mirroring the web client's contextUsageFor: when
// the payload carries the `context` object (with a real window), those figures
// — used, used_pct, the handoff threshold and imminence, and the source —
// drive the context bar. Only a payload that predates the accounting falls
// back to the legacy measured input tokens. This keeps the TUI's used% (the
// estimate included, before the first provider-measured turn) identical to
// what web and Telegram show, with no second client-side computation.
func (m *model) applyLiveMetadata(metadata conversationPayload) {
	prevAllow := m.allowOutsideWorkdir
	prevPerm := m.permissionMode
	m.applyMetadata(metadata)
	if metadata.AllowOutsideWorkdir == nil {
		m.allowOutsideWorkdir = prevAllow
	}
	if metadata.PermissionMode == "" {
		m.permissionMode = prevPerm
	}
}

func (m *model) applyContextAccounting(acct *contextAccountingPayload) {
	if acct != nil && acct.Limit != nil && *acct.Limit > 0 {
		m.contextLimit = *acct.Limit
		if acct.Used != nil {
			m.contextUsed = *acct.Used
			m.contextUsedKnown = true
		}
		if acct.UsedPct != nil {
			m.contextUsedPct = *acct.UsedPct
			m.contextUsedPctKnown = true
		}
		if acct.CompactsAt != nil {
			m.contextCompactsAt = *acct.CompactsAt
		}
		m.contextCompactImminent = acct.CompactImminent
		m.contextSource = contextSourceOrUnknown(acct.Source)
		return
	}
	// Legacy fallback: no accounting object, so the measured input tokens the
	// older payload carried are the best figure we have.
	m.contextUsed = m.inputTokens
	m.contextUsedKnown = true
	m.contextUsedPct = 0
	m.contextUsedPctKnown = false
	m.contextCompactImminent = false
	m.contextSource = "unknown"
}

// contextSourceOrUnknown normalizes the server's provenance tag, matching the
// web client: anything but "measured"/"estimated" reads as "unknown".
func contextSourceOrUnknown(source string) string {
	switch source {
	case "measured", "estimated":
		return source
	default:
		return "unknown"
	}
}

func injectedMessage(text string) (sender, body string, ok bool) {
	return directedMessage(text, "from")
}

// displayRoleForUser maps a provider "user" row onto what the terminal should
// paint. Role is what the model sees; kind is origin. A user-role row with a
// kind is daemon-generated and must never become a ❯ You bubble.
func displayRoleForUser(msg apiMessage) (role, kind string) {
	kind = msg.Kind
	if kind == "" && backgroundJobText(msg.Text) {
		kind = "background"
	}
	switch kind {
	case "":
		if _, _, injected := injectedMessage(msg.Text); injected {
			return "Peer", kind
		}
		return "You", kind
	default:
		return "System", kind
	}
}

func backgroundJobText(text string) bool {
	return strings.HasPrefix(strings.TrimSpace(text), "[background job]")
}

func daemonOrigin(msg apiMessage) bool {
	kind := msg.Kind
	if kind == "" && backgroundJobText(msg.Text) {
		kind = "background"
	}
	return kind != ""
}

func queuedMessagesFromDock(messages []message) []apiMessage {
	out := make([]apiMessage, 0, len(messages))
	for _, entry := range messages {
		role := "user"
		if entry.role == "PeerQueued" || entry.role == "Peer" || entry.role == "PeerSteering" {
			// Peer traffic is already stored as a [from: id] user row.
			role = "user"
		}
		out = append(out, apiMessage{Role: role, Text: entry.body})
	}
	return out
}

func userQueueMessages(messages []apiMessage) []apiMessage {
	kept := make([]apiMessage, 0, len(messages))
	for _, msg := range messages {
		if daemonOrigin(msg) {
			continue
		}
		kept = append(kept, msg)
	}
	return kept
}

func sentMessage(text string) (recipient, body string, ok bool) {
	return directedMessage(text, "to")
}

func directedMessage(text, direction string) (agentID, body string, ok bool) {
	prefix := "[" + direction + ": "
	if !strings.HasPrefix(text, prefix) {
		return "", "", false
	}
	header, body, found := strings.Cut(text, "\n\n")
	if !found || !strings.HasSuffix(header, "]") {
		return "", "", false
	}
	agentID = strings.TrimSuffix(strings.TrimPrefix(header, prefix), "]")
	return agentID, body, agentID != ""
}

func toolRoleForStatus(status string) string {
	switch status {
	case "cancelled":
		return "ToolCancelled"
	case "success":
		return "ToolSuccess"
	default:
		return "ToolFailure"
	}
}

func fromAPI(apiMessages []apiMessage) []message {
	messages := make([]message, 0, len(apiMessages))
	for _, apiMessage := range apiMessages {
		if apiMessage.Role == "tool" {
			role := toolRoleForStatus(apiMessage.Status)
			messages = append(messages, message{
				role:            role,
				toolID:          apiMessage.CallID,
				toolName:        apiMessage.Tool,
				code:            apiMessage.Code,
				toolDescription: apiMessage.Description,
				body:            apiMessage.Output,
				filesChanged:    apiMessage.FilesChanged,
				linesChanged:    apiMessage.LinesChanged,
				diff:            encodeDiffFiles(apiMessage.Diff),
			})
			continue
		}
		if apiMessage.Role == "sent" {
			messages = append(messages, message{role: "Sent", body: apiMessage.Text})
			continue
		}
		// Persisted reasoning rows keep the thinking the user watched stream by,
		// so switching agents (or restarting) replays it instead of dropping it.
		if apiMessage.Role == "reasoning" {
			messages = append(messages, message{role: "Reasoning", body: apiMessage.Text})
			continue
		}
		// System rows carry durable lifecycle notes (model changes and run
		// failures). They render as dim markers in the transcript
		// and are never provider traffic.
		if apiMessage.Role == "system" {
			role := "System"
			// A curator note is durable now; the kind restores its quiet ✎
			// glyph on replay instead of demoting it to a generic system row.
			if apiMessage.Kind == "memory" {
				role = "Memory"
			}
			messages = append(messages, message{role: role, body: apiMessage.Text, kind: apiMessage.Kind})
			continue
		}
		role := "Brood"
		kind := apiMessage.Kind
		if apiMessage.Role == "user" {
			role, kind = displayRoleForUser(apiMessage)
		}
		messages = append(messages, message{role: role, body: apiMessage.Text, kind: kind, attachments: encodeAttachments(apiMessage.Attachments)})
	}
	return messages
}

func (m *model) onMetadataUpdated(envelope protocolMessage) {
	if envelope.Metadata != nil {
		// The accounting rides the event as a sibling of metadata; fold it in
		// so applyLiveMetadata resolves the context bar from the server numbers
		// without clearing omitted permission settings on live usage updates.
		if envelope.Context != nil {
			envelope.Metadata.Context = envelope.Context
		}
		m.applyLiveMetadata(*envelope.Metadata)
	}
	// Provider/goal fields can change statusRows (and thus viewport height).
	m.layoutConversation()
}

func (m *model) onTodosUpdated(envelope protocolMessage) {
	m.todos = envelope.Todos
	m.layoutConversation()
}

func (m *model) onGoalUpdated(envelope protocolMessage) {
	if envelope.Goal != nil {
		m.goal = envelope.Goal.Goal
		if envelope.Goal.GoalStatus != "" {
			m.goalStatus = envelope.Goal.GoalStatus
		}
		m.goalTurns = envelope.Goal.GoalTurns
	}
	// Goal lines live in the activity/plan bar above the composer, not in m.status toasts.
	m.layoutConversation()
}

func (m *model) onInboxQueued(envelope protocolMessage) {
	if envelope.Message != nil && daemonOrigin(*envelope.Message) {
		return
	}
	if envelope.Message != nil {
		queued := fromAPI([]apiMessage{*envelope.Message})
		for index := range queued {
			queued[index].role = queuedRole(queued[index].role)
		}
		// A stale run snapshot can make sendMessage paint a transcript row for
		// text the backend actually queued. Pull that row into the dock.
		for _, incoming := range queued {
			m.retractIdleSend(incoming.body)
		}
		// A local mid-run submit is rendered optimistically. Queue growth beyond
		// the rows already shown proves this is a new item; otherwise matching
		// text confirms the optimistic row and must not render it twice.
		for _, incoming := range queued {
			confirmed := false
			if envelope.QueueCount <= len(m.queuedInbox) {
				for _, existing := range m.queuedInbox {
					if existing.role == incoming.role && existing.body == incoming.body {
						confirmed = true
						break
					}
				}
			}
			if !confirmed {
				m.queuedInbox = append(m.queuedInbox, incoming)
			}
		}
		m.layoutConversation()
		m.refreshFollowingBottom()
	}
	m.queuedMessages = max(envelope.QueueCount, len(m.queuedInbox))
}

// retractIdleSend removes a trailing You row that matches text the server
// just queued. sendMessage paints that row only when the TUI thought the
// conversation was idle.
func (m *model) retractIdleSend(body string) {
	if body == "" || len(m.messages) == 0 {
		return
	}
	last := m.messages[len(m.messages)-1]
	if last.role != "You" || last.body != body {
		return
	}
	m.messages = m.messages[:len(m.messages)-1]
	// That send was not a turn. Drop the fake Thinking… clock so the
	// activity ticker does not look like inference started.
	m.loading = false
	m.generationStarted = time.Time{}
	if m.status == "Thinking…" {
		m.status = "Connected"
	}
}

// onInboxSteering promotes every currently-queued row into the steer queue:
// the server injects them at the run's next settled tool call. Messages queued
// after this stay in the pending inbox.
func (m *model) onInboxSteering(envelope protocolMessage) {
	// A peer can steer an active agent directly. Show that as peer traffic,
	// independently from the user's explicit steer lane and its counter.
	if envelope.Message != nil && !daemonOrigin(*envelope.Message) {
		incoming := fromAPI([]apiMessage{*envelope.Message})
		for index := range incoming {
			if incoming[index].role == "Peer" {
				incoming[index].role = "PeerSteering"
			} else {
				incoming[index].role = "Steering"
			}
		}
		m.steerInbox = append(m.steerInbox, incoming...)
		m.steerCount = userSteerCount(m.steerInbox)
		m.refreshFollowingBottom()
		return
	}

	m.clearQueueSync()
	// User Enter promotes the FIFO head optimistically so the dock flips
	// immediately; only pop again if this event did not confirm one.
	if m.optimisticSteers > 0 {
		m.optimisticSteers--
	} else if len(m.queuedInbox) > 0 {
		head := m.queuedInbox[0]
		if head.role == "Peer" || head.role == "PeerQueued" {
			head.role = "PeerSteering"
		} else {
			head.role = "Steering"
		}
		m.steerInbox = append(m.steerInbox, head)
		m.queuedInbox = m.queuedInbox[1:]
	}
	m.queuedMessages = envelope.QueueCount
	if envelope.QueueCount == 0 {
		m.queuedInbox = nil
	} else if len(envelope.QueuedInbox) > 0 {
		m.queuedInbox = fromAPI(userQueueMessages(envelope.QueuedInbox))
		for index := range m.queuedInbox {
			m.queuedInbox[index].role = queuedRole(m.queuedInbox[index].role)
		}
	}
	m.steerCount = userSteerCount(m.steerInbox)
	m.refreshFollowingBottom()
}

func userSteerCount(messages []message) int {
	count := 0
	for _, entry := range messages {
		if entry.role == "Steering" {
			count++
		}
	}
	return count
}

func (m *model) onInboxUnsteered(envelope protocolMessage) {
	m.clearQueueSync()
	m.optimisticSteers = 0
	// Authoritative dock: the server moved one user steer back onto the inbox.
	if envelope.SteeredInbox != nil || envelope.SteerCount == 0 {
		m.steerInbox = fromAPI(userQueueMessages(envelope.SteeredInbox))
		for index := range m.steerInbox {
			if m.steerInbox[index].role == "Peer" {
				m.steerInbox[index].role = "PeerSteering"
			} else {
				m.steerInbox[index].role = "Steering"
			}
		}
	}
	if envelope.SteerCount == 0 {
		m.steerInbox = nil
	}
	m.queuedMessages = envelope.QueueCount
	if envelope.QueueCount == 0 {
		m.queuedInbox = nil
	} else if len(envelope.QueuedInbox) > 0 {
		m.queuedInbox = fromAPI(userQueueMessages(envelope.QueuedInbox))
		for index := range m.queuedInbox {
			m.queuedInbox[index].role = queuedRole(m.queuedInbox[index].role)
		}
	}
	m.steerCount = userSteerCount(m.steerInbox)
	m.refreshFollowingBottom()
}

// onInboxPopped removes the queued row the server released back for editing
// (the conversation.unqueue response carries its text for the composer).
func (m *model) onInboxPopped(envelope protocolMessage) {
	m.clearQueueSync()
	// Event and response can arrive in either order. Only mutate while the
	// client still has more rows than the server's authoritative count.
	if index := envelope.Index; len(m.queuedInbox) > envelope.QueueCount && index >= 0 && index < len(m.queuedInbox) {
		m.queuedInbox = append(m.queuedInbox[:index], m.queuedInbox[index+1:]...)
	}
	m.queuedMessages = envelope.QueueCount
	m.refreshFollowingBottom()
}

// onInboxDrained fires whenever pending messages became durable transcript
// rows. A steer drain can leave later arrivals still pending, so the event
// carries the remaining inbox to re-render rather than assuming empty.
func (m *model) onInboxDrained(envelope protocolMessage) {
	m.clearQueueSync()
	m.optimisticSteers = 0
	m.steerCount = 0
	m.steerInbox = nil
	m.queuedMessages = envelope.QueueCount
	m.queuedInbox = fromAPI(userQueueMessages(envelope.QueuedInbox))
	for index := range m.queuedInbox {
		m.queuedInbox[index].role = queuedRole(m.queuedInbox[index].role)
	}
	m.refreshFollowingBottom()
}

func queuedRole(role string) string {
	if role == "Peer" || role == "PeerSteering" {
		return "PeerQueued"
	}
	return "Queued"
}

func (m *model) onMessageCreated(envelope protocolMessage) {
	if envelope.Message != nil {
		incoming := fromAPI([]apiMessage{*envelope.Message})
		// A queued or steered submit becomes a durable user row when the
		// daemon consumes it. inbox.drained is supposed to clear the dock,
		// but a dropped or reordered drain used to leave the numbered list
		// showing text that is already in the conversation.
		if len(incoming) == 1 {
			if incoming[0].role == "You" || incoming[0].role == "Peer" {
				m.clearResponseStats()
			}
			m.consumeDeliveredQueueRow(incoming[0])
		}
		// sendMessage renders a local optimistic user row. The durable event is
		// still authoritative, but must not duplicate that exact pending row.
		if len(incoming) == 1 && len(m.messages) > 0 && samePersistent(m.messages[len(m.messages)-1], incoming[0]) {
			return
		}
		m.messages = append(m.messages, incoming...)
		m.syncUserHistory()
		m.refreshFollowingBottom()
	}
}

// consumeDeliveredQueueRow removes one dock row that just became a durable
// transcript message. Steer delivers before the pending inbox, so a matching
// steered row wins when both lanes hold the same text.
func (m *model) consumeDeliveredQueueRow(entry message) {
	if next, ok := popMatchingQueueRow(m.steerInbox, entry); ok {
		m.steerInbox = next
		m.steerCount = userSteerCount(m.steerInbox)
		m.refreshFollowingBottom()
		return
	}
	if next, ok := popMatchingQueueRow(m.queuedInbox, entry); ok {
		m.queuedInbox = next
		m.queuedMessages = len(m.queuedInbox)
		m.refreshFollowingBottom()
	}
}

func popMatchingQueueRow(rows []message, delivered message) ([]message, bool) {
	for index, row := range rows {
		if !queueRowMatchesDelivery(row, delivered) {
			continue
		}
		return append(append([]message{}, rows[:index]...), rows[index+1:]...), true
	}
	return rows, false
}

func queueRowMatchesDelivery(row, delivered message) bool {
	if row.body != delivered.body {
		return false
	}
	switch row.role {
	case "Queued", "Steering":
		return delivered.role == "You"
	case "PeerQueued", "PeerSteering", "Peer":
		return delivered.role == "Peer"
	default:
		return false
	}
}

// liveTurnEntries renders the unsettled part of a running turn a snapshot
// carries: tool calls that started but have not completed, the reasoning
// buffered since the last part boundary, and the assistant text streamed so
// far. Without them a terminal that leaves and re-enters a running
// conversation shows a transcript that looks dead until the run settles.
//
// The order matters for duplicate-free continuation. Tool rows come first and
// are keyed by call id, so tool_call.delta / tool.started / tool.output /
// tool.completed find them wherever they sit. Reasoning and the draft are
// tail buffers: onReasoningDelta and onAssistantDelta only extend the last
// row when its role matches, so the draft is placed last (the assistant is
// mid-sentence whenever it is non-empty) with reasoning just above it.
func liveTurnEntries(conversation conversationPayload) []message {
	type ordered struct {
		seq   int
		entry message
	}
	items := make([]ordered, 0, len(conversation.LiveTools)+2)
	for _, tool := range conversation.LiveTools {
		items = append(items, ordered{seq: tool.Seq, entry: liveToolEntry(tool)})
	}
	if conversation.Reasoning != "" {
		items = append(items, ordered{
			seq:   conversation.ReasoningSeq,
			entry: message{role: "Reasoning", body: conversation.Reasoning, live: liveReasoning},
		})
	}
	if conversation.Draft != "" {
		items = append(items, ordered{
			seq:   conversation.DraftSeq,
			entry: message{role: "Brood", body: conversation.Draft, live: liveDraft},
		})
	}
	// Stable so a payload without sequence numbers keeps the order it arrived
	// in rather than being reshuffled arbitrarily.
	sort.SliceStable(items, func(a, b int) bool { return items[a].seq < items[b].seq })
	entries := make([]message, 0, len(items))
	for _, item := range items {
		entries = append(entries, item.entry)
	}
	return entries
}

func liveToolEntry(tool liveToolPayload) message {
	role := "ToolRunning"
	if tool.Status == "pending" {
		role = "ToolStreaming"
	}
	description := tool.Description
	if description == "" {
		description = streamingElixirDescription(tool.Code)
	}
	return message{
		role:            role,
		live:            liveTool,
		toolID:          tool.CallID,
		toolName:        tool.Tool,
		code:            tool.Code,
		toolDescription: description,
		body:            tool.Output,
		// The snapshot does not report when the call started, so the card's
		// elapsed timer restarts here rather than claiming a false duration.
		startedAt: time.Now(),
	}
}

// mergeLiveTurn folds a snapshot's live turn into a transcript that is already
// on screen. Every entry is reconciled with what the event stream has already
// built instead of appended blindly: tool cards by call id, the reasoning and
// draft buffers by tail role. Re-applying the same snapshot therefore renders
// exactly one card per in-flight call and one draft row.
//
// Both sides accumulate the same monotonic buffers, so whichever copy is
// longer is the more complete one; that keeps a snapshot taken before the
// latest deltas from truncating what the user already watched arrive.
func mergeLiveTurn(current, live []message, liveFrom int) []message {
	if liveFrom < 0 || liveFrom > len(current) {
		liveFrom = len(current)
	}
	for _, entry := range live {
		if entry.toolID != "" {
			if index := indexOfLiveTool(current, entry.toolID); index >= 0 {
				current[index] = reconcileLiveTool(current[index], entry)
				continue
			}
			current = append(current, entry)
			continue
		}
		// Reasoning and the draft are tail buffers, but there are two of them:
		// matching only the final row means the reasoning entry can never find
		// its own row whenever a draft sits below it, so every snapshot
		// appended a second copy of both. Search the live window instead.
		if index := indexOfLiveBuffer(current, liveFrom, entry.role); index >= 0 {
			if len(entry.body) > len(current[index].body) {
				current[index].body = entry.body
			}
			// A row built by the event stream carries no tag; adopt the
			// snapshot's so later deltas find it wherever order put it.
			current[index].live = entry.live
			continue
		}
		current = append(current, entry)
	}
	return current
}

// indexOfLiveBuffer finds the row a live tail buffer belongs to, searching only
// the rows re-attached from the open transcript's live turn. Settled history of
// the same role is deliberately out of reach: a finished assistant message must
// never absorb the next turn's draft.
func indexOfLiveBuffer(entries []message, liveFrom int, role string) int {
	for index := len(entries) - 1; index >= liveFrom; index-- {
		if entries[index].role == role {
			return index
		}
	}
	return -1
}

// indexOfLiveTool finds an unsettled tool card by call id. Completed cards are
// deliberately excluded: a snapshot only lists calls still in flight, so a
// match against a finished card would resurrect it as running.
func indexOfLiveTool(entries []message, callID string) int {
	if callID == "" {
		return -1
	}
	for index := range entries {
		if entries[index].toolID != callID {
			continue
		}
		if entries[index].role == "ToolStreaming" || entries[index].role == "ToolRunning" {
			return index
		}
	}
	return -1
}

// reconcileLiveTool advances an on-screen card with a snapshot of the same
// call. A pending card may become running, never the other way round: the
// event stream can legitimately be ahead of the snapshot that is being applied.
func reconcileLiveTool(current, incoming message) message {
	if current.role == "ToolStreaming" && incoming.role == "ToolRunning" {
		current.role = "ToolRunning"
	}
	if len(incoming.code) > len(current.code) {
		current.code = incoming.code
	}
	if len(incoming.body) > len(current.body) {
		current.body = incoming.body
	}
	if current.toolName == "" {
		current.toolName = incoming.toolName
	}
	if current.toolDescription == "" {
		current.toolDescription = incoming.toolDescription
	}
	return current
}

// applyLiveTurnIndicators restores the footer's sense of what the agent is
// doing right now. openPendingAgent clears these on a switch, so without this
// a reattached running conversation spins with no thought, no tool activity
// and no streaming state.
func (m *model) applyLiveTurnIndicators(conversation conversationPayload) {
	if !m.loading {
		m.receiving = false
		m.reasoning = false
		m.currentThought = ""
		m.toolActivity = ""
		return
	}
	if conversation.Draft != "" {
		m.receiving = true
	}
	if conversation.Reasoning != "" {
		m.reasoning = true
		if thought := latestThought(conversation.Reasoning); thought != "" {
			m.currentThought = thought
		}
	}
	for _, tool := range conversation.LiveTools {
		if tool.Status == "pending" {
			m.toolActivity = "drafting " + tool.Tool
			continue
		}
		m.toolActivity = "running " + tool.Tool
	}
}

// splitLiveTail separates the transcript's trailing unsettled-turn rows from
// the history the server has stored. Tool cards that are still streaming or
// running never have a stored counterpart; a trailing assistant or reasoning
// row is live only while the snapshot reports the matching buffer still open.
// A row is live when the snapshot has no stored counterpart for it, which is a
// question of counting, not of role. Deciding it from the open draft/reasoning
// buffers instead classified a SETTLED assistant row as the live draft whenever
// the next turn had started streaming: the settled row was peeled off, the
// snapshot re-added it as history, and the peeled copy was re-attached below
// it, so every re-entry rendered the message twice.
func splitLiveTail(current, incoming []message) (base, tail []message) {
	stored := 0
	for _, entry := range current {
		if isPersistent(entry) {
			stored++
		}
	}

	// A newest-N snapshot is shorter than a screen that already paged older
	// history. Those extra persistent rows are older, not live — peeling them
	// as a "live tail" would duplicate them on merge.
	if newestWindowOverlap(current, incoming) {
		return current, nil
	}

	// Persistent-looking rows beyond what the snapshot stores are this turn's
	// unsettled buffers: a streamed draft, or reasoning whose part has not closed.
	excess := stored - len(incoming)
	if excess < 0 {
		excess = 0
	}

	cut := len(current)
	for cut > 0 {
		entry := current[cut-1]
		switch {
		case entry.role == "ToolStreaming" || entry.role == "ToolRunning":
			// A live card never has a stored counterpart until it completes.
		case isPersistent(entry) && excess > 0:
			excess--
		default:
			return current[:cut], copyMessages(current[cut:])
		}
		cut--
	}
	return current[:cut], copyMessages(current[cut:])
}

// copyMessages detaches the live tail from the transcript's backing array.
// The history side is appended to before the tail is re-attached, and that
// append would otherwise overwrite the very rows it is about to re-add.
func copyMessages(entries []message) []message {
	if len(entries) == 0 {
		return nil
	}
	copied := make([]message, len(entries))
	copy(copied, entries)
	return copied
}

func (m *model) onConversationCompacting(envelope protocolMessage) {
	newlyArmed := m.startCompacting(envelope.AgentID)
	m.setAgentRuntimeStatus(envelope.AgentID, "compacting")
	if envelope.BeforeTokens > 0 {
		m.compactBeforeTokens = envelope.BeforeTokens
	}
	if m.inputTokens <= 0 {
		m.inputTokens = m.compactBeforeTokens
	}
	m.status = "Compacting…"
	if newlyArmed {
		m.layoutConversation()
	}
}

func (m *model) onConversationCompactSkipped(envelope protocolMessage) {
	m.clearAgentCompactingStatus(envelope.AgentID)
	if m.compactingBelongsTo(envelope.AgentID) {
		m.clearCompacting()
		m.layoutConversation()
	}
	reason := strings.TrimSpace(envelope.Reason)
	if reason == "" {
		m.status = "Compaction skipped"
	} else {
		m.status = "Compaction skipped: " + reason
	}
}

// Align raw history windows before counting visible entries. A summary and
// its hidden marker occupy two raw rows, even if the cap splits the pair.
func replacementFrontier(old, next []renderedMessage, printed, offset int) int {
	if printed <= 0 {
		return 0
	}
	end := 0
	for end < len(old) && printed > 0 {
		if old[end].rendered != "" {
			printed--
		}
		end++
	}
	if end < len(old) && end > 0 && isCompactionSummary(old[end-1].message) && isCompactionMarker(old[end].message) {
		end++
	}
	if printed != 0 || end+offset <= 0 || end+offset > len(next) {
		return 0
	}
	visible := 0
	for i, row := range next[:end+offset] {
		if i >= offset && row.message != old[i-offset].message {
			return 0
		}
		if row.rendered != "" {
			visible++
		}
	}
	return visible
}

func (m *model) onConversationReplaced(envelope protocolMessage) {
	if envelope.Conversation == nil {
		return
	}
	incoming := *envelope.Conversation
	m.clearAgentCompactingStatus(envelope.AgentID)
	if incoming.AgentID != envelope.AgentID {
		m.clearAgentCompactingStatus(incoming.AgentID)
	}
	wasCompacting := m.compactingBelongsTo(incoming.AgentID)
	beforeTokens := m.compactBeforeTokens
	oldRows, printed := m.renderedMessages, m.committedThrough
	offset := m.historyOmitted - incoming.HistoryOmitted
	m.messages = nil
	m.renderedMessages = nil
	m.summaryJumpActive = false
	m.historyOmitted = incoming.HistoryOmitted
	m.pinnedToBottom = true
	m.setConversation(incoming)
	if m.inline {
		if frontier := replacementFrontier(oldRows, m.renderedMessages, printed, offset); frontier > 0 {
			m.committedThrough = frontier
		} else {
			m.inlineResetFrontier()
		}
	}
	if wasCompacting {
		m.clearCompacting()
		if beforeTokens > 0 && m.contextLimit > 0 {
			beforePct := (beforeTokens * 100) / m.contextLimit
			afterPct := (m.effectiveContextUsed() * 100) / m.contextLimit
			m.status = fmt.Sprintf("Compacted context (%d%% → %d%%)", beforePct, afterPct)
		} else {
			m.status = "Context compacted"
		}
		m.layoutConversation()
	}
}
