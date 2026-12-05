import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { SettingsDialog } from "@/SettingsDialog";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

const defaults = {
  provider: "anthropic",
  model: "claude-opus-4",
  effort: null,
  fast_mode: false,
  permission_mode: "approve" as const,
  context_limit: null,
  compact_ratio: null,
};

function stubSettings(
  auth: { providers: unknown[]; configured: boolean },
  mcp: { servers: unknown[]; status: unknown[] } = { servers: [], status: [] },
) {
  MockWebSocket.respond("models.list", { models: [] });
  MockWebSocket.respond("defaults.get", { defaults });
  MockWebSocket.respond("auth.status", { auth });
  MockWebSocket.respond("mcp.list", mcp);
}

function sentRequests() {
  return MockWebSocket.instances.flatMap((socket) => socket.sent) as Array<{
    type?: string;
    method?: string;
    params?: Record<string, unknown>;
  }>;
}

async function openProviders() {
  render(<SettingsDialog open onClose={() => {}} />);
  fireEvent.click(await screen.findByRole("button", { name: /Providers/ }));
}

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

describe("SettingsDialog provider credentials", () => {
  it("sets a key then re-reads status as configured", async () => {
    stubSettings({
      providers: [{ provider: "anthropic", configured: false }],
      configured: false,
    });
    MockWebSocket.respond("auth.set", {
      auth: { providers: [{ provider: "anthropic", configured: true }], configured: true },
      provider: "anthropic",
    });
    MockWebSocket.respond("auth.status", {
      auth: { providers: [{ provider: "anthropic", configured: true }], configured: true },
    });

    await openProviders();
    const row = await screen.findByText("anthropic");
    const item = row.closest("li");
    expect(item).not.toBeNull();
    expect(within(item!).getByText("Not configured")).toBeTruthy();

    fireEvent.change(within(item!).getByLabelText("Set anthropic key"), {
      target: { value: "sk-test" },
    });
    fireEvent.click(within(item!).getByRole("button", { name: "Save" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "auth.set",
          params: { provider: "anthropic", key: "sk-test" },
        }),
      );
    });
    await waitFor(() => {
      expect(sentRequests().filter((message) => message.method === "auth.status")).toHaveLength(2);
    });
    expect(within(item!).getByText("Configured")).toBeTruthy();
  });

  it("removes a key then re-reads status", async () => {
    stubSettings({
      providers: [{ provider: "anthropic", configured: true }],
      configured: true,
    });
    MockWebSocket.respond("auth.delete", {
      auth: { providers: [{ provider: "anthropic", configured: false }], configured: false },
      provider: "anthropic",
    });
    MockWebSocket.respond("auth.status", {
      auth: { providers: [{ provider: "anthropic", configured: false }], configured: false },
    });

    await openProviders();
    const item = (await screen.findByText("anthropic")).closest("li");
    expect(item).not.toBeNull();

    fireEvent.click(within(item!).getByRole("button", { name: "Remove" }));
    fireEvent.click(within(item!).getByRole("button", { name: "Remove" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "auth.delete",
          params: { provider: "anthropic" },
        }),
      );
    });
    await waitFor(() => {
      expect(sentRequests().filter((message) => message.method === "auth.status")).toHaveLength(2);
    });
    expect(within(item!).getByText("Not configured")).toBeTruthy();
  });

  it("imports a pasted local-tool login", async () => {
    stubSettings({
      providers: [{ provider: "codex", configured: false, importable: true }],
      configured: false,
    });
    MockWebSocket.respond("auth.import", {
      auth: {
        providers: [{ provider: "codex", configured: true, importable: true }],
        configured: true,
      },
      provider: "codex",
    });
    MockWebSocket.respond("auth.status", {
      auth: {
        providers: [{ provider: "codex", configured: true, importable: true }],
        configured: true,
      },
    });

    await openProviders();
    const item = (await screen.findByText("codex")).closest("li");
    expect(item).not.toBeNull();

    fireEvent.change(within(item!).getByLabelText("Import codex login"), {
      target: { value: '{"tokens":{"access":"abc"}}' },
    });
    fireEvent.click(within(item!).getByRole("button", { name: "Import from local tool" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "auth.import",
          params: { provider: "codex", contents: '{"tokens":{"access":"abc"}}' },
        }),
      );
    });
    await waitFor(() => {
      expect(sentRequests().filter((message) => message.method === "auth.status")).toHaveLength(2);
    });
  });

  it("surfaces a failed set on the row without re-reading status", async () => {
    stubSettings({
      providers: [{ provider: "anthropic", configured: false }],
      configured: false,
    });
    MockWebSocket.respond("auth.set", { error: "the API key cannot be empty" });

    await openProviders();
    const item = (await screen.findByText("anthropic")).closest("li");
    expect(item).not.toBeNull();

    fireEvent.change(within(item!).getByLabelText("Set anthropic key"), {
      target: { value: "   " },
    });
    fireEvent.click(within(item!).getByRole("button", { name: "Save" }));

    expect(await within(item!).findByRole("alert")).toHaveTextContent(
      "the API key cannot be empty",
    );
    expect(sentRequests()).toContainEqual(
      expect.objectContaining({
        type: "request",
        method: "auth.set",
        params: { provider: "anthropic", key: "   " },
      }),
    );
    expect(sentRequests().filter((message) => message.method === "auth.status")).toHaveLength(1);
  });
});

