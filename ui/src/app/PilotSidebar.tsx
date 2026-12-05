import { useEffect } from "react";

import { ConversationSidebar } from "@/app/ConversationSidebar";
import { useConversationListQuery } from "@/app/query";
import { usePilotStore } from "@/app/store/PilotStoreProvider";
import { useSessionActions } from "@/app/useSessionActions";

export function PilotSidebar() {
  const conversations = useConversationListQuery();
  const assistantReadState = usePilotStore((state) => state.assistantReadState);
  const assistantReadStateInitialized = usePilotStore(
    (state) => state.assistantReadStateInitialized,
  );
  const initializeAssistantReadState = usePilotStore((state) => state.initializeAssistantReadState);
  const selectedId = usePilotStore((state) => state.selectedId);
  const creating = usePilotStore((state) => state.creating);
  const sidebarOpen = usePilotStore((state) => state.sidebarOpen);
  const sidebarCollapsed = usePilotStore((state) => state.sidebarCollapsed);
  const sidebarWidth = usePilotStore((state) => state.sidebarWidth);
  const setSidebarWidth = usePilotStore((state) => state.setSidebarWidth);
  const sending = usePilotStore((state) => state.sending);
  const hasLiveTimeline = usePilotStore((state) => state.liveTimeline.length > 0);
  const conversationItems = conversations.data ?? [];
  const selectedRunning =
    conversationItems.find((item) => item.id === selectedId)?.running ?? false;
  const setSidebarOpen = usePilotStore((state) => state.setSidebarOpen);
  const setSidebarCollapsed = usePilotStore((state) => state.setSidebarCollapsed);
  const setSettingsOpen = usePilotStore((state) => state.setSettingsOpen);
  const setRenameTarget = usePilotStore((state) => state.setRenameTarget);
  const setDeleteTarget = usePilotStore((state) => state.setDeleteTarget);
  const sessions = useSessionActions();

  useEffect(() => {
    if (conversations.isSuccess) initializeAssistantReadState(conversations.data);
  }, [conversations.data, conversations.isSuccess, initializeAssistantReadState]);

  return (
    <ConversationSidebar
      open={sidebarOpen}
      collapsed={sidebarCollapsed}
      width={sidebarWidth}
      onResize={setSidebarWidth}
      conversations={conversationItems}
      assistantReadState={assistantReadState}
      assistantReadStateInitialized={assistantReadStateInitialized}
      selectedId={selectedId}
      inFlight={sending || hasLiveTimeline || selectedRunning}
      creating={creating}
      onClose={() => setSidebarOpen(false)}
      onCollapse={() => setSidebarCollapsed(true)}
      onNewSession={() => void sessions.create()}
      onOpenSettings={() => {
        setSidebarOpen(false);
        setSettingsOpen(true);
      }}
      onRename={setRenameTarget}
      onDelete={setDeleteTarget}
      onArchive={(item, archived) => void sessions.archive(item, archived)}
      onPin={(agentId, pinned) => void sessions.pin(agentId, pinned)}
    />
  );
}
