import { createMemoryHistory } from "@tanstack/history";
import { RouterProvider } from "@tanstack/react-router";
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { createAppRouter } from "./router";
import { installWebSocket, MockWebSocket } from "./test-support/mock-web-socket";

const warden = {
  id: "warden",
  name: "Warden",
  status: "idle",
  model: "claude-opus-4",
  provider: "anthropic",
  archived: false,
  work_root: "/work/warden",
};

const scout = {
  id: "scout",
  name: "Scout",
  status: "idle",
  model: "claude-sonnet-4",
  provider: "anthropic",
  archived: false,
  work_root: "/work/scout",
};

const defaults = {
  provider: "anthropic",
  model: "claude-opus-4",
  effort: null,
  fast_mode: false,
  permission_mode: "approve",
  context_limit: null,
  compact_ratio: null,
};

const models = [
  { provider: "anthropic", model: "claude-opus-4" },
  { provider: "anthropic", model: "claude-sonnet-4" },
];

function stubCatalog() {
  MockWebSocket.respond("models.list", { models });
  MockWebSocket.respond("defaults.get", { defaults });
}

function stubFiles(
  files: Array<{ path: string; kind: "file" | "dir" }> = [],
  projectRoot = "/work",
) {
  MockWebSocket.respond("project.files", { files, project_root: projectRoot });
}

function conversationSnapshot(
  agentId: string,
  messages: Array<Record<string, unknown>> = [
    { role: "user", text: "What is Brood's one tool?", at: "2026-09-16T17:04:11.000Z" },
  ],
) {
  return {
    conversation: {
      agent_id: agentId,
      status: "idle",
      model: "claude-opus-4",
      provider: "anthropic",
      messages,
    },
  };
}

function stubConversation(agentId: string, messages?: Array<Record<string, unknown>>, copies = 3) {
  const snapshot = conversationSnapshot(agentId, messages);
  for (let index = 0; index < copies; index += 1) {
    MockWebSocket.respond("conversation.get", snapshot);
  }
}

function renderApp(path = "/") {
  const history = createMemoryHistory({ initialEntries: [path] });
  const router = createAppRouter(history);
  return { history, ...render(<RouterProvider router={router} />) };
}

function sentRequests() {
  return MockWebSocket.instances.flatMap((socket) => socket.sent) as Array<{
    type?: string;
    method?: string;
    params?: Record<string, unknown>;
  }>;
}

function openRowActions(name: string) {
  fireEvent.pointerDown(screen.getByRole("button", { name: `Actions for ${name}` }), {
    button: 0,
    ctrlKey: false,
  });
}

