import { describe, expect, it } from "vitest";

import type { Agent as GatewayAgent, Conversation as GatewayConversation } from "@/gateway";

import {
  parseUnifiedPatch,
  projectConversation,
  projectProviderCatalogs,
  projectRosterEntry,
  projectTodos,
} from "./projection";

const userAt = "2026-09-16T17:04:11.000Z";
const assistantAt = "2026-09-16T17:04:18.250Z";

const broodPatch = `--- a/lib/brood.ex
+++ b/lib/brood.ex
@@ -10,4 +10,5 @@
 defmodule Brood do
-  def hello, do: :world
+  def hello, do: :brood
+  def version, do: "0.2"
 end
`;

const mixPatch = `--- a/mix.exs
+++ b/mix.exs
@@ -3,3 +3,3 @@
   def project do
-    [app: :old]
+    [app: :brood]
   end
`;

function agent(overrides: Partial<GatewayAgent> = {}): GatewayAgent {
  return {
    id: "warden",
    name: "Warden",
    status: "idle",
    archived: false,
    pinned: true,
    project_root: "/workspace/project",
    work_root: "/workspace/project/.worktrees/warden",
    ...overrides,
  };
}

function snapshot(overrides: Partial<GatewayConversation> = {}): GatewayConversation {
  return {
    agent_id: "warden",
    status: "idle",
    model: "claude-opus-4",
    provider: "anthropic",
    messages: [],
    ...overrides,
  };
}

