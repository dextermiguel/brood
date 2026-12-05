import { invalidateConversationList, usePilotQueryClient } from "@/app/query";
import { usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { useSessionActions } from "@/app/useSessionActions";
import { forkConversation } from "@/gateway";

export function useRegenerationAction() {
  const store = usePilotStoreApi();
  const queryClient = usePilotQueryClient();
  const sessions = useSessionActions();

  return async () => {
    const state = store.getState();
    if (state.regenerateTarget === null || !state.selectedId) return;

    const agentId = state.selectedId;
    const through = state.regenerateTarget.index - 1;
    state.setManaging(true);
    state.setError("");
    try {
      const { agent } = await forkConversation(agentId, through);
      store.getState().setRegenerateTarget(null);
      sessions.select(agent.id);
      await invalidateConversationList(queryClient);
    } catch {
      store.getState().setError("Could not regenerate that response.");
    } finally {
      store.getState().setManaging(false);
    }
  };
}
