import { createContext, type ReactNode, useContext } from "react";

import type { AppRouteSelection } from "@/app/types";

export type Navigate = (selection: AppRouteSelection, replace?: boolean) => void;

const NavigationContext = createContext<Navigate | null>(null);

export function PilotRuntimeProvider({
  navigate,
  children,
}: {
  navigate: Navigate;
  children: ReactNode;
}) {
  return <NavigationContext.Provider value={navigate}>{children}</NavigationContext.Provider>;
}

export function usePilotNavigation(): Navigate {
  const navigate = useContext(NavigationContext);
  if (!navigate) throw new Error("Brood runtime is not available");
  return navigate;
}