describe("projectConversation", () => {
  it("restores per-agent path authorization from snapshots without retaining another agent's grant", () => {
    expect(
      projectConversation(agent(), snapshot({ allow_outside_workdir: true })).allow_outside_workdir,
    ).toBe(true);
    expect(
      projectConversation(
        agent({ id: "other", allow_outside_workdir: false }),
        snapshot({ agent_id: "other" }),
      ).allow_outside_workdir,
    ).toBe(false);
    expect(
      projectConversation(
        agent({ allow_outside_workdir: true }),
        snapshot({ allow_outside_workdir: false }),
      ).allow_outside_workdir,
    ).toBe(false);
    expect(projectConversation(null, snapshot()).allow_outside_workdir).toBe(false);
  });

  it("projects user and assistant rows to message items in order with parsed created_at", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [
          { role: "user", text: "What is Brood's one tool?", at: userAt },
          {
            role: "assistant",
            text: "elixir_repl. The code field is Elixir source.",
            at: assistantAt,
          },
        ],
      }),
    );

    expect(conversation.timeline).toEqual([
      {
        type: "message",
        role: "user",
        text: "What is Brood's one tool?",
        created_at: Math.floor(Date.parse(userAt) / 1000),
      },
      {
        type: "message",
        role: "assistant",
        text: "elixir_repl. The code field is Elixir source.",
        created_at: Math.floor(Date.parse(assistantAt) / 1000),
      },
    ]);
  });

  it("projects an ISO8601 at into epoch seconds that ChatMessage's Date arithmetic recovers", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [{ role: "user", text: "When was this sent?", at: userAt }],
      }),
    );

    const createdAt = conversation.messages[0]!.created_at;
    expect(new Date(createdAt * 1000).toISOString()).toBe(userAt);
  });

  it("projects a reasoning row to a reasoning item", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [{ role: "reasoning", text: "The caller wants the live snapshot mapped." }],
      }),
    );

    expect(conversation.timeline).toEqual([
      { type: "reasoning", text: "The caller wants the live snapshot mapped." },
    ]);
  });

  it("projects a system row to a notice item", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [{ role: "system", text: "Handed off from previous agent." }],
      }),
    );

    expect(conversation.timeline).toEqual([
      { type: "notice", text: "Handed off from previous agent." },
    ]);
  });

  it("projects a tool row to a correlated tool_call and tool_result carrying the Elixir code", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [
          {
            role: "tool",
            tool: "elixir_repl",
            call_id: "call_7f3a",
            code: 'File.read!("lib/brood.ex")',
            description: "Read the Brood module",
            status: "success",
            output: "defmodule Brood do\nend\n",
          },
        ],
      }),
    );

    expect(conversation.timeline).toEqual([
      {
        type: "tool_call",
        id: "call_7f3a",
        code: 'File.read!("lib/brood.ex")',
        description: "Read the Brood module",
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

  it("projects image attachments on a tool row onto the tool_result", () => {
    const attachment = {
      path: "/tmp/attachments/warden/aaa.png",
      media_type: "image/png",
      sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };

    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [
          {
            role: "tool",
            tool: "elixir_repl",
            call_id: "call_img",
            code: "Brood.show_image(path)",
            status: "success",
            output: ":ok",
            attachments: [attachment],
          },
        ],
      }),
    );

    expect(conversation.timeline?.[1]).toMatchObject({
      type: "tool_result",
      tool_call_id: "call_img",
      attachments: [attachment],
    });
  });

  it("marks a failed tool row as an error result", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [
          {
            role: "tool",
            tool: "elixir_repl",
            call_id: "call_fail",
            code: 'raise "boom"',
            status: "failure",
            output: "** (RuntimeError) boom",
          },
        ],
      }),
    );

    const result = conversation.timeline?.[1];
    expect(result).toMatchObject({
      type: "tool_result",
      tool_call_id: "call_fail",
      is_error: true,
    });
  });

  it("projects a two-file tool diff into parsed DiffFile entries", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        messages: [
          {
            role: "tool",
            tool: "elixir_repl",
            call_id: "call_edit",
            code: 'File.write!("lib/brood.ex", source)',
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
              {
                path: "mix.exs",
                status: "modified",
                added: 1,
                removed: 1,
                patch: mixPatch,
                truncated: true,
              },
            ],
          },
        ],
      }),
    );

    const result = conversation.timeline?.[1];
    expect(result).toMatchObject({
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
        {
          path: "mix.exs",
          status: "modified",
          added: 1,
          removed: 1,
          truncated: true,
          hunks: parseUnifiedPatch(mixPatch),
        },
      ],
    });
  });

  it("maps context into context_usage and leaves a null limit null", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        model: "claude-opus-4",
        context: {
          used: 18432,
          limit: null,
          headroom: null,
          used_pct: 12.5,
          source: "measured",
        },
      }),
    );

    expect(conversation.context_usage).toEqual({
      model: "claude-opus-4",
      limit_tokens: null,
      used_tokens: 18432,
      remaining_tokens: null,
      ratio: 0.125,
      percent: 12.5,
    });
  });

  it("leaves agent-derived fields empty when the roster entry is absent", () => {
    const conversation = projectConversation(null, snapshot());

    expect(conversation.title).toBe("");
    expect(conversation.working_dir).toBe("");
    expect(conversation.archived).toBe(false);
    expect(conversation.pinned).toBe(false);
  });

  it("projects the first pending question into an ask_requested item", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        pending_question: {
          questions: [
            {
              question: "Which HTTP client should we use?",
              header: "HTTP client",
              multi_select: true,
              options: [{ label: "Req", description: "HTTP/2" }, { label: "Finch" }],
            },
            {
              question: "Should not appear",
              options: [{ label: "A" }, { label: "B" }],
            },
          ],
        },
      }),
    );

    expect(conversation.timeline).toEqual([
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
  });

  it("projects a pending approval into a permission_requested item carrying the prompt", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        pending_approval: { prompt: "Allow writing hello.txt?" },
      }),
    );

    expect(conversation.timeline).toEqual([
      { type: "permission_requested", prompt: "Allow writing hello.txt?" },
    ]);
  });

  it("surfaces the real queued message id from the snapshot", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        queued_messages: [
          { id: "inbox-a", role: "user", text: "alpha" },
          { id: "inbox-b", role: "user", text: "beta" },
        ],
      }),
    );

    expect(conversation.queued_messages).toEqual([
      { id: "inbox-a", text: "alpha", status: "queued" },
      { id: "inbox-b", text: "beta", status: "queued" },
    ]);
  });

  it("copies pending manual approvals from the snapshot", () => {
    const conversation = projectConversation(
      agent(),
      snapshot({
        pending_manual_approvals: [
          {
            call_id: "call-1",
            tool: "elixir_repl",
            description: "Write hello.txt",
            source: 'File.write!("hello.txt", "hi")',
          },
        ],
      }),
    );

    expect(conversation.pending_manual_approvals).toEqual([
      {
        call_id: "call-1",
        tool: "elixir_repl",
        description: "Write hello.txt",
        source: 'File.write!("hello.txt", "hi")',
      },
    ]);
  });
});

describe("parseUnifiedPatch", () => {
  it("reads start_line and added, removed, and context lines from a unified patch", () => {
    expect(parseUnifiedPatch(broodPatch)).toEqual([
      {
        start_line: 10,
        truncated: false,
        lines: [
          { kind: "context", text: "defmodule Brood do" },
          { kind: "removed", text: "  def hello, do: :world" },
          { kind: "added", text: "  def hello, do: :brood" },
          { kind: "added", text: '  def version, do: "0.2"' },
          { kind: "context", text: "end" },
        ],
      },
    ]);
  });
});