describe("agent-first socket workspace", () => {
  it.each([
    ["snapshot", "allow"],
    ["snapshot", "deny"],
    ["event", "allow"],
    ["event", "deny"],
  ] as const)(
    "resolves outside-workdir %s approval with %s without changing agent settings",
    async (delivery, decision) => {
      const request = {
        call_id: "scope-eval",
        tool: "elixir_repl",
        source: 'File.read("/external/notes.txt")',
        description: "Read external notes",
        reason: "outside_workdir",
      };
      MockWebSocket.respond("agents.list", {
        agents: [{ ...warden, permission_mode: "approve", allow_outside_workdir: false }],
      });
      stubCatalog();
      stubFiles();
      MockWebSocket.respond("conversation.get", {
        conversation: {
          agent_id: "warden",
          messages: [],
          in_flight: true,
          status: "busy",
          usage: [],
          total_usage: {},
          provider: "anthropic",
          model: "claude-opus-4",
          permission_mode: "approve",
          allow_outside_workdir: false,
          pending_manual_approvals: delivery === "snapshot" ? [request] : [],
        },
      });
      MockWebSocket.respond("conversation.manual_approval", { status: "ok" });
      renderApp("/agents/warden");
      await screen.findByRole("button", { name: "Permission review, current Approve for me" });
      if (delivery === "event") {
        MockWebSocket.instances.at(-1)!.emitProtocol({
          type: "event",
          event: "manual_approval.pending",
          agent_id: "warden",
          ...request,
        });
      }
      const card = await screen.findByRole("region", {
        name: "Outside working directory approval required",
      });
      expect(within(card).getByText(/only this evaluation/)).toBeInTheDocument();
      fireEvent.click(
        within(card).getByRole("button", { name: decision === "allow" ? "Allow once" : "Deny" }),
      );
      await waitFor(() =>
        expect(sentRequests()).toContainEqual(
          expect.objectContaining({
            method: "conversation.manual_approval",
            params: { agent_id: "warden", call_id: "scope-eval", decision },
          }),
        ),
      );
      MockWebSocket.instances.at(-1)!.emitProtocol({
        type: "event",
        event: "manual_approval.resolved",
        agent_id: "warden",
        call_id: "scope-eval",
        decision,
      });
      await waitFor(() =>
        expect(
          screen.queryByRole("region", { name: "Outside working directory approval required" }),
        ).not.toBeInTheDocument(),
      );
      expect(sentRequests().filter((request) => request.method === "agents.update")).toEqual([]);
      fireEvent.click(
        screen.getByRole("button", { name: "Permission review, current Approve for me" }),
      );
      expect(
        screen.getByRole("switch", { name: /Allow outside working directory/ }),
      ).not.toBeChecked();
    },
  );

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
  });

  it("lists agents from agents.list and loads the selected conversation via conversation.get", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden, scout] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");
    stubConversation("scout", [
      { role: "user", text: "Scout's turn", at: "2026-09-16T17:05:11.000Z" },
    ]);

    renderApp("/");

    expect(await screen.findByRole("link", { name: "Warden" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Scout" })).toBeInTheDocument();
    expect(await screen.findByText("What is Brood's one tool?")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("link", { name: "Scout" }));

    expect(await screen.findByText("Scout's turn")).toBeInTheDocument();
    expect(sentRequests()).toContainEqual(
      expect.objectContaining({
        type: "request",
        method: "conversation.get",
        params: expect.objectContaining({ agent_id: "scout" }),
      }),
    );
  });

  it("renders a projected conversation's messages and one Elixir tool card", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", [
      { role: "user", text: "Print hello from the user", at: "2026-09-16T17:04:11.000Z" },
      {
        role: "tool",
        call_id: "eval-1",
        code: 'IO.puts("hello")',
        description: "Print hello",
        status: "success",
        output: ":ok",
      },
      { role: "assistant", text: "Printed it.", at: "2026-09-16T17:04:12.000Z" },
    ]);

    renderApp("/agents/warden");

    expect(await screen.findByText("Print hello from the user")).toBeInTheDocument();
    expect(await screen.findByLabelText("Tool call Print hello")).toBeInTheDocument();
    expect(screen.getByLabelText("Command output")).toHaveTextContent(":ok");
    expect(screen.getByText("Printed it.")).toBeInTheDocument();
  });

  it("issues conversation.send for the selected agent and conversation.cancel on Stop", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");

    renderApp("/agents/warden");

    const composer = await screen.findByRole("textbox", { name: "Message Brood" });
    await waitFor(() => expect(composer).toBeEnabled());
    fireEvent.change(composer, { target: { value: "Continue the work" } });
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.send",
          params: expect.objectContaining({ agent_id: "warden", text: "Continue the work" }),
        }),
      );
    });

    fireEvent.click(await screen.findByRole("button", { name: "Stop response" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.cancel",
          params: expect.objectContaining({ agent_id: "warden" }),
        }),
      );
    });
  });

  it("updates sidebar rows from agents.updated without remounting the workspace", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    MockWebSocket.respond("agents.list", { agents: [warden, scout] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");

    renderApp("/agents/warden");

    expect(await screen.findByText("What is Brood's one tool?")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Warden" })).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Scout" })).not.toBeInTheDocument();

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    const getsBefore = sentRequests().filter((message) => message.method === "conversation.get");
    MockWebSocket.instances.at(-1)!.emitProtocol({ type: "event", event: "agents.updated" });

    expect(await screen.findByRole("link", { name: "Scout" })).toBeInTheDocument();
    expect(screen.getByText("What is Brood's one tool?")).toBeInTheDocument();
    expect(sentRequests().filter((message) => message.method === "conversation.get")).toEqual(
      getsBefore,
    );
  });

  it("issues defaults.update when Settings changes the default model", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");
    MockWebSocket.respond("models.list", { models });
    MockWebSocket.respond("defaults.get", { defaults });
    MockWebSocket.respond("auth.status", {
      auth: { providers: [{ provider: "anthropic", configured: true }], configured: true },
    });
    MockWebSocket.respond("mcp.list", { servers: [], status: [] });
    MockWebSocket.respond("defaults.update", {
      defaults: { ...defaults, model: "claude-sonnet-4" },
    });

    renderApp("/agents/warden");

    fireEvent.click(await screen.findByRole("button", { name: "Settings" }));
    fireEvent.click(screen.getByRole("button", { name: /Conversation defaults/ }));
    fireEvent.click(await screen.findByRole("button", { name: /Choose model, current/ }));

    const picker = await screen.findByRole("dialog", { name: /Choose (default )?model/ });
    fireEvent.click(within(picker).getByRole("button", { name: "claude-sonnet-4" }));
    fireEvent.click(screen.getByRole("button", { name: "Save conversation defaults" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "defaults.update",
          params: expect.objectContaining({
            provider: "anthropic",
            model: "claude-sonnet-4",
          }),
        }),
      );
    });
  });

  it("lists project files and opens one via project.file.read", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles([{ path: "lib/brood.ex", kind: "file" }]);
    stubConversation("warden");
    MockWebSocket.respond("project.file.read", {
      file: { path: "lib/brood.ex", content: "defmodule Brood do\nend", bytes: 24 },
    });

    renderApp("/agents/warden");

    fireEvent.click(await screen.findByRole("button", { name: "Open code viewer" }));
    fireEvent.click(await screen.findByText("lib"));
    fireEvent.click(await screen.findByText("brood.ex"));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "project.file.read",
          params: expect.objectContaining({ path: "lib/brood.ex" }),
        }),
      );
    });
    expect(await screen.findByText("lib/brood.ex")).toBeInTheDocument();
  });
});

