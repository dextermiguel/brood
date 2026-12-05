import { useEffect, useRef } from "react";

import { useConversationListQuery } from "@/app/query";
import { usePilotNavigation } from "@/app/runtime";
import { usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { refreshCatalog } from "@/app/store/refresh";
import type { AppRouteSelection } from "@/app/types";

function applyExplicitRoute(route: AppRouteSelection, store: ReturnType<typeof usePilotStoreApi>) {
  if (route.kind === "conversation") {
    store.getState().selectConversation(route.id);
  }
}

export function useInitializePilot(route: AppRouteSelection) {
  const store = usePilotStoreApi();
  const navigate = usePilotNavigation();
  const conversations = useConversationListQuery();
  const latestRoute = useRef(route);
  latestRoute.current = route;

  useEffect(() => {
    applyExplicitRoute(latestRoute.current, store);
    store.getState().setInitialized(true);

    void refreshCatalog(store).catch(() => store.getState().setError("Could not load models."));
  }, [store]);

  useEffect(() => {
    if (conversations.isError) {
      store.getState().setError("Could not load the agent roster.");
    }
  }, [conversations.isError, store]);

  useEffect(() => {
    if (!conversations.data) return;

    const currentRoute = latestRoute.current;
    if (currentRoute.kind !== "index") {
      return;
    }

    const state = store.getState();
    if (state.newSession || state.pendingSelection || state.selectedId) return;

    const initial = conversations.data.find((item) => !item.archived) ?? conversations.data[0];
    if (initial) {
      state.selectConversation(initial.id);
      navigate({ kind: "conversation", id: initial.id }, true);
    } else {
      state.openNewSession();
    }
  }, [conversations.data, navigate, store]);
}
