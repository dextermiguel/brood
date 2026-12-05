import type { CatalogSlice } from "@/app/store/catalogSlice";
import type { RuntimeSlice } from "@/app/store/runtimeSlice";
import type { SessionSlice } from "@/app/store/sessionSlice";
import type { UiSlice } from "@/app/store/uiSlice";

export type PilotStore = CatalogSlice & SessionSlice & RuntimeSlice & UiSlice;
