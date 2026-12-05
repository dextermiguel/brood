import { useEffect } from "react";

import type { ConversationSelection } from "@/api";
import { usePilotStore, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import type { AppRouteSelection } from "@/app/types";

function routeMatches(
  route: AppRouteSelection,
  state: {
    selectedId: string | null;
    pendingSelection: ConversationSelection | null;
    newSession: boolean;
  },
) {
  if (route.kind === "conversation") return state.selectedId === route.id;
  return state.selectedId === null;
}

export function useRouteSync(route: AppRouteSelection) {
  const store = usePilotStoreApi();
  const initialized = usePilotStore((state) => state.initialized);

  useEffect(() => {
    if (!initialized) return;

    const state = store.getState();
    if (routeMatches(route, state)) return;

    if (route.kind === "conversation") {
      state.selectConversation(route.id);
    }
  }, [initialized, route, store]);
}
