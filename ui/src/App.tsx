import { ComposerRefProvider } from "@/app/ComposerRefProvider";
import { CodeViewerToggle, PilotCodeViewer } from "@/app/PilotCodeViewer";
import { PilotDialogs } from "@/app/PilotDialogs";
import { PilotSidebar } from "@/app/PilotSidebar";
import { PilotWorkspace } from "@/app/PilotWorkspace";
import { PilotQueryProvider } from "@/app/query";
import { PilotRuntimeProvider } from "@/app/runtime";
import { PilotStoreProvider, usePilotStore } from "@/app/store/PilotStoreProvider";
import type { AppRouteSelection } from "@/app/types";
import { useInitializePilot } from "@/app/useInitializePilot";
import { usePilotEffects } from "@/app/usePilotEffects";
import { useRouteSync } from "@/app/useRouteSync";
import { useSubmitFirstMessage } from "@/app/useSubmitFirstMessage";
import { GatewayOnboarding } from "@/gateway/GatewayOnboarding";
import { GatewayStatusBar } from "@/GatewayStatusBar";

export type { AppRouteSelection } from "@/app/types";

export type AppProps = {
  route?: AppRouteSelection;
  onNavigate?: (selection: AppRouteSelection, replace?: boolean) => void;
};

const ignoreNavigation = () => undefined;
const defaultRoute: AppRouteSelection = { kind: "index" };

function PilotApplication({ route }: { route: AppRouteSelection }) {
  useInitializePilot(route);
  useRouteSync(route);
  usePilotEffects();
  useSubmitFirstMessage();
  const connected = usePilotStore((state) => state.connected);
  const streamReady = usePilotStore((state) => state.streamReady);

  return (
    <div className="relative flex h-full flex-col overflow-hidden">
      <GatewayOnboarding />
      <main className="app-shell relative flex min-h-0 flex-1 overflow-hidden bg-sidebar text-foreground">
        <PilotSidebar />
        <PilotWorkspace />
        <PilotCodeViewer />
        <div className="pointer-events-none absolute right-3 top-3 z-40 hidden md:block">
          <div className="pointer-events-auto">
            <CodeViewerToggle />
          </div>
        </div>
        <PilotDialogs />
      </main>
      <GatewayStatusBar connected={connected} streamReady={streamReady} />
    </div>
  );
}

export function App({ route = defaultRoute, onNavigate = ignoreNavigation }: AppProps = {}) {
  return (
    <PilotRuntimeProvider navigate={onNavigate}>
      <PilotQueryProvider>
        <PilotStoreProvider>
          <ComposerRefProvider>
            <PilotApplication route={route} />
          </ComposerRefProvider>
        </PilotStoreProvider>
      </PilotQueryProvider>
    </PilotRuntimeProvider>
  );
}
