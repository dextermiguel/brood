import { useEffect, useRef } from "react";

import { useComposerRef } from "@/app/ComposerRefProvider";
import {
  invalidateConversationList,
  useConversationSummaries,
  usePilotQueryClient,
} from "@/app/query";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { selectComposerReady } from "@/app/store/selectors";
import { subscribeProtocol } from "@/gateway";

export function usePilotEffects() {
  const store = usePilotStoreApi();
  const queryClient = usePilotQueryClient();
  const composerRef = useComposerRef();
  const composerReady = usePilotStore(selectComposerReady);
  const selectedId = usePilotStore((state) => state.selectedId);
  const conversations = useConversationSummaries();
  const queuedFirstMessage = usePilotStore((state) => state.queuedFirstMessage);
  const streamReady = usePilotStore((state) => state.streamReady);
  const currentAssistantMessageId = usePilotStore((state) => {
    if (!state.selectedId || state.conversation?.id !== state.selectedId) {
      return null;
    }
    const message = [...state.conversation.messages]
      .reverse()
      .find((item) => item.role === "assistant" && item.text.trim() !== "");
    return message?.id ?? null;
  });
  const selectedSummaryAssistantMessageId =
    conversations.find((item) => item.id === selectedId)?.last_assistant_message_id ?? null;
  const lastMarkedRead = useRef<string | null>(null);

  useEffect(() => {
    if (composerReady) composerRef.current?.focus();
  }, [composerReady, composerRef]);

  useEffect(() => {
    return subscribeProtocol(
      (message) => {
        if (message.event === "agents.updated" || message.event === "agent.updated") {
          void invalidateConversationList(queryClient);
        }
      },
      (connected) => {
        store.getState().setConnected(connected);
      },
    );
  }, [queryClient, store]);

  useEffect(() => {
    if (!selectedId) {
      lastMarkedRead.current = null;
      return;
    }

    const assistantMessageId = currentAssistantMessageId ?? selectedSummaryAssistantMessageId;
    const marker = `${selectedId}:${assistantMessageId ?? ""}`;
    if (lastMarkedRead.current === marker) return;
    lastMarkedRead.current = marker;
    store.getState().markConversationRead(selectedId, assistantMessageId);
  }, [currentAssistantMessageId, selectedId, selectedSummaryAssistantMessageId, store]);

  return { queuedFirstMessage, streamReady };
}
