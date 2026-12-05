import type { StateCreator } from "zustand";
import { codeViewerScopeKey } from "@/app/store/selectors";
import type { PilotStore } from "@/app/store/types";
import type { DeleteTarget, RegenerateTarget, RenameTarget } from "@/app/types";
import {
  CODE_VIEWER_MAX_WIDTH,
  CODE_VIEWER_MIN_WIDTH,
  CODE_VIEWER_TREE_MAX_WIDTH,
  CODE_VIEWER_TREE_MIN_WIDTH,
  clampWidth,
  getCodeViewerOpenPreference,
  getCodeViewerTreeWidthPreference,
  getCodeViewerWidthPreference,
  getShowThinkingPreference,
  getSidebarCollapsedPreference,
  getSidebarWidthPreference,
  SIDEBAR_MAX_WIDTH,
  SIDEBAR_MIN_WIDTH,
  saveCodeViewerOpenPreference,
  saveCodeViewerTreeWidthPreference,
  saveCodeViewerWidthPreference,
  saveShowThinkingPreference,
  saveSidebarCollapsedPreference,
  saveSidebarWidthPreference,
} from "@/appearance";

export type CodeViewerTabsState = {
  tabs: string[];
  activePath: string | null;
};

export type CodeViewerReveal = {
  path: string;
  line: number;
  nonce: number;
};

export type UiSlice = {
  error: string;
  sidebarOpen: boolean;
  sidebarCollapsed: boolean;
  sidebarWidth: number;
  codeViewerWidth: number;
  codeViewerTreeWidth: number;
  settingsOpen: boolean;
  codeViewerOpen: boolean;
  codeViewerTabsByScope: Record<string, CodeViewerTabsState>;
  codeViewerReveal: CodeViewerReveal | null;
  showThinking: boolean;
  renameTarget: RenameTarget | null;
  deleteTarget: DeleteTarget | null;
  regenerateTarget: RegenerateTarget | null;
  creating: boolean;
  managing: boolean;
  compactingConversationId: string | null;
  initialized: boolean;
  setError: (message: string) => void;
  setSidebarOpen: (open: boolean) => void;
  setSidebarCollapsed: (collapsed: boolean) => void;
  setSidebarWidth: (width: number) => void;
  setCodeViewerWidth: (width: number) => void;
  setCodeViewerTreeWidth: (width: number) => void;
  setSettingsOpen: (open: boolean) => void;
  setCodeViewerOpen: (open: boolean) => void;
  openCodeViewer: (path?: string | null, line?: number | null) => void;
  setCodeViewerPath: (path: string | null) => void;
  closeCodeViewerTab: (path: string) => void;
  setShowThinking: (showThinking: boolean) => void;
  setRenameTarget: (target: RenameTarget | null) => void;
  setDeleteTarget: (target: DeleteTarget | null) => void;
  setRegenerateTarget: (target: RegenerateTarget | null) => void;
  setCreating: (creating: boolean) => void;
  setManaging: (managing: boolean) => void;
  setCompactingConversationId: (conversationId: string | null) => void;
  setInitialized: (initialized: boolean) => void;
};

