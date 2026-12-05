import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { ManualApprovalCard } from "@/ManualApprovalCard";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

beforeEach(() => {
  installWebSocket();
  MockWebSocket.authenticationRequired = false;
  window.sessionStorage.clear();
});

afterEach(() => {
  for (const socket of MockWebSocket.instances) {
    socket.close(1000, "test teardown");
  }
  MockWebSocket.instances = [];
  MockWebSocket.replies.clear();
  MockWebSocket.authenticationRequired = false;
  window.sessionStorage.clear();
});

describe("ManualApprovalCard", () => {
  it.each([undefined, "manual approval required"])(
    "sends legacy manual approval allow with reason %s",
    async (reason) => {
      render(
        <ManualApprovalCard
          agentId="live-warden"
          request={{
            call_id: "call-9",
            tool: "elixir_repl",
            description: "Write hello.txt",
            reason,
            source: 'File.write!("hello.txt", "hi")',
          }}
        />,
      );

      expect(screen.getByRole("region", { name: "Manual approval required" })).toBeInTheDocument();
      expect(screen.queryByRole("button", { name: "Allow once" })).not.toBeInTheDocument();
      expect(screen.getByText("Write hello.txt")).toBeTruthy();
      expect(screen.getByText('File.write!("hello.txt", "hi")')).toBeTruthy();
      fireEvent.click(screen.getByRole("button", { name: "Allow" }));

      await waitFor(() => {
        expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
          expect.objectContaining({
            type: "request",
            method: "conversation.manual_approval",
            params: { agent_id: "live-warden", call_id: "call-9", decision: "allow" },
          }),
        );
      });
    },
  );

  it("sends conversation.manual_approval deny with the call id", async () => {
    render(
      <ManualApprovalCard
        agentId="live-warden"
        request={{
          call_id: "call-9",
          tool: "elixir_repl",
          description: "Remove x",
          source: 'File.rm!("x")',
        }}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Deny" }));

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.manual_approval",
          params: { agent_id: "live-warden", call_id: "call-9", decision: "deny" },
        }),
      );
    });
  });
});
