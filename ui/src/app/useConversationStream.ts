import { useCallback, useEffect, useRef } from "react";

import type { TimelineItem } from "@/api";
import {
  applyLiveEvent,
  applyManualApprovalEvent,
  applyQueueEvent,
  isWatchedEvent,
  settlesTurn,
  touchesQueue,
} from "@/app/live-events";
import { reconcileLiveTimeline, reconcileQueueSnapshot } from "@/app/model";
import { projectContextUsage, projectConversation } from "@/app/projection";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { type Agent, getConversation, type ProtocolEvent, subscribeProtocol } from "@/gateway";

export function useConversationStream(agent: Agent | null) {
  const store = usePilotStoreApi();
  const conversationId = usePilotStore((state) => state.selectedId);
  const liveTimelineRef = useRef<TimelineItem[]>([]);

  const clearLiveTimeline = useCallback(() => {
    liveTimelineRef.current = [];
    store.getState().clearLiveTimeline();
  }, [store]);

  useEffect(() => {
    if (!conversationId) {
      liveTimelineRef.current = [];
      store.getState().resetConversationRuntime();
      return;
    }

    if (!agent) return;

    let active = true;
    let loaded = false;
    let loading = false;
    const buffered: ProtocolEvent[] = [];
    store.getState().resetConversationRuntime();
    store.getState().setError("");

    let liveFrame: number | null = null;
    const publishLiveTimeline = () => {
      liveFrame = null;
      if (active) store.getState().setLiveTimeline(liveTimelineRef.current);
    };
    const scheduleLiveTimeline = () => {
      if (liveFrame === null) {
        liveFrame = window.requestAnimationFrame(publishLiveTimeline);
      }
    };
    const clearLive = () => {
      if (liveFrame !== null) {
        window.cancelAnimationFrame(liveFrame);
        liveFrame = null;
      }
      clearLiveTimeline();
    };

    const loadDurable = async () => {
      if (loading) return;
      loading = true;

      try {
        const snapshot = await getConversation(conversationId);
        if (!active) return;

        const pending = buffered.splice(0);
        loaded = true;
        loading = false;
        const durable = projectConversation(agent, snapshot);
        const state = store.getState();
        state.setConversation(durable);
        state.setMessageQueue(
          reconcileQueueSnapshot(state.messageQueue, durable.queued_messages ?? []),
        );
        clearLive();

        for (const event of pending) receive(event);
      } catch {
        if (active) {
          store.getState().setError("Could not load this conversation.");
        }
      } finally {
        loading = false;
      }
    };

    const settleResponse = () => {
      store.getState().setSending(false);
      clearLive();
      void loadDurable();
    };

    const receive = (event: ProtocolEvent) => {
      if (!active) return;
      if (!isWatchedEvent(event, conversationId)) return;
      if (!loaded || loading) {
        buffered.push(event);
        return;
      }

      if (event.event === "run.started") {
        if (store.getState().compactingConversationId === conversationId) {
          store.getState().setCompactingConversationId(null);
        }
        store.getState().setSending(true);
        return;
      }

      if (event.event === "conversation.compacting") {
        store.getState().setCompactingConversationId(conversationId);
        return;
      }

      if (event.event === "conversation.replaced" || event.event === "conversation.compact_skipped") {
        if (store.getState().compactingConversationId === conversationId) {
          store.getState().setCompactingConversationId(null);
        }
        if (
          event.event === "conversation.compact_skipped" &&
          typeof event.reason === "string" &&
          event.reason.startsWith("summarizer failed:")
        ) {
          store.getState().setError(event.reason);
        }
        settleResponse();
        return;
      }

      if (event.event === "metadata.updated") {
        const current = store.getState().conversation;
        if (!current) return;
        const model =
          typeof event.metadata?.model === "string" ? event.metadata.model : current.model;
        store.getState().setConversation({
          ...current,
          model,
          context_usage: projectContextUsage({ model, context: event.context }),
        });
        return;
      }

      if (event.event === "manual_approval.pending" || event.event === "manual_approval.resolved") {
        const current = store.getState().conversation;
        if (!current) return;
        store.getState().setConversation({
          ...current,
          pending_manual_approvals: applyManualApprovalEvent(
            current.pending_manual_approvals ?? [],
            event,
          ),
        });
        return;
      }

      if (touchesQueue(event)) {
        receiveQueueEvent(event);
        return;
      }

      if (settlesTurn(event)) {
        if (event.event === "assistant.failed" && typeof event.error === "string") {
          store.getState().setError(event.error);
        }
        settleResponse();
        return;
      }

      const next = reconcileLiveTimeline(
        store.getState().conversation,
        applyLiveEvent(liveTimelineRef.current, event),
      );
      if (next === liveTimelineRef.current) return;
      liveTimelineRef.current = next;
      scheduleLiveTimeline();
    };

    const receiveQueueEvent = (event: ProtocolEvent) => {
      const state = store.getState();
      state.setMessageQueue(applyQueueEvent(state.messageQueue, event));
    };

    const unsubscribe = subscribeProtocol(
      (message) => {
        if (typeof message.event !== "string") return;
        receive(message as ProtocolEvent);
      },
      (connected) => {
        if (!active) return;
        store.getState().setStreamReady(connected);
        if (connected && loaded) void loadDurable();
      },
    );

    void loadDurable();

    return () => {
      active = false;
      if (liveFrame !== null) window.cancelAnimationFrame(liveFrame);
      unsubscribe();
    };
  }, [agent, clearLiveTimeline, conversationId, store]);

  return { liveTimelineRef, clearLiveTimeline };
}
