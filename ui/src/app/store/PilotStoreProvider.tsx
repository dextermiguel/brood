import { createContext, type ReactNode, useContext, useRef } from "react";
import { useStore } from "zustand";

import { createPilotStore, type PilotStoreApi } from "@/app/store/createPilotStore";
import type { PilotStore } from "@/app/store/types";

const PilotStoreContext = createContext<PilotStoreApi | null>(null);

export function PilotStoreProvider({ children }: { children: ReactNode }) {
  const storeRef = useRef<PilotStoreApi | null>(null);
  if (!storeRef.current) storeRef.current = createPilotStore();

  return (
    <PilotStoreContext.Provider value={storeRef.current}>{children}</PilotStoreContext.Provider>
  );
}

export function usePilotStore<T>(selector: (state: PilotStore) => T): T {
  const store = useContext(PilotStoreContext);
  if (!store) throw new Error("Brood store is not available");
  return useStore(store, selector);
}

export function usePilotStoreApi(): PilotStoreApi {
  const store = useContext(PilotStoreContext);
  if (!store) throw new Error("Brood store is not available");
  return store;
}
