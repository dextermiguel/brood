import { describe, expect, it } from "vitest";

import type { Conversation, TimelineItem } from "@/api";
import { reconcileLiveTimeline } from "@/app/model";
import { parseUnifiedPatch } from "@/app/projection";
import type { ProtocolEvent } from "@/gateway";

import {
  applyLiveEvent,
  applyManualApprovalEvent,
  applyQueueEvent,
  isWatchedEvent,
} from "./live-events";

const agentId = "warden";

const broodPatch = `--- a/lib/brood.ex
+++ b/lib/brood.ex
@@ -10,4 +10,5 @@
 defmodule Brood do
-  def hello, do: :world
+  def hello, do: :brood
+  def version, do: "0.2"
 end
`;

function applyWatched(
  liveTimeline: TimelineItem[],
  event: ProtocolEvent,
  watching = agentId,
): TimelineItem[] {
  if (!isWatchedEvent(event, watching)) return liveTimeline;
  return applyLiveEvent(liveTimeline, event);
}

describe("applyLiveEvent", () => {
  it("concatenates consecutive assistant.delta events onto one assistant message", () => {
    const timeline = applyWatched(
      applyWatched([], {
        type: "event",
        event: "assistant.delta",
        agent_id: agentId,
        text: "Elixir ",
      }),
      { type: "event", event: "assistant.delta", agent_id: agentId, text: "is the tool." },
    );

    expect(timeline).toHaveLength(1);
    expect(timeline[0]).toMatchObject({
      type: "message",
      role: "assistant",
      text: "Elixir is the tool.",
    });
  });

  it("stamps a streamed assistant row in epoch seconds that ChatMessage's Date arithmetic recovers as today", () => {
    const timeline = applyWatched([], {
      type: "event",
      event: "assistant.delta",
      agent_id: agentId,
      text: "Streaming.",
    });

    const item = timeline[0];
    expect(item).toMatchObject({ type: "message", role: "assistant" });
    const createdAt = item?.type === "message" ? item.created_at : undefined;
    expect(new Date(createdAt! * 1000).toDateString()).toBe(new Date().toDateString());
  });

  it("concatenates consecutive reasoning.delta events onto one reasoning item", () => {
    const timeline = applyWatched(
      applyWatched([], {
        type: "event",
        event: "reasoning.delta",
        agent_id: agentId,
        text: "The caller ",
      }),
      { type: "event", event: "reasoning.delta", agent_id: agentId, text: "wants a live slice." },
    );

    expect(timeline).toEqual([{ type: "reasoning", text: "The caller wants a live slice." }]);
  });

  it("streams tool output onto the started call and correlates the completed result by id", () => {
    const started = applyWatched([], {
      type: "event",
      event: "tool.started",
      agent_id: agentId,
      call_id: "call_7f3a",
      code: 'File.read!("lib/brood.ex")',
      description: "Read the Brood module",
    });
    const streamed = applyWatched(started, {
      type: "event",
      event: "tool.output",
      agent_id: agentId,
      call_id: "call_7f3a",
      text: "defmodule Brood do\n",
    });
    const completed = applyWatched(streamed, {
      type: "event",
      event: "tool.completed",
      agent_id: agentId,
      call_id: "call_7f3a",
      status: "success",
      output: "defmodule Brood do\nend\n",
    });

    expect(completed).toEqual([
      {
        type: "tool_call",
        id: "call_7f3a",
        code: 'File.read!("lib/brood.ex")',
        description: "Read the Brood module",
        output: "defmodule Brood do\n",
      },
      {
        type: "tool_result",
        tool_call_id: "call_7f3a",
        text: "defmodule Brood do\nend\n",
        text_bytes: new TextEncoder().encode("defmodule Brood do\nend\n").length,
        is_error: false,
      },
    ]);
  });

  it("copies image attachments from tool.completed onto the tool_result", () => {
    const attachment = {
      path: "/tmp/attachments/warden/bbb.png",
      media_type: "image/png",
      sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    };

    const timeline = applyWatched([], {
      type: "event",
      event: "tool.completed",
      agent_id: agentId,
      call_id: "call_img",
      status: "success",
      output: ":ok",
      attachments: [attachment],
    });

    expect(timeline.at(-1)).toMatchObject({
      type: "tool_result",
      tool_call_id: "call_img",
      attachments: [attachment],
    });
  });

  it("marks a failed tool.completed result as an error", () => {
    const timeline = applyWatched([], {
      type: "event",
      event: "tool.completed",
      agent_id: agentId,
      call_id: "call_fail",
      status: "failure",
      output: "** (RuntimeError) boom",
    });

    expect(timeline.at(-1)).toMatchObject({
      type: "tool_result",
      tool_call_id: "call_fail",
      is_error: true,
    });
  });

  it("parses hunks from a tool.completed diff", () => {
    const timeline = applyWatched([], {
      type: "event",
      event: "tool.completed",
      agent_id: agentId,
      call_id: "call_edit",
      status: "success",
      output: "ok",
      diff: [
        {
          path: "lib/brood.ex",
          status: "modified",
          added: 2,
          removed: 1,
          patch: broodPatch,
          truncated: false,
        },
      ],
    });

    expect(timeline.at(-1)).toMatchObject({
      type: "tool_result",
      diffs: [
        {
          path: "lib/brood.ex",
          status: "modified",
          added: 2,
          removed: 1,
          truncated: false,
          hunks: parseUnifiedPatch(broodPatch),
        },
      ],
    });
  });

  it("translates todos.updated priorities onto a todo_update item", () => {
    const timeline = applyWatched([], {
      type: "event",
      event: "todos.updated",
      agent_id: agentId,
      todos: [
        { task: "Project the snapshot", done: false, status: "in_progress", priority: "P0" },
        { task: "Parse unified diffs", done: false, status: "pending", priority: "P1" },
        { task: "Cover approval", done: true, status: "completed", priority: "P2" },
        { task: "Nits", done: false, status: "pending", priority: null },
      ],
    });

    expect(timeline).toEqual([
      {
        type: "todo_update",
        todos: [
          { id: "0", content: "Project the snapshot", status: "in_progress", priority: "high" },
          { id: "1", content: "Parse unified diffs", status: "pending", priority: "medium" },
          { id: "2", content: "Cover approval", status: "completed", priority: "low" },
          { id: "3", content: "Nits", status: "pending", priority: "low" },
        ],
      },
    ]);
  });

  it("appends question.pending and removes it on question.cleared", () => {
    const pending = applyWatched([], {
      type: "event",
      event: "question.pending",
      agent_id: agentId,
      question: {
        questions: [
          {
            question: "Which HTTP client should we use?",
            header: "HTTP client",
            multi_select: true,
            options: [{ label: "Req", description: "HTTP/2" }, { label: "Finch" }],
          },
        ],
      },
    });
    expect(pending).toEqual([
      {
        type: "ask_requested",
        question: "Which HTTP client should we use?",
        mode: "multi",
        options: [
          { label: "Req", value: "Req", description: "HTTP/2" },
          { label: "Finch", value: "Finch" },
        ],
        notes: "HTTP client",
      },
    ]);

    expect(
      applyWatched(pending, { type: "event", event: "question.cleared", agent_id: agentId }),
    ).toEqual([]);
  });

  it("appends approval.pending and removes it on approval.resolved", () => {
    const pending = applyWatched([], {
      type: "event",
      event: "approval.pending",
      agent_id: agentId,
      approval: { prompt: "Allow writing hello.txt?" },
    });
    expect(pending).toEqual([{ type: "permission_requested", prompt: "Allow writing hello.txt?" }]);

    expect(
      applyWatched(pending, {
        type: "event",
        event: "approval.resolved",
        agent_id: agentId,
        decision: "allow",
      }),
    ).toEqual([]);
  });

  it("leaves the timeline untouched when the event belongs to another agent", () => {
    const live = applyWatched([], {
      type: "event",
      event: "assistant.delta",
      agent_id: agentId,
      text: "Stay put.",
    });

    expect(
      applyWatched(live, {
        type: "event",
        event: "assistant.delta",
        agent_id: "other",
        text: "Nope.",
      }),
    ).toEqual(live);
    expect(live[0]).toMatchObject({ text: "Stay put." });
  });
});

