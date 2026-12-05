import { cleanup, render, screen, waitFor } from "@testing-library/react";
import { useRef } from "react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { ComposerRefProvider } from "@/app/ComposerRefProvider";
import { PilotQueryProvider } from "@/app/query";
import { PilotRuntimeProvider } from "@/app/runtime";
import {
  PilotStoreProvider,
  usePilotStore,
  usePilotStoreApi,
} from "@/app/store/PilotStoreProvider";
import { useConversationStream } from "@/app/useConversationStream";
import type { Agent } from "@/gateway";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

const agent: Agent = {
  id: "warden",
  name: "Warden",
  status: "idle",
  model: "claude-opus-4",
  provider: "anthropic",
  archived: false,
  pinned: true,
  work_root: "/workspace/project/.worktrees/warden",
};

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

function StreamHarness() {
  const store = usePilotStoreApi();
  const seeded = useRef(false);
  if (!seeded.current) {
    seeded.current = true;
    store.getState().selectConversation(agent.id);
  }
  useConversationStream(agent);
  const conversation = usePilotStore((state) => state.conversation);
  return <div data-testid="title">{conversation?.title ?? ""}</div>;
}

describe("useConversationStream", () => {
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

  it("loads the selected agent's conversation through conversation.get", async () => {
    MockWebSocket.respond("conversation.get", {
      conversation: {
        agent_id: "warden",
        status: "idle",
        model: "claude-opus-4",
        provider: "anthropic",
        messages: [
          { role: "user", text: "What is Brood's one tool?", at: "2026-09-16T17:04:11.000Z" },
        ],
      },
    });

    render(
      <Providers>
        <StreamHarness />
      </Providers>,
    );

    await waitFor(() => {
      expect(screen.getByTestId("title")).toHaveTextContent("Warden");
    });
    expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
      expect.objectContaining({
        type: "request",
        method: "conversation.get",
        params: { agent_id: "warden", limit: 250 },
      }),
    );
  });
});