export const createUiSlice: StateCreator<PilotStore, [["zustand/immer", never]], [], UiSlice> = (
  set,
) => ({
  error: "",
  sidebarOpen: false,
  sidebarCollapsed: getSidebarCollapsedPreference(),
  sidebarWidth: getSidebarWidthPreference(),
  codeViewerWidth: getCodeViewerWidthPreference(),
  codeViewerTreeWidth: getCodeViewerTreeWidthPreference(),
  settingsOpen: false,
  codeViewerOpen: getCodeViewerOpenPreference(),
  codeViewerTabsByScope: {},
  codeViewerReveal: null,
  showThinking: getShowThinkingPreference(),
  renameTarget: null,
  deleteTarget: null,
  regenerateTarget: null,
  creating: false,
  managing: false,
  compactingConversationId: null,
  initialized: false,
  setError: (message) =>
    set((state) => {
      state.error = message;
    }),
  setSidebarOpen: (open) =>
    set((state) => {
      state.sidebarOpen = open;
    }),
  setSidebarCollapsed: (collapsed) =>
    set((state) => {
      state.sidebarCollapsed = collapsed;
      saveSidebarCollapsedPreference(collapsed);
    }),
  setSidebarWidth: (width) =>
    set((state) => {
      const clamped = clampWidth(width, SIDEBAR_MIN_WIDTH, SIDEBAR_MAX_WIDTH);
      state.sidebarWidth = clamped;
      saveSidebarWidthPreference(clamped);
    }),
  setCodeViewerWidth: (width) =>
    set((state) => {
      const clamped = clampWidth(width, CODE_VIEWER_MIN_WIDTH, CODE_VIEWER_MAX_WIDTH);
      state.codeViewerWidth = clamped;
      saveCodeViewerWidthPreference(clamped);
    }),
  setCodeViewerTreeWidth: (width) =>
    set((state) => {
      const clamped = clampWidth(width, CODE_VIEWER_TREE_MIN_WIDTH, CODE_VIEWER_TREE_MAX_WIDTH);
      state.codeViewerTreeWidth = clamped;
      saveCodeViewerTreeWidthPreference(clamped);
    }),
  setSettingsOpen: (open) =>
    set((state) => {
      state.settingsOpen = open;
    }),
  setCodeViewerOpen: (open) =>
    set((state) => {
      state.codeViewerOpen = open;
      saveCodeViewerOpenPreference(open);
    }),
  openCodeViewer: (path = null, line = null) =>
    set((state) => {
      state.codeViewerOpen = true;
      saveCodeViewerOpenPreference(true);
      const key = codeViewerScopeKey(state);
      if (!key || path === null) return;
      const current = state.codeViewerTabsByScope[key] ?? { tabs: [], activePath: null };
      const tabs = current.tabs.includes(path) ? current.tabs : [...current.tabs, path];
      state.codeViewerTabsByScope[key] = { tabs, activePath: path };
      if (line !== null) {
        const nonce = (state.codeViewerReveal?.nonce ?? 0) + 1;
        state.codeViewerReveal = { path, line, nonce };
      }
    }),
  setCodeViewerPath: (path) =>
    set((state) => {
      const key = codeViewerScopeKey(state);
      if (!key) return;
      const current = state.codeViewerTabsByScope[key] ?? { tabs: [], activePath: null };
      if (path === null) {
        state.codeViewerTabsByScope[key] = { ...current, activePath: null };
        return;
      }
      const tabs = current.tabs.includes(path) ? current.tabs : [...current.tabs, path];
      state.codeViewerTabsByScope[key] = { tabs, activePath: path };
    }),
  closeCodeViewerTab: (path) =>
    set((state) => {
      const key = codeViewerScopeKey(state);
      if (!key) return;
      const current = state.codeViewerTabsByScope[key];
      if (!current) return;
      const index = current.tabs.indexOf(path);
      if (index === -1) return;
      const tabs = current.tabs.filter((tab) => tab !== path);
      let activePath = current.activePath;
      if (activePath === path) {
        activePath = tabs[index] ?? tabs[index - 1] ?? null;
      }
      state.codeViewerTabsByScope[key] = { tabs, activePath };
    }),
  setShowThinking: (showThinking) =>
    set((state) => {
      state.showThinking = showThinking;
      saveShowThinkingPreference(showThinking);
    }),
  setRenameTarget: (target) =>
    set((state) => {
      state.renameTarget = target;
    }),
  setDeleteTarget: (target) =>
    set((state) => {
      state.deleteTarget = target;
    }),
  setRegenerateTarget: (target) =>
    set((state) => {
      state.regenerateTarget = target;
    }),
  setCreating: (creating) =>
    set((state) => {
      state.creating = creating;
    }),
  setManaging: (managing) =>
    set((state) => {
      state.managing = managing;
    }),
  setCompactingConversationId: (conversationId) =>
    set((state) => {
      state.compactingConversationId = conversationId;
    }),
  setInitialized: (initialized) =>
    set((state) => {
      state.initialized = initialized;
    }),
});
