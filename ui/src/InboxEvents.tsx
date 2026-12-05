import { Bot, SendHorizontal } from "lucide-react";

import type { InboxEvent } from "@/api";

type InboxEventsProps = {
  items: InboxEvent[];
};

function label(kind: string): string {
  switch (kind) {
    case "user_steer":
      return "Steering queued";
    case "process_completed":
      return "Background update queued";
    case "remote_job_completed":
      return "Remote job update queued";
    default:
      return "Update queued";
  }
}

export function InboxEvents({ items }: InboxEventsProps) {
  if (items.length === 0) return null;

  return (
    <section
      data-slot="inbox-events"
      aria-label="Steering and background updates pending"
      className="mb-3 overflow-hidden rounded-xl border border-sky-500/35 bg-sky-500/5"
    >
      <div className="flex items-center justify-between gap-3 border-b border-sky-500/20 bg-sky-500/10 px-3 py-2 text-sky-950 dark:text-sky-100">
        <p className="flex min-w-0 items-center gap-2 text-xs font-medium">
          <SendHorizontal
            className="size-3.5 shrink-0 text-sky-600 dark:text-sky-400"
            aria-hidden="true"
          />
          <span>Steering / background updates will be delivered at the next safe point.</span>
        </p>
        <span
          aria-label={`${items.length} pending ${items.length === 1 ? "update" : "updates"}`}
          className="shrink-0 bg-sky-500/15 px-2 py-0.5 label-mono text-sky-800 dark:text-sky-200"
        >
          {items.length}
        </span>
      </div>
      <ol className="divide-y divide-sky-500/15">
        {items.map((item) => (
          <li key={item.id} className="flex items-start gap-2 px-3 py-2.5">
            <Bot
              className="mt-0.5 size-4 shrink-0 text-sky-700 dark:text-sky-300"
              aria-hidden="true"
            />
            <div className="min-w-0 flex-1">
              <p className="mb-1 label-mono text-sky-800 dark:text-sky-200">{label(item.kind)}</p>
              <p className="whitespace-pre-wrap break-words text-sm leading-5 text-foreground">
                {item.text}
              </p>
            </div>
          </li>
        ))}
      </ol>
    </section>
  );
}
