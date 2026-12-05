import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { AskRequest } from "@/AskRequest";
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

describe("AskRequest", () => {
  it("sends conversation.send with the selected option label", async () => {
    render(
      <AskRequest
        agentId="live-warden"
        request={{
          type: "ask_requested",
          question: "Which runtime?",
          mode: "single",
          options: [
            { label: "Elixir", value: "Elixir" },
            { label: "Erlang", value: "Erlang" },
          ],
        }}
      />,
    );

    fireEvent.click(screen.getByText("Elixir"));
    fireEvent.click(screen.getByRole("button", { name: "Submit answer" }));

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.send",
          params: { agent_id: "live-warden", text: "Elixir" },
        }),
      );
    });
  });
});
