import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ActivityBlock, toDisplayItems } from "@/ActivityBlock";
import type { DiffFile, DiffHunk, TimelineItem } from "@/api";
import { installWebSocket, MockWebSocket } from "@/test-support/mock-web-socket";

function toolCall(
  id: string,
  code: string,
  extras: Partial<Extract<TimelineItem, { type: "tool_call" }>> = {},
): TimelineItem {
  return { type: "tool_call", id, code, ...extras };
}

function toolResult(
  id: string,
  overrides: Partial<Extract<TimelineItem, { type: "tool_result" }>> = {},
): TimelineItem {
  return {
    type: "tool_result",
    tool_call_id: id,
    text: "",
    text_bytes: 0,
    is_error: false,
    ...overrides,
  };
}

function renderToolItems(items: TimelineItem[]) {
  const display = toDisplayItems(items);
  expect(display).toHaveLength(1);
  return render(<ActivityBlock item={display[0]!} />);
}

function diffFile(path: string, lines: DiffHunk["lines"], startLine = 1): DiffFile {
  return {
    path,
    status: "modified",
    added: lines.filter((line) => line.kind === "added").length,
    removed: lines.filter((line) => line.kind === "removed").length,
    hunks: [{ start_line: startLine, truncated: false, lines }],
    truncated: false,
  };
}

function diffOf(lineCount: number): DiffHunk {
  return {
    start_line: 1,
    truncated: false,
    lines: Array.from({ length: lineCount }, (_, index) => ({
      kind: "added" as const,
      text: `line ${index + 1}`,
    })),
  };
}

function cardWithHunk(hunk: DiffHunk, path = "big.ex") {
  return {
    type: "tool_card" as const,
    running: false,
    call: {
      type: "tool_call" as const,
      id: "call",
      code: ":ok",
      text: null,
      isError: false,
      diffs: [
        {
          path,
          status: "modified",
          added: hunk.lines.length,
          removed: 0,
          hunks: [hunk],
          truncated: false,
        },
      ],
    },
  };
}

describe("tool cards", () => {
  it("renders one card with the Elixir code and the result output", () => {
    renderToolItems([
      toolCall("c1", 'IO.puts("hello")', { description: "Print hello" }),
      toolResult("c1", { text: ":ok", text_bytes: 3 }),
    ]);

    const card = screen.getByLabelText("Tool call Print hello");
    expect(card).toHaveTextContent('IO.puts("hello")');
    expect(screen.getByRole("heading", { name: "Print hello" })).toBeInTheDocument();
    expect(screen.getByLabelText("Command output")).toHaveTextContent(":ok");
  });

  it("renders the failure treatment when the result is an error", () => {
    renderToolItems([
      toolCall("c1", 'raise "boom"', { description: "Boom" }),
      toolResult("c1", { text: "** (RuntimeError) boom", text_bytes: 24, is_error: true }),
    ]);

    expect(screen.getByLabelText("Tool call Boom failed")).toBeInTheDocument();
    expect(screen.getByLabelText("Command output")).toHaveTextContent("** (RuntimeError) boom");
  });

  it("renders diffs for each file on the result", () => {
    renderToolItems([
      toolCall("c1", 'File.write!("a.ex", "alpha")'),
      toolResult("c1", {
        diffs: [
          diffFile("a.ex", [{ kind: "added", text: "alpha-file" }]),
          diffFile("b.ex", [{ kind: "added", text: "beta-file" }]),
        ],
      }),
    ]);

    expect(screen.getByText("alpha-file")).toBeInTheDocument();
    expect(screen.getByText("beta-file")).toBeInTheDocument();
  });

  it("renders the running treatment when no result has arrived", () => {
    renderToolItems([toolCall("c1", ":timer.sleep(1)")]);

    const card = screen.getByLabelText("Tool call running");
    expect(card).toHaveClass("animate-pulse");
    expect(card).toHaveTextContent(":timer.sleep(1)");
    expect(screen.queryByLabelText("Command output")).not.toBeInTheDocument();
  });
});

describe("DiffBlock collapsing", () => {
  it("renders a short diff in full with no expand control", () => {
    render(<ActivityBlock item={cardWithHunk(diffOf(5))} />);

    expect(screen.getByText("line 1")).toBeInTheDocument();
    expect(screen.getByText("line 5")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /more lines/i })).not.toBeInTheDocument();
  });

  it("collapses a long diff to a preview and expands it on demand", () => {
    render(<ActivityBlock item={cardWithHunk(diffOf(40))} />);

    expect(screen.getByText("line 1")).toBeInTheDocument();
    expect(screen.queryByText("line 40")).not.toBeInTheDocument();

    const expand = screen.getByRole("button", { name: /show 28 more lines/i });
    fireEvent.click(expand);

    expect(screen.getByText("line 40")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /collapse diff/i })).toBeInTheDocument();
  });
});

