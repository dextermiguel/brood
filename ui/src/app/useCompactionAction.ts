import { invalidateConversationList, usePilotQueryClient } from "@/app/query";
import { usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { compactConversation } from "@/gateway";

export function useCompactionAction() {
  const store = usePilotStoreApi();
  const queryClient = usePilotQueryClient();

  return async () => {
    const state = store.getState();
    if (!state.selectedId || !state.conversation || state.messageQueue.length > 0) return;

    const agentId = state.selectedId;
    state.setManaging(true);
    state.setCompactingConversationId(agentId);
    state.setError("");
    try {
      await compactConversation(agentId);
      await invalidateConversationList(queryClient);
    } catch {
      store.getState().setError("Could not compact this conversation.");
    } finally {
      const current = store.getState();
      current.setCompactingConversationId(null);
      current.setManaging(false);
    }
  };
}
