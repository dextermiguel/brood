import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { PermissionRequest } from "@/PermissionRequest";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

beforeEach(() => {
  installWebSocket();
  MockWebSocket.authenticationRequired = false;
  MockWebSocket.holdReplies = false;
  window.sessionStorage.clear();
});

afterEach(() => {
  for (const socket of MockWebSocket.instances) {
    socket.close(1000, "test teardown");
  }
  MockWebSocket.instances = [];
  MockWebSocket.replies.clear();
  MockWebSocket.holdReplies = false;
  MockWebSocket.authenticationRequired = false;
  window.sessionStorage.clear();
});

function renderRequest(agentId = "live-warden") {
  return render(
    <PermissionRequest
      agentId={agentId}
      request={{
        type: "permission_requested",
        prompt: "Allow writing hello.txt?",
      }}
    />,
  );
}

function approvalRequests() {
  return (MockWebSocket.instances.at(-1)?.sent ?? []).filter(
    (item) =>
      item !== null &&
      typeof item === "object" &&
      "method" in item &&
      item.method === "conversation.approval",
  );
}

describe("PermissionRequest", () => {
  it("sends conversation.approval allow for the agent", async () => {
    renderRequest();

    fireEvent.click(screen.getByRole("button", { name: "Allow" }));

    await waitFor(() => {
      expect(approvalRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.approval",
          params: { agent_id: "live-warden", decision: "allow" },
        }),
      );
    });
  });

  it("sends conversation.approval deny for the agent", async () => {
    renderRequest();

    fireEvent.click(screen.getByRole("button", { name: "Deny" }));

    await waitFor(() => {
      expect(approvalRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.approval",
          params: { agent_id: "live-warden", decision: "deny" },
        }),
      );
    });
  });

  it("does not issue a second request while one is in flight", async () => {
    MockWebSocket.holdReplies = true;
    renderRequest();

    fireEvent.click(screen.getByRole("button", { name: "Allow" }));

    await waitFor(() => {
      expect(approvalRequests()).toHaveLength(1);
    });
    expect(screen.getByRole("button", { name: "Allow" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Deny" })).toBeDisabled();

    fireEvent.click(screen.getByRole("button", { name: "Deny" }));

    expect(approvalRequests()).toHaveLength(1);
    expect(approvalRequests()[0]).toEqual(
      expect.objectContaining({
        type: "request",
        method: "conversation.approval",
        params: { agent_id: "live-warden", decision: "allow" },
      }),
    );
  });
});