describe("reconcileLiveTimeline", () => {
  it("drops a live tool_call that already landed in the durable timeline by id and code", () => {
    const conversation: Conversation = {
      id: agentId,
      title: "Warden",
      model: "claude-opus-4",
      provider_id: "anthropic",
      project_id: null,
      working_dir: "/workspace/project",
      archived: false,
      messages: [{ role: "user", text: "Read brood.ex", created_at: 1 }],
      timeline: [
        { type: "message", role: "user", text: "Read brood.ex", created_at: 1 },
        { type: "tool_call", id: "call_7f3a", code: 'File.read!("lib/brood.ex")' },
      ],
    };

    const remaining = reconcileLiveTimeline(conversation, [
      {
        type: "tool_call",
        id: "call_7f3a",
        code: 'File.read!("lib/brood.ex")',
        output: "defmodule Brood do\n",
      },
      {
        type: "message",
        role: "assistant",
        text: "The module is Brood.",
        created_at: 2,
      },
    ]);

    expect(remaining).toEqual([
      {
        type: "message",
        role: "assistant",
        text: "The module is Brood.",
        created_at: 2,
      },
    ]);
  });
});

describe("applyQueueEvent", () => {
  it("rerenders inbox.drained queued_messages in the carried order with real ids", () => {
    const next = applyQueueEvent(
      [
        { id: "inbox-a", text: "alpha", status: "queued" },
        { id: "inbox-b", text: "beta", status: "queued" },
        { id: "inbox-c", text: "gamma", status: "queued" },
      ],
      {
        type: "event",
        event: "inbox.drained",
        queued_messages: [
          { id: "inbox-b", role: "user", text: "beta" },
          { id: "inbox-a", role: "user", text: "alpha" },
        ],
      },
    );

    expect(next).toEqual([
      { id: "inbox-b", text: "beta", status: "queued" },
      { id: "inbox-a", text: "alpha", status: "queued" },
    ]);
  });
});

describe("applyManualApprovalEvent", () => {
  it("queues a pending payload and drops it when resolved", () => {
    const pending = applyManualApprovalEvent([], {
      type: "event",
      event: "manual_approval.pending",
      agent_id: agentId,
      call_id: "call-1",
      tool: "elixir_repl",
      description: "Write hello.txt",
      source: 'File.write!("hello.txt", "hi")',
    });

    expect(pending).toEqual([
      {
        call_id: "call-1",
        tool: "elixir_repl",
        description: "Write hello.txt",
        source: 'File.write!("hello.txt", "hi")',
      },
    ]);

    expect(
      applyManualApprovalEvent(pending, {
        type: "event",
        event: "manual_approval.resolved",
        agent_id: agentId,
        call_id: "call-1",
        decision: "allow",
      }),
    ).toEqual([]);
  });
});
