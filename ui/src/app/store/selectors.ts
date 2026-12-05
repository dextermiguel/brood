import type { PilotStore } from "@/app/store/types";

export function selectRunLive(state: Pick<PilotStore, "liveTimeline">, selectedRunning = false) {
  return state.liveTimeline.length > 0 || selectedRunning;
}

export function selectInFlight(
  state: Pick<PilotStore, "sending" | "liveTimeline">,
  selectedRunning = false,
) {
  return state.sending || selectRunLive(state, selectedRunning);
}

export function selectComposerReady(state: PilotStore) {
  const pendingReady = Boolean(
    (state.pendingSelection || state.newSession) &&
      (state.pendingSelection?.provider_id || state.providerModel?.provider_id) &&
      (state.pendingSelection?.model || state.providerModel?.model),
  );
  return pendingReady || Boolean(state.conversation && state.streamReady);
}

export function selectCodeViewerOpen(state: Pick<PilotStore, "codeViewerOpen">) {
  return state.codeViewerOpen;
}

export function codeViewerScopeKey(_state?: Pick<PilotStore, "conversation">): string {
  return "project";
}

const EMPTY_TABS: string[] = [];

export function selectCodeViewerTabs(
  state: Pick<PilotStore, "conversation" | "codeViewerTabsByScope">,
): string[] {
  const key = codeViewerScopeKey(state);
  return key ? (state.codeViewerTabsByScope[key]?.tabs ?? EMPTY_TABS) : EMPTY_TABS;
}

export function selectCodeViewerPath(
  state: Pick<PilotStore, "conversation" | "codeViewerTabsByScope">,
) {
  const key = codeViewerScopeKey(state);
  return key ? (state.codeViewerTabsByScope[key]?.activePath ?? null) : null;
}

export function selectCodeViewerReveal(state: Pick<PilotStore, "codeViewerReveal">) {
  return state.codeViewerReveal;
}