const twoTurnMessages = [
  { role: "user", text: "First prompt", at: "2026-09-16T17:04:11.000Z" },
  { role: "assistant", text: "First reply", at: "2026-09-16T17:04:12.000Z" },
  { role: "user", text: "Second prompt", at: "2026-09-16T17:04:13.000Z" },
  { role: "assistant", text: "Second reply", at: "2026-09-16T17:04:14.000Z" },
];

describe("regenerate via conversation.fork", () => {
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
  });

  it("opens the regenerate dialog from the second assistant message", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", twoTurnMessages);

    renderApp("/agents/warden");

    expect(await screen.findByText("Second reply")).toBeInTheDocument();
    const regenerateButtons = screen.getAllByRole("button", { name: "Regenerate response" });
    expect(regenerateButtons).toHaveLength(2);
    fireEvent.click(regenerateButtons[1]!);

    expect(
      await screen.findByRole("dialog", { name: "Rewind to this message" }),
    ).toBeInTheDocument();
  });

  it("confirms by forking through the preceding user message and selecting the returned agent", async () => {
    const forked = {
      id: "fork-through-2",
      name: "Fork 2",
      status: "idle",
      model: "claude-opus-4",
      provider: "anthropic",
      archived: false,
      work_root: "/work/warden",
    };
    MockWebSocket.respond("agents.list", { agents: [warden] });
    MockWebSocket.respond("agents.list", { agents: [warden, forked] });
    MockWebSocket.respond("agents.list", { agents: [warden, forked] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", twoTurnMessages);
    stubConversation("fork-through-2", twoTurnMessages.slice(0, 3));
    MockWebSocket.respond("conversation.fork", (params?: Record<string, unknown>) => ({
      agent: {
        id: `fork-through-${params?.through}`,
        name: `Fork ${params?.through}`,
        status: "idle",
        model: "claude-opus-4",
        provider: "anthropic",
        archived: false,
        work_root: "/work/warden",
      },
      conversation: {
        agent_id: `fork-through-${params?.through}`,
        status: "idle",
        model: "claude-opus-4",
        provider: "anthropic",
        messages: twoTurnMessages.slice(0, Number(params?.through) + 1),
      },
    }));

    const { history } = renderApp("/agents/warden");

    expect(await screen.findByText("Second reply")).toBeInTheDocument();
    fireEvent.click(screen.getAllByRole("button", { name: "Regenerate response" })[1]!);
    fireEvent.click(await screen.findByRole("button", { name: /^Regenerate$/ }));

    await waitFor(() => {
      expect(history.location.pathname).toBe("/agents/fork-through-2");
    });
    expect(await screen.findByRole("link", { name: "Fork 2" })).toBeInTheDocument();
    expect(await screen.findByText("Second prompt")).toBeInTheDocument();
    expect(screen.queryByText("Second reply")).not.toBeInTheDocument();
    expect(sentRequests()).toContainEqual(
      expect.objectContaining({
        type: "request",
        method: "conversation.fork",
        params: { agent_id: "warden", through: 2 },
      }),
    );
  });

  it("closes the dialog on cancel without issuing a request", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", twoTurnMessages);

    renderApp("/agents/warden");

    expect(await screen.findByText("Second reply")).toBeInTheDocument();
    fireEvent.click(screen.getAllByRole("button", { name: "Regenerate response" })[0]!);
    expect(
      await screen.findByRole("dialog", { name: "Rewind to this message" }),
    ).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));

    await waitFor(() => {
      expect(
        screen.queryByRole("dialog", { name: "Rewind to this message" }),
      ).not.toBeInTheDocument();
    });
    expect(sentRequests().some((message) => message.method === "conversation.fork")).toBe(false);
  });

  it("does not offer regenerate on the last user message", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", [
      { role: "user", text: "Only the prompt", at: "2026-09-16T17:04:11.000Z" },
      { role: "assistant", text: "A reply", at: "2026-09-16T17:04:12.000Z" },
      { role: "user", text: "Follow-up with no reply yet", at: "2026-09-16T17:04:13.000Z" },
    ]);

    const { container } = renderApp("/agents/warden");
    expect(await screen.findByText("Follow-up with no reply yet")).toBeInTheDocument();

    const lastUser = container.querySelectorAll('[data-message-role="user"]')[1];
    expect(lastUser).not.toBeNull();
    expect(
      within(lastUser as HTMLElement).queryByRole("button", { name: "Regenerate response" }),
    ).toBeNull();
    expect(screen.getAllByRole("button", { name: "Regenerate response" })).toHaveLength(1);
  });

  it("does not offer regenerate on an assistant message that lacks a preceding user message", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden", [
      { role: "assistant", text: "Orphan assistant turn", at: "2026-09-16T17:04:12.000Z" },
    ]);

    renderApp("/agents/warden");
    expect(await screen.findByText("Orphan assistant turn")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Regenerate response" })).not.toBeInTheDocument();
  });
});

