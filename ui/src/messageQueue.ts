import type { Attachment } from "@/api";

import { localId } from "./localId";

export type QueuedMessageStatus = "queued" | "sending" | "failed";

export type QueuedMessage = {
  id: string;
  text: string;
  attachments?: Attachment[];
  status: QueuedMessageStatus;
  // Set on rows the client added itself, with the time it did so, so a stale
  // durable snapshot cannot erase a row the server has already acknowledged.
  optimistic?: boolean;
  createdAt?: number;
};

export function createQueuedMessage(
  text: string,
  id: string = localId(),
  status: QueuedMessageStatus = "queued",
  attachments: Attachment[] = [],
): QueuedMessage {
  return {
    id,
    text,
    status,
    ...(attachments.length > 0 ? { attachments } : {}),
  };
}

export function acknowledgeQueuedMessage(
  items: QueuedMessage[],
  text: string,
  id: string,
  createdAt: number = Date.now(),
  attachments: Attachment[] = [],
): QueuedMessage[] {
  const index = items.findIndex((item) => item.id === id);
  if (index >= 0) {
    return items.map((item, itemIndex) =>
      itemIndex === index ? { ...item, status: "queued" as const } : item,
    );
  }

  return [
    ...items,
    {
      ...createQueuedMessage(text, id, "queued", attachments),
      // The HTTP acknowledgement can beat the queue event/snapshot. Keep the
      // row through a briefly stale durable load until the server publishes it.
      optimistic: true,
      createdAt,
    },
  ];
}

export function reorderQueuedMessages(
  items: QueuedMessage[],
  activeId: string,
  overId: string,
): QueuedMessage[] {
  if (activeId === overId) return items;

  const fromIndex = items.findIndex((item) => item.id === activeId);
  const toIndex = items.findIndex((item) => item.id === overId);
  if (fromIndex < 0 || toIndex < 0) return items;

  // Keep an in-flight send pinned at the front of the queue.
  if (items[fromIndex]?.status === "sending" || items[toIndex]?.status === "sending") {
    return items;
  }

  const next = [...items];
  const [moved] = next.splice(fromIndex, 1);
  next.splice(toIndex, 0, moved);
  return next;
}

export function removeQueuedMessage(items: QueuedMessage[], id: string): QueuedMessage[] {
  return items.filter((item) => item.id !== id);
}

export function removeStartedQueuedMessage(items: QueuedMessage[], text: string): QueuedMessage[] {
  // User-message events are emitted when the server consumes the head of its
  // durable queue. Remove that row before adding the message to the transcript
  // so the same turn can never be rendered in both places. Match the text as a
  // guard against a replayed or stale message event consuming the next row.
  if (items[0]?.text !== text) return items;
  return items.slice(1);
}

export function updateQueuedMessageStatus(
  items: QueuedMessage[],
  id: string,
  status: QueuedMessageStatus,
): QueuedMessage[] {
  return items.map((item) => (item.id === id ? { ...item, status } : item));
}

export function takeQueuedMessage(
  items: QueuedMessage[],
  id?: string,
): { next: QueuedMessage[]; taken: QueuedMessage | null } {
  if (items.length === 0) return { next: items, taken: null };

  if (!id) {
    const waitingIndex = items.findIndex((item) => item.status !== "sending");
    if (waitingIndex < 0) return { next: items, taken: null };
    const taken = items[waitingIndex] ?? null;
    if (!taken) return { next: items, taken: null };
    return {
      next: items.filter((_, index) => index !== waitingIndex),
      taken,
    };
  }

  const taken = items.find((item) => item.id === id) ?? null;
  if (!taken || taken.status === "sending") return { next: items, taken: null };
  return { next: items.filter((item) => item.id !== id), taken };
}

export function promoteQueuedMessage(items: QueuedMessage[], id: string): QueuedMessage[] {
  const taken = items.find((item) => item.id === id);
  if (!taken || taken.status === "sending") return items;

  const remainder = items.filter((item) => item.id !== id);
  const sending = remainder.find((item) => item.status === "sending");
  if (sending) {
    return [sending, taken, ...remainder.filter((item) => item.id !== sending.id)];
  }

  return [taken, ...remainder];
}

export function describeQueueItem(item: QueuedMessage): "Sending" | "Failed" | "Queued" {
  if (item.status === "sending") return "Sending";
  if (item.status === "failed") return "Failed";
  return "Queued";
}
