import { describe, expect, it } from "vitest";

import { createPilotStore } from "@/app/store/createPilotStore";
import {
  selectCodeViewerOpen,
  selectCodeViewerPath,
  selectCodeViewerReveal,
  selectCodeViewerTabs,
} from "@/app/store/selectors";
import type { Conversation } from "@/api";

function conversation(id: string, workingDir: string): Conversation {
  return {
    id,
    title: id,
    model: "claude-opus-4",
    provider_id: "anthropic",
    project_id: null,
    working_dir: workingDir,
    archived: false,
    messages: [],
  };
}

describe("code viewer open state (global, sticky)", () => {
  it("stays open when switching conversations", () => {
    const store = createPilotStore();
    const { setCodeViewerOpen } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    setCodeViewerOpen(true);
    expect(selectCodeViewerOpen(store.getState())).toBe(true);

    store.setState({
      selectedId: "conversation-b",
      conversation: conversation("conversation-b", "/work/proj-2"),
    });
    expect(selectCodeViewerOpen(store.getState())).toBe(true);
  });

  it("opens regardless of whether a conversation is selected", () => {
    const store = createPilotStore();
    store.getState().setCodeViewerOpen(true);
    expect(selectCodeViewerOpen(store.getState())).toBe(true);
  });
});

describe("code viewer tabs scoped to a working directory", () => {
  it("shares open files across agents in the same working directory", () => {
    const store = createPilotStore();
    const { openCodeViewer } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    openCodeViewer("src/a1.ts");
    openCodeViewer("src/a2.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a2.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a2.ts");

    store.setState({
      selectedId: "conversation-b",
      conversation: conversation("conversation-b", "/work/proj-1"),
    });
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a2.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a2.ts");
  });

  it("keeps open files when switching agents in the same project", () => {
    const store = createPilotStore();
    const { openCodeViewer } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    openCodeViewer("src/a1.ts");
    openCodeViewer("src/a2.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a2.ts"]);

    store.setState({
      selectedId: "conversation-b",
      conversation: conversation("conversation-b", "/work/proj-2"),
    });
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a2.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a2.ts");
  });

  it("opening an already-open file activates it without duplicating a tab", () => {
    const store = createPilotStore();
    const { openCodeViewer } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    openCodeViewer("src/a1.ts");
    openCodeViewer("src/a2.ts");
    openCodeViewer("src/a1.ts");

    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a2.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a1.ts");
  });

  it("closing the active tab falls back to a neighbouring tab", () => {
    const store = createPilotStore();
    const { openCodeViewer, closeCodeViewerTab } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    openCodeViewer("src/a1.ts");
    openCodeViewer("src/a2.ts");
    openCodeViewer("src/a3.ts");

    store.getState().setCodeViewerPath("src/a2.ts");
    closeCodeViewerTab("src/a2.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts", "src/a3.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a3.ts");

    closeCodeViewerTab("src/a3.ts");
    closeCodeViewerTab("src/a1.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual([]);
    expect(selectCodeViewerPath(store.getState())).toBeNull();
  });

  it("closing an inactive tab leaves the active file unchanged", () => {
    const store = createPilotStore();
    const { openCodeViewer, closeCodeViewerTab } = store.getState();

    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });
    openCodeViewer("src/a1.ts");
    openCodeViewer("src/a2.ts");
    expect(selectCodeViewerPath(store.getState())).toBe("src/a2.ts");

    closeCodeViewerTab("src/a1.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a2.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a2.ts");
  });

  it("opens a file before a conversation is selected", () => {
    const store = createPilotStore();
    store.getState().openCodeViewer("src/a1.ts");
    expect(selectCodeViewerTabs(store.getState())).toEqual(["src/a1.ts"]);
    expect(selectCodeViewerPath(store.getState())).toBe("src/a1.ts");
  });
});

describe("code viewer line reveal", () => {
  it("raises a reveal for the path and line when a line is requested", () => {
    const store = createPilotStore();
    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });

    store.getState().openCodeViewer("src/a.ts", 42);
    const reveal = selectCodeViewerReveal(store.getState());
    expect(reveal?.path).toBe("src/a.ts");
    expect(reveal?.line).toBe(42);
  });

  it("does not raise a reveal when only a file (no line) is opened", () => {
    const store = createPilotStore();
    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });

    store.getState().openCodeViewer("src/a.ts");
    expect(selectCodeViewerReveal(store.getState())).toBeNull();
  });

  it("bumps the nonce so a repeat request on the same line re-triggers", () => {
    const store = createPilotStore();
    store.setState({
      selectedId: "conversation-a",
      conversation: conversation("conversation-a", "/work/proj-1"),
    });

    store.getState().openCodeViewer("src/a.ts", 7);
    const first = selectCodeViewerReveal(store.getState())?.nonce ?? 0;
    store.getState().openCodeViewer("src/a.ts", 7);
    const second = selectCodeViewerReveal(store.getState())?.nonce ?? 0;
    expect(second).toBeGreaterThan(first);
  });
});
