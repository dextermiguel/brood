import { createContext, type ReactNode, type RefObject, useContext, useRef } from "react";

import type { PromptComposerHandle } from "@/PromptComposer";

const ComposerRefContext = createContext<RefObject<PromptComposerHandle | null> | null>(null);

export function ComposerRefProvider({ children }: { children: ReactNode }) {
  const composerRef = useRef<PromptComposerHandle | null>(null);
  return <ComposerRefContext.Provider value={composerRef}>{children}</ComposerRefContext.Provider>;
}

export function useComposerRef() {
  const composerRef = useContext(ComposerRefContext);
  if (!composerRef) throw new Error("Composer ref is not available");
  return composerRef;
}