describe("diff syntax highlighting", () => {
  function cardWith(path: string, lines: DiffHunk["lines"]) {
    return cardWithHunk({ start_line: 1, truncated: false, lines }, path);
  }

  it("colors diff tokens for a known language", async () => {
    const { container } = render(
      <ActivityBlock item={cardWith("a.ts", [{ kind: "added", text: "const answer = 42;" }])} />,
    );

    await waitFor(() => {
      const tokens = container.querySelectorAll(".diff-token");
      expect(tokens.length).toBeGreaterThan(0);
    });

    const keyword = Array.from(container.querySelectorAll<HTMLElement>(".diff-token")).find(
      (span) => span.textContent === "const",
    );
    expect(keyword).toBeDefined();
    expect(keyword?.style.getPropertyValue("--shiki-light")).toMatch(/^#/);
    expect(keyword?.style.getPropertyValue("--shiki-dark")).toMatch(/^#/);

    expect(container.querySelector(".diff-text")?.textContent).toBe("const answer = 42;");
  });

  it("falls back to plain text for an unknown language", async () => {
    const { container } = render(
      <ActivityBlock
        item={cardWith("mystery.zzz", [{ kind: "added", text: "const answer = 42;" }])}
      />,
    );

    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(container.querySelectorAll(".diff-token")).toHaveLength(0);
    expect(container.querySelector(".diff-text")?.textContent).toBe("const answer = 42;");
  });
});

describe("clicking a diff line", () => {
  function cardWith(
    path: string,
    lines: DiffHunk["lines"],
    startLine = 1,
  ): Parameters<typeof ActivityBlock>[0]["item"] {
    return cardWithHunk({ start_line: startLine, truncated: false, lines }, path);
  }

  it("opens the file at an added line's new-file number", () => {
    const onOpenFile = vi.fn();
    render(
      <ActivityBlock
        item={cardWith(
          "lib/a.ex",
          [
            { kind: "context", text: "line 10" },
            { kind: "added", text: "line 11 added" },
          ],
          10,
        )}
        onOpenFile={onOpenFile}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Open lib/a.ex at line 11" }));
    expect(onOpenFile).toHaveBeenCalledWith("lib/a.ex", 11);
  });

  it("targets the position a removed line occupied in the new file", () => {
    const onOpenFile = vi.fn();
    render(
      <ActivityBlock
        item={cardWith(
          "lib/a.ex",
          [
            { kind: "context", text: "line 5" },
            { kind: "removed", text: "gone" },
          ],
          5,
        )}
        onOpenFile={onOpenFile}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Open lib/a.ex at line 6" }));
    expect(onOpenFile).toHaveBeenCalledWith("lib/a.ex", 6);
  });

  it("does not make diff lines clickable without a handler", () => {
    render(<ActivityBlock item={cardWith("lib/a.ex", [{ kind: "added", text: "x" }])} />);

    expect(screen.queryByRole("button", { name: /Open lib\/a\.ex/ })).not.toBeInTheDocument();
  });
});

const pngData =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";

function imageAttachment(sha256: string) {
  return {
    path: `/tmp/attachments/warden/${sha256}.png`,
    media_type: "image/png",
    sha256,
  };
}

function toolItemsWithAttachment(sha256: string): TimelineItem[] {
  return [
    toolCall("c-img", "Brood.show_image(path)"),
    toolResult("c-img", { text: ":ok", text_bytes: 3, attachments: [imageAttachment(sha256)] }),
  ];
}

function attachmentReads() {
  return (MockWebSocket.instances.at(-1)?.sent ?? []).filter(
    (message) =>
      typeof message === "object" &&
      message !== null &&
      "method" in message &&
      message.method === "attachment.read",
  );
}

describe("tool result image attachments", () => {
  beforeEach(() => {
    installWebSocket();
    MockWebSocket.authenticationRequired = false;
    window.sessionStorage.clear();
    MockWebSocket.respond("attachment.read", {
      data: pngData,
      media_type: "image/png",
      bytes: 70,
    });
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

  it("fetches attachment.read once and renders the image from the returned bytes", async () => {
    const sha256 = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    const display = toDisplayItems(toolItemsWithAttachment(sha256));
    render(<ActivityBlock item={display[0]!} agentId="warden" />);

    await waitFor(() => {
      expect(screen.getByRole("img")).toHaveAttribute("src", `data:image/png;base64,${pngData}`);
    });

    expect(attachmentReads()).toHaveLength(1);
    expect(attachmentReads()[0]).toEqual(
      expect.objectContaining({
        type: "request",
        method: "attachment.read",
        params: { agent_id: "warden", sha256 },
      }),
    );
  });

  it("fetches attachment.read once when two cards share the same sha", async () => {
    const sha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";
    const display = toDisplayItems(toolItemsWithAttachment(sha256));

    render(
      <>
        <ActivityBlock item={display[0]!} agentId="warden" />
        <ActivityBlock item={display[0]!} agentId="warden" />
      </>,
    );

    await waitFor(() => {
      expect(screen.getAllByRole("img")).toHaveLength(2);
    });

    expect(attachmentReads()).toHaveLength(1);
    for (const image of screen.getAllByRole("img")) {
      expect(image).toHaveAttribute("src", `data:image/png;base64,${pngData}`);
    }
  });
});
