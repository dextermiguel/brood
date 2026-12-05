import { useMemo } from "react";
import type { ConversationSummary } from "@/api";
import { useComposerRef } from "@/app/ComposerRefProvider";
import { ConversationWorkspace } from "@/app/ConversationWorkspace";
import { isConversationCompacting } from "@/app/compactionState";
import { copyConversationId } from "@/app/copyConversationId";
import { draftStorageKey } from "@/app/model";
import { useConversationSummaries } from "@/app/query";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { selectComposerReady, selectInFlight, selectRunLive } from "@/app/store/selectors";
import { useCompactionAction } from "@/app/useCompactionAction";
import { useConversationStream } from "@/app/useConversationStream";
import { useMessagingActions } from "@/app/useMessagingActions";
import { useSessionActions } from "@/app/useSessionActions";
import { type Agent, removeFromQueue, reorderQueue, sendQueuedNow } from "@/gateway";
import type { SidebarAction } from "@/SidebarActionMenu";

function agentFromSummary(item: ConversationSummary): Agent {
  return {
    id: item.id,
    name: item.title,
    status: item.running ? "running" : "idle",
    model: item.model,
    provider: item.provider_id ?? undefined,
    archived: item.archived,
    pinned: item.pinned,
    work_root: item.working_dir,
  };
}