describe("projectRosterEntry", () => {
  it("maps an agent summary onto the sidebar fields and derives running from status", () => {
    expect(
      projectRosterEntry(
        agent({
          status: "running",
          model: "claude-opus-4",
          provider: "anthropic",
          last_active_at: assistantAt,
        }),
      ),
    ).toEqual({
      id: "warden",
      title: "Warden",
      model: "claude-opus-4",
      provider_id: "anthropic",
      project_id: null,
      running: true,
      archived: false,
      pinned: true,
      working_dir: "/workspace/project/.worktrees/warden",
      updated_at: Math.floor(Date.parse(assistantAt) / 1000),
    });
  });

  it("treats a non-running status as idle in the sidebar and falls back through work roots", () => {
    expect(
      projectRosterEntry(
        agent({
          status: "idle",
          work_root: undefined,
          last_active_at: null,
        }),
      ),
    ).toMatchObject({
      running: false,
      working_dir: "/workspace/project",
      updated_at: 0,
    });
  });
});

describe("projectProviderCatalogs", () => {
  it("groups listModels output into ProviderCatalog entries by provider", () => {
    expect(
      projectProviderCatalogs([
        {
          provider: "anthropic",
          model: "claude-opus-4",
          hint: "Opus",
          context_limit: 200000,
          effort_levels: ["low", "high"],
          fast_mode: false,
        },
        {
          provider: "openai",
          model: "gpt-5.4",
          hint: "GPT",
          fast_mode: true,
        },
        {
          provider: "anthropic",
          model: "claude-sonnet-4",
        },
      ]),
    ).toEqual([
      {
        id: "anthropic",
        name: "anthropic",
        product: null,
        models: [
          {
            id: "claude-opus-4",
            name: "claude-opus-4",
            description: "Opus",
            context_limit: 200000,
            reasoning_efforts: ["low", "high"],
            fast_mode: false,
          },
          {
            id: "claude-sonnet-4",
            name: "claude-sonnet-4",
            description: null,
          },
        ],
      },
      {
        id: "openai",
        name: "openai",
        product: null,
        models: [
          {
            id: "gpt-5.4",
            name: "gpt-5.4",
            description: "GPT",
            fast_mode: true,
          },
        ],
      },
    ]);
  });
});

describe("projectTodos", () => {
  it("maps protocol todos onto 0.2 todos with translated priorities", () => {
    expect(
      projectTodos([
        { task: "Project the snapshot", done: false, status: "in_progress", priority: "P0" },
        { task: "Parse unified diffs", done: false, status: "pending", priority: "P1" },
        { task: "Cover approval", done: true, status: "completed", priority: "P2" },
        { task: "Nits", done: false, status: "pending", priority: null },
      ]),
    ).toEqual([
      { id: "0", content: "Project the snapshot", status: "in_progress", priority: "high" },
      { id: "1", content: "Parse unified diffs", status: "pending", priority: "medium" },
      { id: "2", content: "Cover approval", status: "completed", priority: "low" },
      { id: "3", content: "Nits", status: "pending", priority: "low" },
    ]);
  });
});

describe("projectConversation compaction boundary", () => {
  it("folds a summary message and compaction system marker into a compaction_boundary timeline item", () => {
    const projected = projectConversation(null, {
      agent_id: "agent-1",
      status: "idle",
      provider: "anthropic",
      model: "claude-sonnet-5",
      messages: [
        {
          role: "user",
          kind: "summary",
          text: "## Compacted conversation summary\n\n### Goal\nKeep shipping",
          at: "2026-12-03T12:00:00Z",
        },
        {
          role: "system",
          kind: "compaction",
          text: "✂ Context compacted · 92% → 11% · summarized 18 messages",
          at: "2026-12-03T12:00:00Z",
        },
        {
          role: "user",
          text: "Next step please",
          at: "2026-12-03T12:00:05Z",
        },
      ],
    });

    expect(projected.timeline).toHaveLength(2);
    expect(projected.timeline?.[0]).toMatchObject({
      type: "compaction_boundary",
      kind: "compaction",
      parent_id: "agent-1",
      summary: "## Compacted conversation summary\n\n### Goal\nKeep shipping",
      earlier_message_count: 18,
    });
    expect(projected.timeline?.[1]).toMatchObject({
      type: "message",
      role: "user",
      text: "Next step please",
    });
    expect(projected.messages).toHaveLength(1);
    expect(projected.messages[0]?.text).toBe("Next step please");
  });
});
