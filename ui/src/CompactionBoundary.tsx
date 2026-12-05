import { ChevronRight, GitBranch, Minimize2 } from "lucide-react";
import { useState } from "react";

import { Markdown } from "@/Markdown";

export function CompactionBoundary({
  kind,
  summary,
  earlierMessageCount,
}: {
  kind: string;
  summary: string | null;
  earlierMessageCount: number;
}) {
  const [open, setOpen] = useState(false);
  const compacted = kind === "compaction";
  const label = compacted ? "Context compacted" : "Response regenerated from here";
  const Icon = compacted ? Minimize2 : GitBranch;

  return (
    <section
      aria-label={label}
      className="rounded-xl border border-border/70 bg-muted/35 px-3 py-2.5 text-sm text-muted-foreground"
    >
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen((current) => !current)}
        className="flex w-full items-center gap-2 text-left transition-colors hover:text-foreground"
      >
        <Icon className="size-3.5 shrink-0" />
        <span className="min-w-0 flex-1 font-medium text-foreground/80">{label}</span>
        {earlierMessageCount > 0 ? (
          <span className="text-xs tabular-nums">{earlierMessageCount} earlier items</span>
        ) : null}
        <ChevronRight
          className={`size-3.5 shrink-0 transition-transform ${open ? "rotate-90" : ""}`}
        />
      </button>
      {open ? (
        <div className="mt-2 border-t border-border/60 pt-2 text-sm leading-6">
          {summary ? (
            <Markdown>{summary}</Markdown>
          ) : (
            <p>The thread continues on a new immutable branch.</p>
          )}
        </div>
      ) : null}
    </section>
  );
}
