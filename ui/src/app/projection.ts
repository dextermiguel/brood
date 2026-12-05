import type {
  ContextUsageSnapshot,
  Conversation,
  ConversationSummary,
  DiffFile,
  DiffHunk,
  DiffLine,
  Message,
  ProviderCatalog,
  ProviderModel,
  TimelineItem,
  Todo,
  ToolAttachment,
} from "@/api";
import type {
  CatalogModel,
  DiffEntry,
  Agent as GatewayAgent,
  Conversation as GatewayConversation,
  Todo as GatewayTodo,
  PendingQuestion,
  TextMessage,
} from "@/gateway";
import type { QueuedMessage } from "@/messageQueue";

export function projectRosterEntry(agent: GatewayAgent): ConversationSummary {
  return {
    id: agent.id,
    title: agent.name ?? "",
    model: agent.model ?? "",
    provider_id: agent.provider ?? null,
    project_id: null,
    running: agent.status === "running",
    archived: agent.archived ?? false,
    pinned: agent.pinned,
    working_dir: agent.work_root ?? agent.project_root ?? "",
    updated_at: epochSeconds(agent.last_active_at),
  };
}

export function projectProviderCatalogs(models: CatalogModel[]): ProviderCatalog[] {
  const catalogs: ProviderCatalog[] = [];
  const indexByProvider = new Map<string, number>();

  for (const model of models) {
    let index = indexByProvider.get(model.provider);
    if (index === undefined) {
      index = catalogs.length;
      indexByProvider.set(model.provider, index);
      catalogs.push({
        id: model.provider,
        name: model.provider,
        product: null,
        models: [],
      });
    }

    const entry: ProviderModel = {
      id: model.model,
      name: model.model,
      description: model.hint ?? null,
    };
    if (model.context_limit !== undefined) entry.context_limit = model.context_limit;
    if (model.effort_levels !== undefined) entry.reasoning_efforts = model.effort_levels;
    if (model.fast_mode !== undefined) entry.fast_mode = model.fast_mode;
    catalogs[index]!.models.push(entry);
  }

  return catalogs;
}

export function projectTodos(todos: GatewayTodo[]): Todo[] {
  return todos.map((todo, index) => ({
    id: String(index),
    content: todo.task,
    status: todo.status,
    priority: todoPriority(todo.priority),
  }));
}

export function parseUnifiedPatch(patch: string): DiffHunk[] {
  const hunks: DiffHunk[] = [];
  let current: DiffHunk | null = null;

  for (const line of patch.split("\n")) {
    const header = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(line);
    if (header) {
      current = { start_line: Number(header[2]), lines: [], truncated: false };
      hunks.push(current);
      continue;
    }
    if (line === "\\ No newline at end of file") continue;
    if (!current) continue;
    const marker = line[0];
    if (marker === "+") current.lines.push(diffLine("added", line.slice(1)));
    else if (marker === "-") current.lines.push(diffLine("removed", line.slice(1)));
    else if (marker === " ") current.lines.push(diffLine("context", line.slice(1)));
  }

  return hunks;
}

