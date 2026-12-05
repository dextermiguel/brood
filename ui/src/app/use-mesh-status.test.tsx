import { cleanup, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { useMeshStatus } from "@/app/use-mesh-status";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

function Harness() {
  const mesh = useMeshStatus();
  return (
    <div data-testid="mesh">
      {mesh.enabled ? "on" : "off"}:{mesh.peers.map((peer) => peer.node).join(",")}:
      {mesh.remote_agents.map((agent) => agent.address).join(",")}
    </div>
  );
}

function meshPayload(node: string, agentId: string) {
  return {
    enabled: true,
    node_name: "node-alpha",
    listen: "0.0.0.0:3032",
    peers: [{ node, address: `ws://${node}:3032/mesh`, connected: true, source: "config" }],
    remote_agents: [
      {
        id: agentId,
        name: "worker",
        description: "",
        status: "idle",
        project_root: "/work",
        archived: false,
        node,
        remote: true,
        address: `${node}/${agentId}`,
      },
    ],
  };
}

describe("useMeshStatus", () => {
  beforeEach(() => {
    MockWebSocket.instances = [];
    installWebSocket();
  });

  afterEach(() => {
    cleanup();
    MockWebSocket.instances.forEach((socket) => socket.close());
  });

  it("requests mesh.status on mount and exposes the fetched roster", async () => {
    MockWebSocket.respond("mesh.status", meshPayload("node-beta", "9xAbC"));

    render(<Harness />);

    await waitFor(() => {
      expect(screen.getByTestId("mesh").textContent).toBe("on:node-beta:node-beta/9xAbC");
    });

    const methods = MockWebSocket.instances
      .flatMap((socket) => socket.sent as Array<{ method?: string }>)
      .map((message) => message.method);
    expect(methods).toContain("mesh.status");
  });

  it("replaces the fetched status when a mesh.changed event arrives", async () => {
    MockWebSocket.respond("mesh.status", meshPayload("node-beta", "9xAbC"));

    render(<Harness />);

    await waitFor(() => {
      expect(screen.getByTestId("mesh").textContent).toContain("node-beta/9xAbC");
    });

    const socket = MockWebSocket.instances[0];
    socket.emitProtocol({
      type: "event",
      event: "mesh.changed",
      mesh: meshPayload("node-gamma", "7zQrS"),
    });

    await waitFor(() => {
      expect(screen.getByTestId("mesh").textContent).toBe("on:node-gamma:node-gamma/7zQrS");
    });
  });

  it("ignores unrelated protocol events", async () => {
    MockWebSocket.respond("mesh.status", meshPayload("node-beta", "9xAbC"));

    render(<Harness />);

    await waitFor(() => {
      expect(screen.getByTestId("mesh").textContent).toContain("node-beta/9xAbC");
    });

    MockWebSocket.instances[0].emitProtocol({ type: "event", event: "agents.updated" });

    await waitFor(() => {
      expect(screen.getByTestId("mesh").textContent).toBe("on:node-beta:node-beta/9xAbC");
    });
  });
});