describe("sidebar pin toggle", () => {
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
  });

  it("issues agents.update pinned true when Pin is clicked on an unpinned row", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");
    MockWebSocket.respond("agents.update", { agent: { ...warden, pinned: true } });

    renderApp("/agents/warden");

    expect(await screen.findByRole("link", { name: "Warden" })).toBeInTheDocument();
    openRowActions("Warden");
    fireEvent.click(await screen.findByRole("menuitem", { name: "Pin" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "agents.update",
          params: { agent_id: "warden", pinned: true },
        }),
      );
    });
  });

  it("issues agents.update pinned false when Unpin is clicked on a pinned row", async () => {
    MockWebSocket.respond("agents.list", { agents: [{ ...warden, pinned: true }] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");
    MockWebSocket.respond("agents.update", { agent: { ...warden, pinned: false } });

    renderApp("/agents/warden");

    expect(await screen.findByRole("link", { name: "Warden" })).toBeInTheDocument();
    openRowActions("Warden");
    fireEvent.click(await screen.findByRole("menuitem", { name: "Unpin" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "agents.update",
          params: { agent_id: "warden", pinned: false },
        }),
      );
    });
  });

  it("flips the row pin action from an agents.updated push without remounting", async () => {
    MockWebSocket.respond("agents.list", { agents: [warden, scout] });
    MockWebSocket.respond("agents.list", { agents: [warden, { ...scout, pinned: true }] });
    stubCatalog();
    stubFiles();
    stubConversation("warden");

    renderApp("/agents/warden");

    expect(await screen.findByText("What is Brood's one tool?")).toBeInTheDocument();
    openRowActions("Scout");
    expect(await screen.findByRole("menuitem", { name: "Pin" })).toBeVisible();

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    const getsBefore = sentRequests().filter((message) => message.method === "conversation.get");
    MockWebSocket.instances.at(-1)!.emitProtocol({
      type: "event",
      event: "agents.updated",
      pinned: true,
    });

    await waitFor(() => {
      if (!screen.queryByRole("menuitem", { name: "Unpin" })) {
        openRowActions("Scout");
      }
      expect(screen.getByRole("menuitem", { name: "Unpin" })).toBeVisible();
    });
    expect(screen.queryByRole("menuitem", { name: "Pin" })).not.toBeInTheDocument();
    expect(screen.getByText("What is Brood's one tool?")).toBeInTheDocument();
    expect(sentRequests().filter((message) => message.method === "conversation.get")).toEqual(
      getsBefore,
    );
  });
});

