import { cleanup, fireEvent, render, waitFor } from "@testing-library/react";
import { useRef } from "react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import type { Conversation } from "@/api";
import { ComposerRefProvider } from "@/app/ComposerRefProvider";
import { PilotQueryProvider } from "@/app/query";
import { PilotRuntimeProvider } from "@/app/runtime";
import { PilotStoreProvider, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { useCompactionAction } from "@/app/useCompactionAction";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

const conversation: Conversation = {
  id: "warden",
  title: "Warden",
  model: "claude-opus-4",
  provider_id: "anthropic",
  project_id: null,
  working_dir: "/workspace/project/.worktrees/warden",
  archived: false,
  messages: [],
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

function CompactHarness() {
  const store = usePilotStoreApi();
  const seeded = useRef(false);
  if (!seeded.current) {
    seeded.current = true;
    store.setState({
      selectedId: "warden",
      conversation,
      messageQueue: [],
    });
  }
  const compact = useCompactionAction();
  return (
    <button type="button" onClick={() => void compact()}>
      compact
    </button>
  );
}

describe("useCompactionAction", () => {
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

  it("issues conversation.compact for the selected agent", async () => {
    const { getByRole } = render(
      <Providers>
        <CompactHarness />
      </Providers>,
    );

    fireEvent.click(getByRole("button", { name: "compact" }));

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.compact",
          params: { agent_id: "warden" },
        }),
      );
    });
  });
});
