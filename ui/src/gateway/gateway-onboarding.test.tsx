import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { listAgents } from "@/gateway";
import { GatewayOnboarding } from "./GatewayOnboarding";
import { installWebSocket, MockWebSocket } from "../test-support/mock-web-socket";

beforeEach(() => {
  installWebSocket();
});

afterEach(() => {
  for (const socket of MockWebSocket.instances) {
    socket.close(1000, "test teardown");
  }
  MockWebSocket.instances = [];
  MockWebSocket.authenticationRequired = false;
  window.sessionStorage.clear();
  cleanup();
  vi.restoreAllMocks();
});

describe("GatewayOnboarding", () => {
  it("asks for a token only after the gateway requires authentication", async () => {
    MockWebSocket.authenticationRequired = true;

    render(<GatewayOnboarding />);
    const agents = listAgents();

    expect(
      await screen.findByRole("heading", { name: "Connect to this gateway" }),
    ).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("Gateway token"), {
      target: { value: "remote-secret" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Connect" }));

    await waitFor(() =>
      expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual({
        type: "authenticate",
        token: "remote-secret",
      }),
    );
    await expect(agents).resolves.toEqual([]);
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("stays hidden for a local gateway", () => {
    render(<GatewayOnboarding />);
    expect(screen.queryByRole("dialog")).toBeNull();
  });
});