export function PilotWorkspace() {
  const store = usePilotStoreApi();
  const sidebarOpen = usePilotStore((state) => state.sidebarOpen);
  const sidebarCollapsed = usePilotStore((state) => state.sidebarCollapsed);
  const error = usePilotStore((state) => state.error);
  const selectedId = usePilotStore((state) => state.selectedId);
  const pendingSelection = usePilotStore((state) => state.pendingSelection);
  const conversation = usePilotStore((state) => state.conversation);
  const liveTimeline = usePilotStore((state) => state.liveTimeline);
  const showThinking = usePilotStore((state) => state.showThinking);
  const sending = usePilotStore((state) => state.sending);
  const providers = usePilotStore((state) => state.providers);
  const providerModel = usePilotStore((state) => state.providerModel);
  const messageQueue = usePilotStore((state) => state.messageQueue);
  const inboxEvents = usePilotStore((state) => state.inboxEvents);
  const compactingConversationId = usePilotStore((state) => state.compactingConversationId);
  const conversations = useConversationSummaries();
  const selectedSummary = conversations.find((item) => item.id === selectedId) ?? null;
  const selectedRunning = selectedSummary?.running ?? false;
  const selectedTitle = selectedSummary?.title;
  const selectedModel = selectedSummary?.model;
  const selectedProvider = selectedSummary?.provider_id;
  const selectedArchived = selectedSummary?.archived;
  const selectedPinned = selectedSummary?.pinned;
  const selectedWorkRoot = selectedSummary?.working_dir;
  const composerReady = usePilotStore(selectComposerReady);
  const inFlight = usePilotStore((state) => selectInFlight(state, selectedRunning));
  const setSidebarOpen = usePilotStore((state) => state.setSidebarOpen);
  const setSidebarCollapsed = usePilotStore((state) => state.setSidebarCollapsed);
  const setProviderModel = usePilotStore((state) => state.setProviderModel);
  const setPendingModelSettings = usePilotStore((state) => state.setPendingModelSettings);
  const openCodeViewer = usePilotStore((state) => state.openCodeViewer);
  const runLive = usePilotStore((state) => selectRunLive(state, selectedRunning));
  const composerRef = useComposerRef();
  const agent = useMemo(() => {
    if (!selectedId || selectedTitle === undefined || selectedModel === undefined) return null;
    return agentFromSummary({
      id: selectedId,
      title: selectedTitle,
      model: selectedModel,
      provider_id: selectedProvider ?? null,
      archived: selectedArchived ?? false,
      pinned: selectedPinned,
      working_dir: selectedWorkRoot ?? "",
      project_id: null,
      running: selectedRunning,
      updated_at: 0,
    });
  }, [
    selectedArchived,
    selectedId,
    selectedModel,
    selectedPinned,
    selectedProvider,
    selectedRunning,
    selectedTitle,
    selectedWorkRoot,
  ]);
  const stream = useConversationStream(agent);
  const sessions = useSessionActions();
  const messaging = useMessagingActions(stream.clearLiveTimeline);
  const compact = useCompactionAction();

  const hasQueue = messageQueue.length > 0;
  const compacting = isConversationCompacting(compactingConversationId, selectedId);

  const queueReason = hasQueue
    ? compacting
      ? ("compacting" as const)
      : runLive
        ? ("responding" as const)
        : conversation?.queue_paused
          ? ("paused" as const)
          : null
    : null;
  const mobileActions: SidebarAction[] | null = selectedSummary
    ? [
        {
          label: "Copy conversation ID",
          onSelect: () => void copyConversationId(selectedSummary.id),
        },
        {
          label: "Rename",
          separatorBefore: true,
          onSelect: () =>
            store.getState().setRenameTarget({
              kind: "conversation",
              id: selectedSummary.id,
              name: selectedSummary.title,
            }),
        },
        {
          label: selectedSummary.pinned ? "Unpin" : "Pin",
          onSelect: () => void sessions.pin(selectedSummary.id, !selectedSummary.pinned),
        },
        {
          label: selectedSummary.archived ? "Unarchive" : "Archive",
          onSelect: () => void sessions.archive(selectedSummary, !selectedSummary.archived),
        },
        {
          label: "Delete",
          destructive: true,
          separatorBefore: true,
          onSelect: () =>
            store.getState().setDeleteTarget({
              kind: "conversation",
              item: selectedSummary,
            }),
        },
      ]
    : null;

  return (
    <ConversationWorkspace
      sidebarOpen={sidebarOpen}
      sidebarCollapsed={sidebarCollapsed}
      onOpenSidebar={() => setSidebarOpen(true)}
      onCloseSidebar={() => setSidebarOpen(false)}
      onExpandSidebar={() => setSidebarCollapsed(false)}
      mobileActions={mobileActions}
      mobileActionLabel={selectedSummary?.title ?? "this conversation"}
      error={error}
      selectedId={selectedId}
      pendingSelection={pendingSelection}
      conversation={conversation}
      liveTimeline={liveTimeline}
      showThinking={showThinking}
      composerRef={composerRef}
      draftKey={draftStorageKey(selectedId, pendingSelection)}
      composerReady={composerReady}
      inFlight={inFlight}
      sending={sending}
      providers={providers}
      providerModel={providerModel}
      pendingModelSettings={{
        permission_mode: pendingSelection?.permission_mode,
        reasoning_effort: pendingSelection?.reasoning_effort,
        reasoning_mode: pendingSelection?.reasoning_mode,
        fast_mode: pendingSelection?.fast_mode,
      }}
      messageQueue={messageQueue}
      inboxEvents={inboxEvents}
      queueReason={queueReason}
      compacting={compacting}
      onCompact={compact}
      onProviderModelChange={setProviderModel}
      onConversationSettingsChange={(attributes) => sessions.updateSettings(attributes)}
      onPendingModelSettingsChange={setPendingModelSettings}
      onOpenFile={openCodeViewer}
      onRegenerate={(index) => store.getState().setRegenerateTarget({ index })}
      onSend={messaging.send}
      onStop={messaging.stop}
      onReorderQueue={(order) => {
        if (selectedId) void reorderQueue(selectedId, order);
      }}
      onRemoveQueued={(id) => {
        if (selectedId) void removeFromQueue(selectedId, id);
      }}
      onSteerQueued={(id) => {
        if (selectedId) void sendQueuedNow(selectedId, id);
      }}
    />
  );
}
