import { Bot, GripVertical, LoaderCircle, SendHorizontal, X } from "lucide-react";
import { type DragEvent, useState } from "react";

import type { InboxEvent } from "@/api";
import { describeQueueItem, type QueuedMessage } from "@/messageQueue";

type QueuedMessagesProps = {
  items: QueuedMessage[];
  onReorder: (order: string[]) => void;
  onRemove: (id: string) => void;
  onSteer: (id: string) => void;
  busy?: boolean;
  inboxEvents?: InboxEvent[];
};

function eventLabel(kind: string): string {
  switch (kind) {
    case "user_steer":
      return "Steering update";
    case "process_completed":
      return "Background update";
    case "remote_job_completed":
      return "Remote job update";
    default:
      return "Pending update";
  }
}

function orderAfterDrop(items: QueuedMessage[], activeId: string, overId: string): string[] {
  const ids = items.map((item) => item.id);
  const from = ids.indexOf(activeId);
  const to = ids.indexOf(overId);
  if (from < 0 || to < 0 || from === to) return ids;
  const next = [...ids];
  const [moved] = next.splice(from, 1);
  next.splice(to, 0, moved);
  return next;
}

export function QueuedMessages({
  items,
  onReorder,
  onRemove,
  onSteer,
  busy = false,
  inboxEvents = [],
}: QueuedMessagesProps) {
  const [dragId, setDragId] = useState<string | null>(null);
  const [overId, setOverId] = useState<string | null>(null);

  if (items.length === 0 && inboxEvents.length === 0) return null;

  const messageCountLabel = `${items.length} queued ${items.length === 1 ? "message" : "messages"}`;
  const updateCountLabel = `${inboxEvents.length} pending ${inboxEvents.length === 1 ? "update" : "updates"}`;

  return (
    <section
      data-slot="queued-messages"
      aria-label="Queued messages"
      className="mb-2 overflow-hidden rounded-lg border border-foreground/20 bg-card text-foreground"
    >
      {inboxEvents.length > 0 ? (
        <ol aria-label={updateCountLabel} className="divide-y divide-border">
          {inboxEvents.map((item) => (
            <li key={item.id} className="flex items-start gap-2 px-3 py-2">
              <Bot className="mt-0.5 size-3.5 shrink-0 text-muted-foreground" aria-hidden="true" />
              <div className="min-w-0 flex-1">
                <p className="label-mono text-muted-foreground">{eventLabel(item.kind)}</p>
                <p className="mt-0.5 whitespace-pre-wrap break-words text-sm leading-5">
                  {item.text}
                </p>
              </div>
            </li>
          ))}
        </ol>
      ) : null}

      {items.length > 0 ? (
        <ol
          aria-label={messageCountLabel}
          className={
            inboxEvents.length > 0
              ? "divide-y divide-border border-t border-border"
              : "divide-y divide-border"
          }
        >
          {items.map((item, index) => {
            const status = describeQueueItem(item);
            const disabled = busy || status === "Sending";
            const number = index + 1;

            return (
              <li
                key={item.id}
                draggable={!disabled}
                data-dragging={dragId === item.id ? "true" : undefined}
                data-drop-target={overId === item.id ? "true" : undefined}
                onDragStart={(event: DragEvent<HTMLLIElement>) => {
                  event.dataTransfer.setData("text/plain", item.id);
                  event.dataTransfer.effectAllowed = "move";
                  setDragId(item.id);
                }}
                onDragOver={(event: DragEvent<HTMLLIElement>) => {
                  event.preventDefault();
                  event.dataTransfer.dropEffect = "move";
                  if (overId !== item.id) setOverId(item.id);
                }}
                onDrop={(event: DragEvent<HTMLLIElement>) => {
                  event.preventDefault();
                  const activeId = event.dataTransfer.getData("text/plain");
                  onReorder(orderAfterDrop(items, activeId, item.id));
                  setDragId(null);
                  setOverId(null);
                }}
                onDragEnd={() => {
                  setDragId(null);
                  setOverId(null);
                }}
                className="flex flex-col gap-2 px-2.5 py-2 hover:bg-foreground/5 data-[dragging=true]:opacity-50 sm:flex-row sm:items-center"
              >
                <div className="flex min-w-0 flex-1 items-start gap-2">
                  <span
                    aria-hidden="true"
                    className="mt-0.5 shrink-0 text-muted-foreground"
                    data-slot="queue-drag-handle"
                  >
                    <GripVertical className="size-3.5" />
                  </span>
                  <p className="min-w-0 flex-1 whitespace-pre-wrap break-words text-sm leading-5">
                    {item.text}
                  </p>
                </div>

                <div className="flex w-full shrink-0 items-center justify-end gap-1 sm:w-auto">
                  <span className="inline-flex items-center gap-1 text-muted-foreground">
                    <SendHorizontal className="size-3 shrink-0" aria-hidden="true" />
                    <span className="label-mono">#{number}</span>
                    {status !== "Queued" ? (
                      <span className="inline-flex items-center gap-1 label-mono">
                        {status === "Sending" ? (
                          <LoaderCircle className="size-3 animate-spin" aria-hidden="true" />
                        ) : null}
                        {status}
                      </span>
                    ) : null}
                  </span>
                  <button
                    type="button"
                    aria-label={`Send queued message ${number} now`}
                    disabled={disabled}
                    onClick={() => onSteer(item.id)}
                    className="rounded-md p-1 text-muted-foreground hover:bg-foreground/8 hover:text-foreground disabled:opacity-40"
                  >
                    <SendHorizontal className="size-3.5" />
                  </button>
                  <button
                    type="button"
                    aria-label={`Remove queued message ${number}`}
                    disabled={disabled}
                    onClick={() => onRemove(item.id)}
                    className="rounded-md p-1 text-muted-foreground hover:bg-foreground/8 hover:text-foreground disabled:opacity-40"
                  >
                    <X className="size-3.5" />
                  </button>
                </div>
              </li>
            );
          })}
        </ol>
      ) : null}
    </section>
  );
}
