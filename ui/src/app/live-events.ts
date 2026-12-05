import type { ManualApproval, TimelineItem } from "@/api";
import { reconcileQueueEvent } from "@/app/model";
import {
  epochSeconds,
  projectAskRequested,
  projectDiffs,
  projectQueuedMessage,
  projectQueuedMessages,
  projectTodos,
  projectToolAttachments,
} from "@/app/projection";
import type { ProtocolEvent, TextMessage } from "@/gateway";
import type { QueuedMessage } from "@/messageQueue";

export function isWatchedEvent(event: ProtocolEvent, agentId: string): boolean {
  return event.agent_id === agentId;
}

export function settlesTurn(event: ProtocolEvent): boolean {
  return (
    event.event === "assistant.completed" ||
    event.event === "assistant.cancelled" ||
    event.event === "assistant.failed" ||
    event.event === "message.created" ||
    event.event === "conversation.replaced" ||
    event.event === "conversation.compact_skipped"
  );
}

export function touchesQueue(event: ProtocolEvent): boolean {
  return (
    event.event === "inbox.queued" ||
    event.event === "inbox.drained" ||
    event.event === "inbox.popped" ||
    event.event === "inbox.steering" ||
    event.event === "inbox.unsteered"
  );
}

export function applyLiveEvent(liveTimeline: TimelineItem[], event: ProtocolEvent): TimelineItem[] {
  switch (event.event) {
    case "assistant.delta":
      return appendAssistantText(liveTimeline, event.text!);
    case "reasoning.delta":
      return appendReasoning(liveTimeline, event.text!);
    case "tool.started":
      return appendToolCall(liveTimeline, event.call_id!, event.code!, event.description);
    case "tool.call.delta":
      return concatToolCode(liveTimeline, event.call_id!, event.code!);
    case "tool.output":
      return concatToolOutput(liveTimeline, event.call_id!, event.text!);
    case "tool.completed":
      return appendToolResult(liveTimeline, event);
    case "todos.updated":
      return [...liveTimeline, { type: "todo_update", todos: projectTodos(event.todos!) }];
    case "question.pending":
      return [...liveTimeline, projectAskRequested(event.question!)];
    case "question.cleared":
      return liveTimeline.filter((item) => item.type !== "ask_requested");
    case "approval.pending":
      return [...liveTimeline, { type: "permission_requested", prompt: event.approval!.prompt }];
    case "approval.resolved":
      return liveTimeline.filter((item) => item.type !== "permission_requested");
    default:
      return liveTimeline;
  }
}

export function applyQueueEvent(current: QueuedMessage[], event: ProtocolEvent): QueuedMessage[] {
  if (event.queued_messages) {
    return reconcileQueueEvent(current, projectQueuedMessages(event.queued_messages));
  }
  if (event.event === "inbox.queued" && event.message) {
    return [...current, projectQueuedMessage(event.message as TextMessage & { id: string })];
  }
  if (event.event === "inbox.popped" && typeof event.index === "number") {
    return current.filter((_, index) => index !== event.index);
  }
  if (event.queue_count === 0) {
    return reconcileQueueEvent(current, []);
  }
  return current;
}

export function applyManualApprovalEvent(
  pending: ManualApproval[],
  event: ProtocolEvent,
): ManualApproval[] {
  switch (event.event) {
    case "manual_approval.pending": {
      if (!event.call_id) return pending;
      if (pending.some((item) => item.call_id === event.call_id)) return pending;
      return [
        ...pending,
        {
          call_id: event.call_id,
          ...(typeof event.reason === "string" ? { reason: event.reason } : {}),
          tool: event.tool ?? "elixir_repl",
          description: event.description ?? "",
          source: event.source ?? "",
        },
      ];
    }
    case "manual_approval.resolved":
      return pending.filter((item) => item.call_id !== event.call_id);
    default:
      return pending;
  }
}

function appendAssistantText(liveTimeline: TimelineItem[], text: string): TimelineItem[] {
  const last = liveTimeline.at(-1);
  if (last?.type === "message" && last.role === "assistant") {
    return [...liveTimeline.slice(0, -1), { ...last, text: last.text + text }];
  }
  return [
    ...liveTimeline,
    { type: "message", role: "assistant", text, created_at: epochSeconds(Date.now()) },
  ];
}

function appendReasoning(liveTimeline: TimelineItem[], text: string): TimelineItem[] {
  const last = liveTimeline.at(-1);
  if (last?.type === "reasoning") {
    return [...liveTimeline.slice(0, -1), { ...last, text: last.text + text }];
  }
  return [...liveTimeline, { type: "reasoning", text }];
}

function appendToolCall(
  liveTimeline: TimelineItem[],
  callId: string,
  code: string,
  description: string | null | undefined,
): TimelineItem[] {
  const item: Extract<TimelineItem, { type: "tool_call" }> = {
    type: "tool_call",
    id: callId,
    code,
  };
  if (description !== undefined) item.description = description;
  return [...liveTimeline, item];
}

function concatToolCode(
  liveTimeline: TimelineItem[],
  callId: string,
  code: string,
): TimelineItem[] {
  const index = liveTimeline.findIndex((item) => item.type === "tool_call" && item.id === callId);
  if (index < 0) {
    return [...liveTimeline, { type: "tool_call", id: callId, code }];
  }
  return liveTimeline.map((item, itemIndex) =>
    itemIndex === index && item.type === "tool_call" ? { ...item, code: item.code + code } : item,
  );
}

function concatToolOutput(
  liveTimeline: TimelineItem[],
  callId: string,
  text: string,
): TimelineItem[] {
  if (!liveTimeline.some((item) => item.type === "tool_call" && item.id === callId)) {
    return liveTimeline;
  }
  return liveTimeline.map((item) =>
    item.type === "tool_call" && item.id === callId
      ? { ...item, output: (item.output ?? "") + text }
      : item,
  );
}

function appendToolResult(liveTimeline: TimelineItem[], event: ProtocolEvent): TimelineItem[] {
  const output = event.output!;
  const result: Extract<TimelineItem, { type: "tool_result" }> = {
    type: "tool_result",
    tool_call_id: event.call_id!,
    text: output,
    text_bytes: new TextEncoder().encode(output).length,
    is_error: event.status === "failure",
  };
  const diffs = projectDiffs(event.diff);
  if (diffs) result.diffs = diffs;
  const attachments = projectToolAttachments(event.attachments);
  if (attachments) result.attachments = attachments;
  return [...liveTimeline, result];
}