const echoServer = {
  id: "echo",
  command: "echo",
  args: ["hello"],
  cwd: null,
  timeout_seconds: 30,
  status: "ready",
  tool_count: 1,
  error: null,
  env_keys: [],
};

const echoStatus = { id: "echo", status: "ready", tool_count: 1, error: null };
const emptyAuth = { providers: [], configured: false };

async function openMcp() {
  render(<SettingsDialog open onClose={() => {}} />);
  fireEvent.click(await screen.findByRole("button", { name: /Local MCP servers/ }));
}

describe("SettingsDialog MCP servers", () => {
  it("opens settings with mcp.list and renders the returned servers", async () => {
    stubSettings(emptyAuth, { servers: [echoServer], status: [echoStatus] });

    render(<SettingsDialog open onClose={() => {}} />);

    expect(await screen.findByText("echo")).toBeTruthy();
    expect(screen.getByText("echo hello")).toBeTruthy();
    expect(screen.getByText("ready")).toBeTruthy();
    expect(sentRequests()).toContainEqual(
      expect.objectContaining({ type: "request", method: "mcp.list" }),
    );
  });

  it("submits the add form as mcp.set then re-reads the list", async () => {
    stubSettings(emptyAuth);
    MockWebSocket.respond("mcp.set", { servers: [echoServer], status: [echoStatus] });
    MockWebSocket.respond("mcp.list", { servers: [echoServer], status: [echoStatus] });

    await openMcp();
    fireEvent.click(await screen.findByRole("button", { name: "Add server" }));
    fireEvent.change(screen.getByLabelText("MCP server id"), { target: { value: "echo" } });
    fireEvent.change(screen.getByLabelText("Command"), { target: { value: "echo" } });
    fireEvent.change(screen.getByLabelText("Arguments"), { target: { value: "-n hello" } });
    fireEvent.change(screen.getByLabelText("Environment"), { target: { value: "FOO=bar" } });
    fireEvent.change(screen.getByLabelText("Timeout seconds"), { target: { value: "15" } });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "mcp.set",
          params: {
            id: "echo",
            config: {
              command: "echo",
              args: ["-n", "hello"],
              env: { FOO: "bar" },
              timeout_seconds: 15,
            },
          },
        }),
      );
    });
    await waitFor(() => {
      expect(sentRequests().filter((message) => message.method === "mcp.list")).toHaveLength(2);
    });
    expect(screen.getByText("echo hello")).toBeTruthy();
  });

  it("removes a server with mcp.delete after confirm then re-reads the list", async () => {
    stubSettings(emptyAuth, { servers: [echoServer], status: [echoStatus] });
    MockWebSocket.respond("mcp.delete", { servers: [], status: [] });
    MockWebSocket.respond("mcp.list", { servers: [], status: [] });

    await openMcp();
    const item = (await screen.findByText("echo")).closest("li");
    expect(item).not.toBeNull();

    fireEvent.click(within(item!).getByRole("button", { name: "Remove" }));
    fireEvent.click(within(item!).getByRole("button", { name: "Remove" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "mcp.delete",
          params: { id: "echo" },
        }),
      );
    });
    await waitFor(() => {
      expect(sentRequests().filter((message) => message.method === "mcp.list")).toHaveLength(2);
    });
    expect(screen.queryByText("echo hello")).toBeNull();
  });
});
