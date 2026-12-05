import { createMemoryHistory } from "@tanstack/history";
import {
  createRootRoute,
  createRoute,
  createRouter,
  Outlet,
  RouterProvider,
} from "@tanstack/react-router";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { ConversationSidebar } from "@/app/ConversationSidebar";
import type { BackgroundJob, MessageHit } from "@/gateway";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

function job(id: string, label: string, agentId = "warden"): BackgroundJob {
  const now = "2026-09-16T20:00:00.000Z";
  return {
    id,
    agent_id: agentId,
    label,
    status: "running",
    started_at: now,
    updated_at: now,
    finished_at: null,
    result: null,
    error: null,
    os_pid: null,
  };
}

function sentRequests() {
  return MockWebSocket.instances.flatMap((socket) => socket.sent) as Array<{
    type?: string;
    method?: string;
    params?: Record<string, unknown>;
  }>;
}

function renderSidebar() {
  render(
    <ConversationSidebar
      open
      collapsed={false}
      width={280}
      onResize={() => {}}
      conversations={[]}
      assistantReadState={{}}
      assistantReadStateInitialized
      selectedId={null}
      inFlight={false}
      creating={false}
      onClose={() => {}}
      onCollapse={() => {}}
      onNewSession={() => {}}
      onOpenSettings={() => {}}
      onRename={() => {}}
      onDelete={() => {}}
      onArchive={() => {}}
      onPin={() => {}}
    />,
  );
}

describe("conversation sidebar running processes", () => {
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

  it("lists two running jobs returned by processes.list", async () => {
    MockWebSocket.respond("processes.list", {
      jobs: [job("job-a", "mix test"), job("job-b", "eval suite")],
    });

    renderSidebar();

    expect(await screen.findByText("mix test")).toBeInTheDocument();
    expect(screen.getByText("eval suite")).toBeInTheDocument();
    expect(sentRequests()).toContainEqual(
      expect.objectContaining({ type: "request", method: "processes.list" }),
    );
  });

  it("stops a job with processes.stop using the job's agent and id", async () => {
    MockWebSocket.respond("processes.list", {
      jobs: [job("job-a", "mix test", "warden")],
    });
    MockWebSocket.respond("processes.stop", "ok");

    renderSidebar();

    fireEvent.click(await screen.findByRole("button", { name: "Stop mix test" }));

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "processes.stop",
          params: { agent_id: "warden", job_id: "job-a" },
        }),
      );
    });
    expect(screen.queryByText("mix test")).not.toBeInTheDocument();
  });

  it("reloads the process list when agents.updated arrives", async () => {
    MockWebSocket.respond("processes.list", {
      jobs: [job("job-a", "mix test")],
    });
    MockWebSocket.respond("processes.list", {
      jobs: [job("job-a", "mix test"), job("job-b", "eval suite")],
    });

    renderSidebar();

    expect(await screen.findByText("mix test")).toBeInTheDocument();
    expect(screen.queryByText("eval suite")).not.toBeInTheDocument();

    await waitFor(() => {
      expect(MockWebSocket.instances.at(-1)?.readyState).toBe(MockWebSocket.OPEN);
    });

    MockWebSocket.instances.at(-1)!.emitProtocol({
      type: "event",
      event: "agents.updated",
    });

    expect(await screen.findByText("eval suite")).toBeInTheDocument();
    expect(sentRequests().filter((request) => request.method === "processes.list")).toHaveLength(2);
  });
});

const searchHits: MessageHit[] = [
  {
    agent_id: "alpha",
    message_index: 1,
    role: "assistant",
    title: "Alpha",
    snippet: "foo bar",
  },
  {
    agent_id: "beta",
    message_index: 0,
    role: "user",
    title: "Beta",
    snippet: "Foo Baz",
  },
];

function SearchSidebarHarness() {
  return (
    <>
      <ConversationSidebar
        open
        collapsed={false}
        width={280}
        onResize={() => {}}
        conversations={[]}
        assistantReadState={{}}
        assistantReadStateInitialized
        selectedId={null}
        inFlight={false}
        creating={false}
        onClose={() => {}}
        onCollapse={() => {}}
        onNewSession={() => {}}
        onOpenSettings={() => {}}
        onRename={() => {}}
        onDelete={() => {}}
        onArchive={() => {}}
        onPin={() => {}}
      />
      <Outlet />
    </>
  );
}

const searchRootRoute = createRootRoute({ component: SearchSidebarHarness });
const searchIndexRoute = createRoute({ getParentRoute: () => searchRootRoute, path: "/" });
const searchAgentRoute = createRoute({
  getParentRoute: () => searchRootRoute,
  path: "/agents/$agentId",
});
const searchRouteTree = searchRootRoute.addChildren([searchIndexRoute, searchAgentRoute]);

function renderSearchSidebar() {
  const history = createMemoryHistory({ initialEntries: ["/"] });
  const router = createRouter({ routeTree: searchRouteTree, history });
  return { history, ...render(<RouterProvider router={router} />) };
}

describe("conversation sidebar message search", () => {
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

  it("issues conversation.search after the debounce when typing a query", async () => {
    MockWebSocket.respond("conversation.search", { results: searchHits });
    renderSearchSidebar();

    const input = await screen.findByRole("searchbox", { name: "Search messages" });
    fireEvent.change(input, { target: { value: "foo" } });

    expect(sentRequests().filter((request) => request.method === "conversation.search")).toHaveLength(
      0,
    );

    await waitFor(() => {
      expect(sentRequests()).toContainEqual(
        expect.objectContaining({
          type: "request",
          method: "conversation.search",
          params: expect.objectContaining({ query: "foo" }),
        }),
      );
    });
  });

  it("renders returned hits and navigates to the agent on click", async () => {
    MockWebSocket.respond("conversation.search", { results: searchHits });
    const { history } = renderSearchSidebar();

    fireEvent.change(await screen.findByRole("searchbox", { name: "Search messages" }), {
      target: { value: "foo" },
    });

    const results = await screen.findByRole("list", { name: "Search results" });
    expect(results.querySelectorAll("li")).toHaveLength(2);

    fireEvent.click(screen.getByRole("link", { name: /Alpha/ }));
    expect(history.location.pathname).toBe("/agents/alpha");
  });

  it("hides results when the query is cleared and does not search again", async () => {
    MockWebSocket.respond("conversation.search", { results: searchHits });
    renderSearchSidebar();

    const input = await screen.findByRole("searchbox", { name: "Search messages" });
    fireEvent.change(input, { target: { value: "foo" } });
    expect(await screen.findByRole("list", { name: "Search results" })).toBeInTheDocument();

    fireEvent.change(input, { target: { value: "" } });

    await waitFor(() => {
      expect(screen.queryByRole("list", { name: "Search results" })).not.toBeInTheDocument();
    });
    expect(sentRequests().filter((request) => request.method === "conversation.search")).toHaveLength(
      1,
    );
  });
});