export function projectConversation(
  agent: GatewayAgent | null,
  snapshot: GatewayConversation,
): Conversation {
  const messages: Message[] = [];
  const timeline: TimelineItem[] = [];

  for (let i = 0; i < snapshot.messages.length; i += 1) {
    const row = snapshot.messages[i]!;
    switch (row.role) {
      case "user": {
        if (row.kind === "summary") {
          let earlierCount = 0;
          const next = snapshot.messages[i + 1];
          if (next && next.role === "system" && next.kind === "compaction") {
            const match = /summarized\s+(\d+)\s+messages/i.exec(next.text);
            if (match) earlierCount = Number(match[1]);
            i += 1;
          }
          timeline.push({
            type: "compaction_boundary",
            kind: "compaction",
            parent_id: snapshot.agent_id,
            summary: row.text,
            earlier_message_count: earlierCount,
          });
          break;
        }
        const created_at = epochSeconds(row.at);
        messages.push({ role: row.role, text: row.text, created_at });
        timeline.push({ type: "message", role: row.role, text: row.text, created_at });
        break;
      }
      case "assistant": {
        const created_at = epochSeconds(row.at);
        messages.push({ role: row.role, text: row.text, created_at });
        timeline.push({ type: "message", role: row.role, text: row.text, created_at });
        break;
      }
      case "reasoning":
        timeline.push({ type: "reasoning", text: row.text });
        break;
      case "system":
      case "sent":
        timeline.push({ type: "notice", text: row.text });
        break;
      case "tool": {
        const toolCall: Extract<TimelineItem, { type: "tool_call" }> = {
          type: "tool_call",
          id: row.call_id,
          code: row.code,
        };
        if (row.description !== undefined) toolCall.description = row.description;
        timeline.push(toolCall);
        const result: Extract<TimelineItem, { type: "tool_result" }> = {
          type: "tool_result",
          tool_call_id: row.call_id,
          text: row.output,
          text_bytes: utf8Bytes(row.output),
          is_error: row.status === "failure",
        };
        const diffs = projectDiffs(row.diff);
        if (diffs) result.diffs = diffs;
        const attachments = projectToolAttachments(row.attachments);
        if (attachments) result.attachments = attachments;
        timeline.push(result);
        break;
      }
    }
  }

  if (snapshot.pending_question) {
    timeline.push(projectAskRequested(snapshot.pending_question));
  }

  if (snapshot.pending_approval) {
    timeline.push({
      type: "permission_requested",
      prompt: snapshot.pending_approval.prompt,
    });
  }

  return {
    id: snapshot.agent_id,
    title: agent?.name ?? "",
    model: snapshot.model!,
    provider_id: snapshot.provider ?? null,
    project_id: null,
    working_dir: agent ? (agent.work_root ?? agent.project_root ?? "") : "",
    archived: agent?.archived ?? false,
    pinned: agent ? agent.pinned : false,
    permission_mode: snapshot.permission_mode,
    allow_outside_workdir: snapshot.allow_outside_workdir ?? agent?.allow_outside_workdir ?? false,
    pending_manual_approvals: snapshot.pending_manual_approvals ?? [],
    messages,
    timeline,
    queued_messages: projectQueuedMessages(snapshot.queued_messages ?? []),
    context_usage: projectContextUsage(snapshot),
  };
}

export function projectQueuedMessages(
  messages: Array<TextMessage & { id: string }>,
): QueuedMessage[] {
  return messages.map(projectQueuedMessage);
}

export function projectQueuedMessage(message: TextMessage & { id: string }): QueuedMessage {
  return { id: message.id, text: message.text, status: "queued" };
}

export function projectAskRequested(
  pending: PendingQuestion,
): Extract<TimelineItem, { type: "ask_requested" }> {
  const [question] = pending.questions;
  return {
    type: "ask_requested",
    question: question.question,
    mode: question.multi_select === true ? "multi" : "single",
    options: question.options.map((option) => ({
      label: option.label,
      value: option.label,
      description: option.description,
    })),
    notes: question.header ?? null,
  };
}

export function projectContextUsage(snapshot: {
  model?: string;
  context?: GatewayConversation["context"];
}): ContextUsageSnapshot {
  const context = snapshot.context;
  const usedPct = context?.used_pct;
  return {
    model: snapshot.model!,
    limit_tokens: context?.limit ?? null,
    used_tokens: context?.used ?? null,
    remaining_tokens: context?.headroom ?? null,
    ratio: usedPct == null ? null : usedPct / 100,
    percent: usedPct ?? null,
  };
}

export function projectToolAttachments(
  attachments: Array<{ path: string; media_type: string; sha256: string }> | undefined,
): ToolAttachment[] | undefined {
  if (!attachments || attachments.length === 0) return undefined;
  const images = attachments.filter((attachment) => attachment.media_type.startsWith("image/"));
  return images.length > 0 ? images : undefined;
}

export function projectDiffs(diff: DiffEntry[] | undefined): DiffFile[] | undefined {
  if (!diff || diff.length === 0) return undefined;
  return diff.map((entry) => ({
    path: entry.path,
    status: entry.status,
    added: entry.added,
    removed: entry.removed,
    hunks: parseUnifiedPatch(entry.patch),
    truncated: entry.truncated,
  }));
}

function todoPriority(priority: GatewayTodo["priority"]): Todo["priority"] {
  if (priority === "P0") return "high";
  if (priority === "P1") return "medium";
  return "low";
}

export function epochSeconds(at: string | number | null | undefined): number {
  if (at == null) return 0;
  return Math.floor((typeof at === "number" ? at : Date.parse(at)) / 1000);
}

function utf8Bytes(text: string): number {
  return new TextEncoder().encode(text).length;
}

function diffLine(kind: DiffLine["kind"], text: string): DiffLine {
  return { kind, text };
}
