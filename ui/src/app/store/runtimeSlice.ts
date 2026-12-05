import type { StateCreator } from "zustand";

import type { Conversation, InboxEvent, TimelineItem } from "@/api";
import type { PilotStore } from "@/app/store/types";
import type { QueuedMessage } from "@/messageQueue";

export type RuntimeSlice = {
  conversation: Conversation | null;
  liveTimeline: TimelineItem[];
  connected: boolean;
  streamReady: boolean;
  sending: boolean;
  messageQueue: QueuedMessage[];
  inboxEvents: InboxEvent[];
  resetConversationRuntime: () => void;
  setConversation: (conversation: Conversation | null) => void;
  setLiveTimeline: (timeline: TimelineItem[]) => void;
  clearLiveTimeline: () => void;
  setConnected: (connected: boolean) => void;
  setStreamReady: (ready: boolean) => void;
  setSending: (sending: boolean) => void;
  setMessageQueue: (items: QueuedMessage[]) => void;
  setInboxEvents: (items: InboxEvent[]) => void;
};

export const createRuntimeSlice: StateCreator<
  PilotStore,
  [["zustand/immer", never]],
  [],
  RuntimeSlice
> = (set) => ({
  conversation: null,
  liveTimeline: [],
  connected: false,
  streamReady: false,
  sending: false,
  messageQueue: [],
  inboxEvents: [],
  resetConversationRuntime: () =>
    set((state) => {
      state.conversation = null;
      state.liveTimeline = [];
      state.streamReady = false;
      state.sending = false;
      state.messageQueue = [];
      state.inboxEvents = [];
    }),
  setConversation: (conversation) =>
    set((state) => {
      state.conversation = conversation;
    }),
  setLiveTimeline: (timeline) =>
    set((state) => {
      state.liveTimeline = timeline;
    }),
  clearLiveTimeline: () =>
    set((state) => {
      state.liveTimeline = [];
    }),
  setConnected: (connected) =>
    set((state) => {
      state.connected = connected;
    }),
  setStreamReady: (ready) =>
    set((state) => {
      state.streamReady = ready;
    }),
  setSending: (sending) =>
    set((state) => {
      state.sending = sending;
    }),
  setMessageQueue: (items) =>
    set((state) => {
      state.messageQueue = items;
    }),
  setInboxEvents: (items) =>
    set((state) => {
      state.inboxEvents = items;
    }),
});
