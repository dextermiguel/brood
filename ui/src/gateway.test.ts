import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { authenticateGateway, cancelRun, listAgents, subscribeProtocol } from "./gateway";
import { installWebSocket, MockWebSocket } from "./test-support/mock-web-socket";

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
  MockWebSocket.holdReplies = false;
  MockWebSocket.authenticationRequired = false;
  window.sessionStorage.clear();
  vi.unstubAllGlobals();
});

describe("GatewaySocket", () => {
  it("opens the configured socket URL when the injected constant is set", async () => {
    vi.stubGlobal("__BROOD_SOCKET_URL__", "ws://127.0.0.1:3999/socket");

    await listAgents();

    expect(MockWebSocket.instances.at(-1)?.url).toBe("ws://127.0.0.1:3999/socket");
  });

  it("opens the page-origin socket when the injected constant is unset", async () => {
    vi.stubGlobal("__BROOD_SOCKET_URL__", "");

    await listAgents();

    const protocol = window.location.protocol === "https:" ? "wss:" : "ws:";
    expect(MockWebSocket.instances.at(-1)?.url).toBe(`${protocol}//${window.location.host}/socket`);
  });

  it("listAgents sends agents.list and resolves to the response agents", async () => {
    const agents = [{ id: "warden", status: "idle" }];
    MockWebSocket.respond("agents.list", { agents });

    await expect(listAgents()).resolves.toEqual(agents);

    expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
      expect.objectContaining({ type: "request", method: "agents.list" }),
    );
  });

  it("subscribeProtocol delivers a pushed agents.updated event", async () => {
    const received: unknown[] = [];
    const unsubscribe = subscribeProtocol(
      (event) => received.push(event),
      () => {},
    );

    await vi.waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    MockWebSocket.instances.at(-1)!.emitProtocol({ type: "event", event: "agents.updated" });

    expect(received).toContainEqual(
      expect.objectContaining({ type: "event", event: "agents.updated" }),
    );
    unsubscribe();
  });

  it("authenticateGateway unlocks listAgents after the gateway requires auth", async () => {
    MockWebSocket.authenticationRequired = true;
    const pending = listAgents();

    await vi.waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    authenticateGateway("token");

    expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual({
      type: "authenticate",
      token: "token",
    });
    await expect(pending).resolves.toEqual([]);
  });

  it("cancelRun sends conversation.cancel with the agent id", async () => {
    await cancelRun("live-warden");

    expect(MockWebSocket.instances.at(-1)?.sent).toContainEqual(
      expect.objectContaining({
        type: "request",
        method: "conversation.cancel",
        params: { agent_id: "live-warden" },
      }),
    );
  });

  it("unsubscribing a listener does not reject an in-flight request or close the socket", async () => {
    MockWebSocket.holdReplies = true;
    const unsubscribe = subscribeProtocol(
      () => {},
      () => {},
    );

    await vi.waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    const socket = MockWebSocket.instances.at(-1)!;
    const pending = listAgents();

    await vi.waitFor(() => {
      expect(socket.sent).toContainEqual(expect.objectContaining({ method: "agents.list" }));
    });

    unsubscribe();

    const request = socket.sent.find(
      (message) =>
        typeof message === "object" &&
        message !== null &&
        "method" in message &&
        message.method === "agents.list",
    ) as { id?: string };
    const agents = [{ id: "warden", status: "idle" }];
    socket.emitProtocol({ type: "response", id: request.id, result: { agents } });

    await expect(pending).resolves.toEqual(agents);
    expect(socket.readyState).toBe(MockWebSocket.OPEN);

    MockWebSocket.holdReplies = false;
    MockWebSocket.respond("agents.list", { agents: [{ id: "scout", status: "running" }] });

    await expect(listAgents()).resolves.toEqual([{ id: "scout", status: "running" }]);
    expect(MockWebSocket.instances.at(-1)).toBe(socket);
  });

});