describe("queued message edits", () => {
  function queuedSnapshot() {
    return {
      conversation: {
        agent_id: "warden",
        status: "running",
        model: "claude-opus-4",
        provider: "anthropic",
        messages: [{ role: "user", text: "Keep going", at: "2026-09-16T17:04:11.000Z" }],
        queued_messages: [
          { id: "id-a", role: "user", text: "alpha" },
          { id: "id-b", role: "user", text: "beta" },
          { id: "id-c", role: "user", text: "gamma" },
        ],
      },
    };
  }

  function dataTransfer() {
    const store: Record<string, string> = {};
    return {
      setData: (key: string, value: string) => {
        store[key] = value;
      },
      getData: (key: string) => store[key] ?? "",
      effectAllowed: "move",
      dropEffect: "move",
    };
  }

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
  });

  async function renderQueuedWorkspace() {
    MockWebSocket.respond("agents.list", { agents: [{ ...warden, status: "running" }] });
    stubCatalog();
    stubFiles();
    const snapshot = queuedSnapshot();
    for (let index = 0; index < 3; index += 1) {
      MockWebSocket.respond("conversation.get", snapshot);
    }

    renderApp("/agents/warden");
    expect(await screen.findByText("beta")).toBeInTheDocument();
  }

  it("emits conversation.queue.reorder when row B is dropped at the top", async () => {
    await renderQueuedWorkspace();

    const transfer = dataTransfer();
    const source = screen.getByText("beta").closest("li");
    const target = screen.getByText("alpha").closest("li");
    if (!source || !target) throw new Error("queue rows missing");

    fireEvent.dragStart(source, { dataTransfer: transfer });
    fireEvent.dragOver(target, { dataTransfer: transfer });
    fireEvent.drop(target, { dataTransfer: transfer });

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.queue.reorder",
          params: { agent_id: "warden", order: ["id-b", "id-a", "id-c"] },
        }),
      );
    });
  });

  it("emits conversation.queue.remove with B's id", async () => {
    await renderQueuedWorkspace();

    fireEvent.click(screen.getByRole("button", { name: "Remove queued message 2" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.queue.remove",
          params: { agent_id: "warden", id: "id-b" },
        }),
      );
    });
  });

  it("emits conversation.queue.send_now with B's id", async () => {
    await renderQueuedWorkspace();

    fireEvent.click(screen.getByRole("button", { name: "Send queued message 2 now" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.queue.send_now",
          params: { agent_id: "warden", id: "id-b" },
        }),
      );
    });
  });

  it("rerenders queued rows from an inbox.drained payload in the new order", async () => {
    await renderQueuedWorkspace();
    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    MockWebSocket.instances.at(-1)!.emitProtocol({
      type: "event",
      event: "inbox.drained",
      agent_id: "warden",
      queued_messages: [
        { id: "id-b", role: "user", text: "beta" },
        { id: "id-a", role: "user", text: "alpha" },
      ],
    });

    await waitFor(() => {
      const list = screen.getByLabelText("2 queued messages");
      expect(Array.from(list.querySelectorAll("li p")).map((node) => node.textContent)).toEqual([
        "beta",
        "alpha",
      ]);
    });
  });
});
