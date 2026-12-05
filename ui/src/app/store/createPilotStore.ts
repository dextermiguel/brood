import { immer } from "zustand/middleware/immer";
import { createStore } from "zustand/vanilla";

import { createCatalogSlice } from "@/app/store/catalogSlice";
import { createRuntimeSlice } from "@/app/store/runtimeSlice";
import { createSessionSlice } from "@/app/store/sessionSlice";
import type { PilotStore } from "@/app/store/types";
import { createUiSlice } from "@/app/store/uiSlice";

export function createPilotStore() {
  return createStore<PilotStore>()(
    immer((...args) => ({
      ...createCatalogSlice(...args),
      ...createSessionSlice(...args),
      ...createRuntimeSlice(...args),
      ...createUiSlice(...args),
    })),
  );
}

export type PilotStoreApi = ReturnType<typeof createPilotStore>;
