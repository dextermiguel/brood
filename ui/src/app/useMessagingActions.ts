import type { Attachment } from "@/api";
import { useComposerRef } from "@/app/ComposerRefProvider";
import { appendOptimisticUserMessage, removeOptimisticUserMessage } from "@/app/model";
import { invalidateConversationList, usePilotQueryClient } from "@/app/query";
import { usePilotNavigation } from "@/app/runtime";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { selectComposerReady, selectInFlight } from "@/app/store/selectors";
import { attachImage, cancelRun, createAgent, sendMessage } from "@/gateway";
import { localId } from "../localId";

async function attachmentRefs(agentId: string, attachments: Attachment[]) {
  const refs = [];
  for (const attachment of attachments) {
    refs.push(await attachImage(agentId, attachment.name, attachment.data));
  }
  return refs;
}

export function useMessagingActions(clearLiveTimeline: () => void) {
  const store = usePilotStoreApi();
  const queryClient = usePilotQueryClient();
  const navigate = usePilotNavigation();
  const composerRef = useComposerRef();
  const composerReady = usePilotStore(selectComposerReady);

  const send = async (text: string, attachments: Attachment[] = []) => {
    if ((!text && attachments.length === 0) || !composerReady) return;
    const state = store.getState();

    if (!state.selectedId) {
      state.setSending(true);
      state.setError("");
      try {
        const { agent } = await createAgent();
        store.getState().selectConversation(agent.id);
        store.getState().setQueuedFirstMessage({ text, attachments });
        navigate({ kind: "conversation", id: agent.id });
        await invalidateConversationList(queryClient);
      } catch {
        composerRef.current?.restoreDraft(text);
        store.getState().setSending(false);
        store.getState().setError("Could not create that agent.");
      }
      return;
    }

    const agentId = state.selectedId;
    if (!state.streamReady) {
      composerRef.current?.restoreDraft(text);
      return;
    }

    state.setError("");
    const clientMessageId = localId();

    if (selectInFlight(state) || state.managing) {
      try {
        const refs = attachments.length > 0 ? await attachmentRefs(agentId, attachments) : [];
        await sendMessage(agentId, text, refs);
      } catch {
        const current = store.getState();
        if (current.selectedId !== agentId) return;
        composerRef.current?.restoreDraft(text);
        current.setError("Message was not accepted.");
      }
      return;
    }

    state.setSending(true);
    if (state.conversation?.id === agentId) {
      state.setConversation(
        appendOptimisticUserMessage(
          state.conversation,
          text,
          clientMessageId,
          undefined,
          attachments,
        ),
      );
    }

    try {
      const refs = attachments.length > 0 ? await attachmentRefs(agentId, attachments) : [];
      await sendMessage(agentId, text, refs);
    } catch {
      const current = store.getState();
      if (current.selectedId !== agentId) return;
      if (current.conversation?.id === agentId) {
        current.setConversation(removeOptimisticUserMessage(current.conversation, clientMessageId));
      }
      current.setSending(false);
      composerRef.current?.restoreDraft(text);
      current.setError("Message was not accepted.");
    }
  };

  const stop = async () => {
    const state = store.getState();
    const agentId = state.selectedId;
    if (!agentId || !selectInFlight(state)) return;

    state.setError("");
    try {
      await cancelRun(agentId);
    } catch {
      const current = store.getState();
      if (current.selectedId !== agentId) return;
      current.setSending(false);
      clearLiveTimeline();
      current.setError("Could not stop the current response.");
    }
  };

  return { send, stop };
}
