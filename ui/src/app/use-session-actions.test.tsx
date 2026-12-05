import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { useRef } from "react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { PermissionModeMenu } from "@/PermissionModeMenu";
import type { Conversation } from "@/api";
import { PilotQueryProvider } from "@/app/query";
import { PilotRuntimeProvider } from "@/app/runtime";
import { PilotStoreProvider, usePilotStoreApi } from "@/app/store/PilotStoreProvider";
import { usePilotStore } from "@/app/store/PilotStoreProvider";
import { useSessionActions } from "@/app/useSessionActions";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

const conversation: Conversation = {
  id: "warden",
  title: "Warden",
  model: "claude-opus-4",
  provider_id: "anthropic",
  project_id: null,
  working_dir: "/project",
  archived: false,
  messages: [],
  permission_mode: "manual",
  allow_outside_workdir: false,
};

function SettingsHarness() {
  const store = usePilotStoreApi();
  const seeded = useRef(false);
  if (!seeded.current) {
    seeded.current = true;
    store.setState({ selectedId: "warden", conversation });
  }
  const current = usePilotStore((state) => state.conversation);
  const { updateSettings: handleConversationSettingsChange } = useSessionActions();
  return (
    <PermissionModeMenu
      mode={current?.permission_mode}
      onChange={(permission_mode) => handleConversationSettingsChange({ permission_mode })}
      allowOutsideWorkdir={current?.allow_outside_workdir}
      onAllowOutsideWorkdirChange={(allow_outside_workdir) =>
        handleConversationSettingsChange({ allow_outside_workdir })
      }
    />
  );
}

function mount() {
  render(
    <PilotRuntimeProvider navigate={() => undefined}>
      <PilotQueryProvider>
        <PilotStoreProvider>
          <SettingsHarness />
        </PilotStoreProvider>
      </PilotQueryProvider>
    </PilotRuntimeProvider>,
  );
  fireEvent.click(screen.getByRole("button", { name: "Permission review, current Manual" }));
}

function updates() {
  return MockWebSocket.instances
    .flatMap((socket) => socket.sent)
    .filter((message) => (message as { method?: string }).method === "agents.update");
}

describe("current-agent working-directory authorization", () => {
  beforeEach(() => {
    installWebSocket();
    MockWebSocket.authenticationRequired = false;
  });
  afterEach(() => {
    cleanup();
    for (const socket of MockWebSocket.instances) socket.close(1000, "test teardown");
    MockWebSocket.instances = [];
    MockWebSocket.replies.clear();
    MockWebSocket.holdReplies = false;
  });

  it("persists enabling and disabling without changing manual permission mode", async () => {
    MockWebSocket.respond("agents.update", {
      agent: { id: "warden", allow_outside_workdir: true },
    });
    MockWebSocket.respond("agents.update", {
      agent: { id: "warden", allow_outside_workdir: false },
    });
    mount();
    const toggle = screen.getByRole("switch", { name: /Allow outside working directory/ });
    expect(toggle).not.toBeChecked();
    fireEvent.click(toggle);
    await waitFor(() => expect(toggle).toBeChecked());
    expect(updates()).toEqual([
      expect.objectContaining({ params: { agent_id: "warden", allow_outside_workdir: true } }),
    ]);
    expect(
      screen.getByRole("button", { name: "Permission review, current Manual" }),
    ).toBeInTheDocument();
    fireEvent.click(toggle);
    await waitFor(() => expect(toggle).not.toBeChecked());
    expect(updates()).toEqual([
      expect.objectContaining({ params: { agent_id: "warden", allow_outside_workdir: true } }),
      expect.objectContaining({ params: { agent_id: "warden", allow_outside_workdir: false } }),
    ]);
    expect(
      screen.getByRole("button", { name: "Permission review, current Manual" }),
    ).toBeInTheDocument();
  });

  it("keeps authorization disabled when the update is denied", async () => {
    mount();
    MockWebSocket.holdReplies = true;
    const toggle = screen.getByRole("switch", { name: /Allow outside working directory/ });
    fireEvent.click(toggle);
    await waitFor(() => expect(updates()).toHaveLength(1));
    expect(toggle).toBeDisabled();
    const request = updates()[0] as { id: string };
    MockWebSocket.instances[0].emitProtocol({
      type: "response",
      id: request.id,
      error: { code: "denied", message: "Grant denied" },
    });
    await waitFor(() => expect(toggle).not.toBeDisabled());
    expect(toggle).not.toBeChecked();
  });

  it.each([false, undefined])(
    "does not infer authorization from the request when the server returns %s",
    async (allowOutsideWorkdir) => {
      MockWebSocket.respond("agents.update", {
        agent: { id: "warden", allow_outside_workdir: allowOutsideWorkdir },
      });
      mount();
      const toggle = screen.getByRole("switch", { name: /Allow outside working directory/ });
      fireEvent.click(toggle);
      await waitFor(() => expect(updates()).toHaveLength(1));
      expect(toggle).not.toBeChecked();
    },
  );
});
