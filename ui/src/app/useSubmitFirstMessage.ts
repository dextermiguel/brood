import { useEffect } from "react";

import type { Attachment } from "@/api";
import { useComposerRef } from "@/app/ComposerRefProvider";
import { appendOptimisticUserMessage, removeOptimisticUserMessage } from "@/app/model";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { attachImage, sendMessage } from "@/gateway";
import { localId } from "../localId";

async function attachmentRefs(agentId: string, attachments: Attachment[]) {
  const refs = [];
  for (const attachment of attachments) {
    refs.push(await attachImage(agentId, attachment.name, attachment.data));
  }
  return refs;
}

export function useSubmitFirstMessage() {
  const store = usePilotStoreApi();
  const composerRef = useComposerRef();
  const queuedFirstMessage = usePilotStore((state) => state.queuedFirstMessage);
  const selectedId = usePilotStore((state) => state.selectedId);
  const streamReady = usePilotStore((state) => state.streamReady);

  useEffect(() => {
    if (!queuedFirstMessage || !selectedId || !streamReady) return;

    const clientMessageId = localId();
    const state = store.getState();
    state.setQueuedFirstMessage(null);
    state.setSending(true);
    if (state.conversation?.id === selectedId) {
      state.setConversation(
        appendOptimisticUserMessage(
          state.conversation,
          queuedFirstMessage.text,
          clientMessageId,
          undefined,
          queuedFirstMessage.attachments,
        ),
      );
    }

    const attachments = queuedFirstMessage.attachments;
    void (async () => {
      const refs = attachments.length > 0 ? await attachmentRefs(selectedId, attachments) : [];
      await sendMessage(selectedId, queuedFirstMessage.text, refs);
    })().catch(() => {
      const current = store.getState();
      if (current.selectedId !== selectedId) return;
      if (current.conversation?.id === selectedId) {
        current.setConversation(removeOptimisticUserMessage(current.conversation, clientMessageId));
      }
      composerRef.current?.restoreDraft(queuedFirstMessage.text);
      current.setSending(false);
      current.setError("Message was not accepted.");
    });
  }, [composerRef, queuedFirstMessage, selectedId, store, streamReady]);
}
