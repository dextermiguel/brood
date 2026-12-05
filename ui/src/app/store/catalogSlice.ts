import type { StateCreator } from "zustand";

import type { ConversationSummary, ProviderCatalog, ReasoningEffort, ReasoningMode } from "@/api";
import {
  type AssistantReadState,
  loadAssistantReadState,
  saveAssistantReadState,
} from "@/app/conversationReadState";
import type { PilotStore } from "@/app/store/types";
import type { ProviderModelSelection } from "@/app/types";
import type { Defaults } from "@/gateway";

export type CatalogSlice = {
  providers: ProviderCatalog[];
  providerModel: ProviderModelSelection | null;
  conversationDefaults: Defaults | null;
  assistantReadState: AssistantReadState;
  assistantReadStateInitialized: boolean;
  initializeAssistantReadState: (items: ConversationSummary[]) => void;
  markConversationRead: (conversationId: string, assistantMessageId?: string | null) => void;
  setProviders: (items: ProviderCatalog[]) => void;
  setProviderModel: (selection: ProviderModelSelection) => void;
  setConversationDefaults: (defaults: Defaults) => void;
  setPendingModelSettings: (settings: {
    permission_mode?: import("@/api").PermissionMode | null;
    reasoning_effort?: ReasoningEffort | null;
    reasoning_mode?: ReasoningMode | null;
    fast_mode?: boolean | null;
  }) => void;
};

export const createCatalogSlice: StateCreator<
  PilotStore,
  [["zustand/immer", never]],
  [],
  CatalogSlice
> = (set) => {
  const storedReadState = loadAssistantReadState();

  return {
    providers: [],
    providerModel: null,
    conversationDefaults: null,
    assistantReadState: storedReadState ?? {},
    assistantReadStateInitialized: storedReadState !== null,
    initializeAssistantReadState: (items) =>
      set((state) => {
        if (state.assistantReadStateInitialized) return;
        for (const item of items) {
          state.assistantReadState[item.id] = item.last_assistant_message_id ?? null;
        }
        state.assistantReadStateInitialized = true;
        saveAssistantReadState(state.assistantReadState);
      }),
    markConversationRead: (conversationId, assistantMessageId) =>
      set((state) => {
        if (assistantMessageId === undefined) return;
        state.assistantReadState[conversationId] = assistantMessageId;
        saveAssistantReadState(state.assistantReadState);
      }),
    setProviders: (items) =>
      set((state) => {
        state.providers = items;
      }),
    setConversationDefaults: (defaults) =>
      set((state) => {
        state.conversationDefaults = defaults;
        if (state.pendingSelection) {
          if (state.pendingSelection.fast_mode === undefined) {
            state.pendingSelection.fast_mode = defaults.fast_mode;
          }
          if (state.pendingSelection.reasoning_effort === undefined) {
            state.pendingSelection.reasoning_effort = defaults.effort;
          }
        }
      }),
    setProviderModel: (selection) =>
      set((state) => {
        state.providerModel = selection;
        if (state.pendingSelection) {
          Object.assign(state.pendingSelection, selection);

          const model = state.providers
            .find((provider) => provider.id === selection.provider_id)
            ?.models.find((candidate) => candidate.id === selection.model);

          if (
            state.pendingSelection.reasoning_effort &&
            !model?.reasoning_efforts?.includes(state.pendingSelection.reasoning_effort)
          ) {
            state.pendingSelection.reasoning_effort = null;
          }

          if (
            state.pendingSelection.reasoning_mode &&
            !model?.reasoning_modes?.includes(state.pendingSelection.reasoning_mode)
          ) {
            state.pendingSelection.reasoning_mode = null;
          }

          if (state.pendingSelection.fast_mode === true && model?.fast_mode !== true) {
            state.pendingSelection.fast_mode = false;
          }
        }
        state.error = "";
      }),
    setPendingModelSettings: (settings) =>
      set((state) => {
        if (state.pendingSelection) {
          Object.assign(state.pendingSelection, settings);
        }
        state.error = "";
      }),
  };
};
