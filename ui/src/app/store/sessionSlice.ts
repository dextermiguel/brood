import type { StateCreator } from "zustand";

import type { Attachment, ConversationSelection } from "@/api";
import type { PilotStore } from "@/app/store/types";

export type SessionSlice = {
  selectedId: string | null;
  pendingSelection: ConversationSelection | null;
  queuedFirstMessage: { text: string; attachments: Attachment[] } | null;
  newSession: boolean;
  selectConversation: (id: string) => void;
  prepareConversation: (
    selection: ConversationSelection | null,
    existingId?: string | null,
  ) => void;
  openNewSession: () => void;
  setQueuedFirstMessage: (message: { text: string; attachments: Attachment[] } | null) => void;
};

export const createSessionSlice: StateCreator<
  PilotStore,
  [["zustand/immer", never]],
  [],
  SessionSlice
> = (set) => ({
  selectedId: null,
  pendingSelection: null,
  queuedFirstMessage: null,
  newSession: false,
  selectConversation: (id) =>
    set((state) => {
      state.selectedId = id;
      state.pendingSelection = null;
      state.queuedFirstMessage = null;
      state.messageQueue = [];
      state.newSession = false;
      state.sidebarOpen = false;
    }),
  prepareConversation: (selection, existingId = null) =>
    set((state) => {
      state.selectedId = existingId;
      state.pendingSelection =
        existingId || !selection
          ? null
          : {
              ...(state.providerModel ?? {}),
              ...selection,
            };
      state.queuedFirstMessage = null;
      state.messageQueue = [];
      state.conversation = null;
      state.liveTimeline = [];
      state.streamReady = false;
      state.sending = false;
      state.newSession = false;
      state.sidebarOpen = false;
      state.error = "";
    }),
  openNewSession: () =>
    set((state) => {
      state.selectedId = null;
      state.pendingSelection = {
        ...(state.providerModel ?? {}),
        ...(state.conversationDefaults
          ? {
              fast_mode: state.conversationDefaults.fast_mode,
              reasoning_effort: state.conversationDefaults.effort,
            }
          : {}),
      };
      state.queuedFirstMessage = null;
      state.messageQueue = [];
      state.conversation = null;
      state.liveTimeline = [];
      state.streamReady = false;
      state.sending = false;
      state.newSession = true;
      state.sidebarOpen = false;
      state.error = "";
    }),
  setQueuedFirstMessage: (text) =>
    set((state) => {
      state.queuedFirstMessage = text;
    }),
});
