import { cleanup, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { ComposerRefProvider } from "@/app/ComposerRefProvider";
import { PilotQueryProvider, useConversationListQuery } from "@/app/query";
import { PilotRuntimeProvider } from "@/app/runtime";
import { PilotStoreProvider } from "@/app/store/PilotStoreProvider";
import { usePilotEffects } from "@/app/usePilotEffects";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

function Providers({ children }: { children: React.ReactNode }) {
  return (
    <PilotRuntimeProvider navigate={() => undefined}>
      <PilotQueryProvider>
        <PilotStoreProvider>
          <ComposerRefProvider>{children}</ComposerRefProvider>
        </PilotStoreProvider>
      </PilotQueryProvider>
    </PilotRuntimeProvider>
  );
}

function RosterHarness() {
  usePilotEffects();
  const roster = useConversationListQuery();
  return <div data-testid="roster">{(roster.data ?? []).map((item) => item.title).join(",")}</div>;
}

describe("usePilotEffects", () => {
  beforeEach(() => {
    installWebSocket();
    MockWebSocket.authenticationRequired = false;
  });

  afterEach(() => {
    for (const socket of MockWebSocket.instances) {
      socket.close(1000, "test teardown");
    }
    MockWebSocket.instances = [];
    MockWebSocket.replies.clear();
    MockWebSocket.authenticationRequired = false;
    cleanup();
  });

  it("refreshes the roster when agents.updated is pushed", async () => {
    MockWebSocket.respond("agents.list", {
      agents: [
        {
          id: "warden",
          name: "Warden",
          status: "idle",
          model: "claude-opus-4",
          provider: "anthropic",
        },
      ],
    });
    MockWebSocket.respond("agents.list", {
      agents: [
        {
          id: "warden",
          name: "Warden",
          status: "idle",
          model: "claude-opus-4",
          provider: "anthropic",
        },
        {
          id: "scout",
          name: "Scout",
          status: "running",
          model: "claude-sonnet-4",
          provider: "anthropic",
        },
      ],
    });

    render(
      <Providers>
        <RosterHarness />
      </Providers>,
    );

    await waitFor(() => {
      expect(screen.getByTestId("roster")).toHaveTextContent("Warden");
    });

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    MockWebSocket.instances.at(-1)!.emitProtocol({ type: "event", event: "agents.updated" });

    await waitFor(() => {
      expect(screen.getByTestId("roster")).toHaveTextContent("Warden,Scout");
    });
  });
});
