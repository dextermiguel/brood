import type {
  Conversation,
  ConversationSelection,
  ConversationSummary,
  ProviderCatalog,
  TimelineItem,
} from "@/api";
import type { ProviderModelSelection } from "@/app/types";
import { conversationDraftKey } from "@/drafts";
import type { QueuedMessage } from "@/messageQueue";

export function draftStorageKey(
  selectedId: string | null,
  pendingSelection: ConversationSelection | null,
): string | null {
  if (pendingSelection) return "pending";
  if (selectedId) return conversationDraftKey(selectedId);
  return null;
}

const OPTIMISTIC_GRACE_MS = 10_000;

export function reconcileQueueSnapshot(
  current: QueuedMessage[],
  serverQueue: QueuedMessage[],
  now: number = Date.now(),
): QueuedMessage[] {
  const serverIds = new Set(serverQueue.map((item) => item.id));
  const localRows = current.filter(
    (item) =>
      item.optimistic === true &&
      !serverIds.has(item.id) &&
      now - (item.createdAt ?? 0) < OPTIMISTIC_GRACE_MS,
  );
  return [...serverQueue, ...localRows];
}

export function reconcileQueueEvent(
  current: QueuedMessage[],
  serverQueue: QueuedMessage[],
): QueuedMessage[] {
  const serverIds = new Set(serverQueue.map((item) => item.id));
  const pendingSubmissions = current.filter(
    (item) => item.status === "sending" && !serverIds.has(item.id),
  );
  return [...serverQueue, ...pendingSubmissions];
}

export function reconcileLiveTimeline(
  conversation: Conversation | null,
  liveTimeline: TimelineItem[],
): TimelineItem[] {
  if (!conversation || liveTimeline.length === 0) return liveTimeline;

  const durableTimeline =
    conversation.timeline ??
    conversation.messages.map((message) => ({
      type: "message" as const,
      id: message.id,
      role: message.role,
      text: message.text,
      created_at: message.created_at,
    }));
  let lastUserIndex = -1;
  for (let index = durableTimeline.length - 1; index >= 0; index -= 1) {
    const item = durableTimeline[index];
    if (item?.type === "message" && item.role === "user") {
      lastUserIndex = index;
      break;
    }
  }
  if (lastUserIndex < 0) return liveTimeline;

  const unmatchedDurable = durableTimeline.slice(lastUserIndex + 1);
  let overlapLength = 0;

  for (const liveItem of liveTimeline) {
    const durableIndex = unmatchedDurable.findIndex((durableItem) =>
      sameTimelineItem(durableItem, liveItem),
    );
    if (durableIndex < 0) break;

    unmatchedDurable.splice(durableIndex, 1);
    overlapLength += 1;
  }

  return overlapLength === 0 ? liveTimeline : liveTimeline.slice(overlapLength);
}

function sameTimelineItem(left: TimelineItem, right: TimelineItem): boolean {
  return sameJsonValue(comparableTimelineItem(left), comparableTimelineItem(right));
}

function comparableTimelineItem(item: TimelineItem): unknown {
  switch (item.type) {
    case "message":
      return { type: item.type, role: item.role, text: item.text };
    case "tool_call":
      return {
        type: item.type,
        id: item.id,
        code: item.code,
      };
    case "tool_result":
      return { ...item, diffs: item.diffs ?? null };
    default:
      return item;
  }
}

function sameJsonValue(left: unknown, right: unknown): boolean {
  if (Object.is(left, right)) return true;
  if (Array.isArray(left) || Array.isArray(right)) {
    return (
      Array.isArray(left) &&
      Array.isArray(right) &&
      left.length === right.length &&
      left.every((item, index) => sameJsonValue(item, right[index]))
    );
  }
  if (left === null || right === null || typeof left !== "object" || typeof right !== "object") {
    return false;
  }

  const leftRecord = left as Record<string, unknown>;
  const rightRecord = right as Record<string, unknown>;
  const leftKeys = Object.keys(leftRecord).sort();
  const rightKeys = Object.keys(rightRecord).sort();
  return (
    leftKeys.length === rightKeys.length &&
    leftKeys.every(
      (key, index) => key === rightKeys[index] && sameJsonValue(leftRecord[key], rightRecord[key]),
    )
  );
}

export function initialProviderModel(
  providers: ProviderCatalog[],
  defaults: { provider: string | null; model: string | null },
): ProviderModelSelection | null {
  const preferredProvider = providers.find((provider) => provider.id === defaults.provider);
  const preferredModel = preferredProvider?.models.find((model) => model.id === defaults.model);

  if (preferredProvider && preferredModel) {
    return { provider_id: preferredProvider.id, model: preferredModel.id };
  }

  return null;
}

export function appendOptimisticUserMessage(
  conversation: Conversation,
  text: string,
  clientMessageId: string,
  createdAt: number = Math.floor(Date.now() / 1000),
  attachments: import("@/api").Attachment[] = [],
): Conversation {
  const message = {
    id: clientMessageId,
    role: "user" as const,
    text,
    attachments,
    created_at: createdAt,
    optimistic: true,
  };
  const timeline =
    conversation.timeline ??
    conversation.messages.map((item) => ({
      type: "message" as const,
      id: item.id,
      role: item.role,
      text: item.text,
      created_at: item.created_at,
    }));

  return {
    ...conversation,
    messages: [...conversation.messages, message],
    timeline: [...timeline, { type: "message", ...message }],
  };
}

export function removeOptimisticUserMessage(
  conversation: Conversation,
  clientMessageId: string,
): Conversation {
  return {
    ...conversation,
    messages: conversation.messages.filter(
      (message) => !(message.optimistic === true && message.id === clientMessageId),
    ),
    ...(conversation.timeline
      ? {
          timeline: conversation.timeline.filter(
            (item) => !(item.type === "message" && item.id === clientMessageId),
          ),
        }
      : {}),
  };
}

export function retainConversationOrder(
  _current: ConversationSummary[],
  incoming: ConversationSummary[],
): ConversationSummary[] {
  return incoming;
}
