import type { RouterHistory } from "@tanstack/history";
import {
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
  useNavigate,
  useRouterState,
} from "@tanstack/react-router";
import { useCallback, useMemo } from "react";

import { App, type AppRouteSelection } from "./App";

function RoutedApp() {
  const location = useRouterState({ select: (state) => state.location });
  const navigate = useNavigate();

  const onNavigate = useCallback(
    (selection: AppRouteSelection, replace = false) => {
      if (selection.kind === "conversation") {
        void navigate({
          to: "/agents/$agentId",
          params: { agentId: selection.id },
          replace,
        });
      } else {
        void navigate({ to: "/", replace });
      }
    },
    [navigate],
  );

  const pathname = location.pathname;
  const stableRoute = useMemo<AppRouteSelection>(() => {
    if (pathname.startsWith("/agents/")) {
      return {
        kind: "conversation",
        id: decodeURIComponent(pathname.slice("/agents/".length)),
      };
    }

    return { kind: "index" };
  }, [pathname]);

  return <App key="pilot-app" route={stableRoute} onNavigate={onNavigate} />;
}

const rootRoute = createRootRoute({
  component: RoutedApp,
});

const indexRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/",
});

const agentRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/agents/$agentId",
});

const routeTree = rootRoute.addChildren([indexRoute, agentRoute]);

export function createAppRouter(history?: RouterHistory) {
  return createRouter({ routeTree, history });
}

export const router = createAppRouter();

export function AppRouter() {
  return <RouterProvider router={router} />;
}

declare module "@tanstack/react-router" {
  interface Register {
    router: typeof router;
  }
}
