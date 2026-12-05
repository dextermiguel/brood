import { Minimize2 } from "lucide-react";
import { Popover } from "radix-ui";

import { Button } from "@/components/ui/button";
import type { ContextUsage } from "@/contextUsage";
import { formatTokenCount } from "@/contextUsage";
import { cn } from "@/lib/utils";

function usageTone(percent: number): "ok" | "warn" | "critical" {
  if (percent >= 90) return "critical";
  if (percent >= 70) return "warn";
  return "ok";
}

function toneClass(tone: "ok" | "warn" | "critical") {
  switch (tone) {
    case "critical":
      return "text-destructive";
    case "warn":
      return "text-amber-500 dark:text-amber-400";
    default:
      return "text-primary";
  }
}

export function ContextUsageRing({
  usage,
  className,
  canCompact = false,
  compacting = false,
  onCompact,
}: {
  usage: ContextUsage;
  className?: string;
  canCompact?: boolean;
  compacting?: boolean;
  onCompact?: () => void | Promise<void>;
}) {
  const size = 28;
  const stroke = 3;
  const radius = (size - stroke) / 2;
  const circumference = 2 * Math.PI * radius;
  // Usage is unknown until the provider reports a completed step. Render that
  // as an empty ring rather than inventing a number to fill it with.
  const known = usage.percent != null && usage.ratio != null;
  const percent = usage.percent ?? 0;
  const progress = Math.max(0, Math.min(usage.ratio ?? 0, 1));
  const dashOffset = circumference * (1 - progress);
  const tone = usageTone(percent);
  const label = known ? `${percent}% context used` : "not yet reported";

  return (
    <Popover.Root>
      <Popover.Trigger asChild>
        <button
          type="button"
          aria-label={`Context usage ${label}`}
          className={cn(
            "flex size-8 items-center justify-center rounded-full text-muted-foreground transition-colors hover:bg-accent hover:text-foreground data-[state=open]:bg-accent data-[state=open]:text-foreground",
            className,
          )}
        >
          <span className="relative inline-flex size-7 items-center justify-center">
            <svg
              width={size}
              height={size}
              viewBox={`0 0 ${size} ${size}`}
              className="-rotate-90"
              aria-hidden="true"
            >
              <circle
                cx={size / 2}
                cy={size / 2}
                r={radius}
                fill="none"
                stroke="currentColor"
                strokeWidth={stroke}
                className="text-muted/70"
              />
              <circle
                cx={size / 2}
                cy={size / 2}
                r={radius}
                fill="none"
                stroke="currentColor"
                strokeWidth={stroke}
                strokeLinecap="round"
                strokeDasharray={circumference}
                strokeDashoffset={dashOffset}
                className={cn("transition-[stroke-dashoffset] duration-300", toneClass(tone))}
              />
            </svg>
            <span className={cn("label-mono absolute tabular-nums leading-none", toneClass(tone))}>
              {!known ? "–" : percent >= 100 ? "!" : Math.round(percent)}
            </span>
          </span>
        </button>
      </Popover.Trigger>

      <Popover.Portal>
        <Popover.Content
          side="top"
          align="end"
          sideOffset={8}
          aria-label="Context usage details"
          className="z-[80] w-[min(92vw,19rem)] rounded-xl border border-border/80 bg-popover p-3 text-popover-foreground shadow-xl outline-none"
        >
          <div className="space-y-3">
            <div className="flex items-start justify-between gap-3">
              <div className="min-w-0">
                <p className="text-sm font-medium text-foreground">Context usage</p>
                <p className="meta-mono truncate">{usage.model}</p>
              </div>
              <p className={cn("text-sm font-semibold tabular-nums", toneClass(tone))}>
                {known ? `${percent}%` : "—"}
              </p>
            </div>

            {known ? (
              <div className="space-y-1.5">
                <div className="h-1.5 overflow-hidden rounded-full bg-muted">
                  <div
                    className={cn("h-full rounded-full transition-all duration-300", {
                      "bg-primary": tone === "ok",
                      "bg-amber-500": tone === "warn",
                      "bg-destructive": tone === "critical",
                    })}
                    style={{ width: `${Math.min(100, percent)}%` }}
                  />
                </div>
                <div className="flex justify-between gap-3 text-xs tabular-nums text-muted-foreground">
                  <span>
                    {usage.usedTokens == null ? "—" : formatTokenCount(usage.usedTokens)} used
                  </span>
                  <span>
                    {usage.remainingTokens == null ? "—" : formatTokenCount(usage.remainingTokens)}{" "}
                    available
                  </span>
                </div>
              </div>
            ) : null}

            {onCompact ? (
              <div className="space-y-1.5 border-t border-border/70 pt-3">
                <Button
                  type="button"
                  size="sm"
                  className="w-full"
                  disabled={!canCompact || compacting}
                  onClick={() => void onCompact()}
                >
                  <Minimize2 className={compacting ? "animate-pulse" : ""} />
                  {compacting ? "Compacting…" : "Compact conversation"}
                </Button>
                <p className="text-xs leading-relaxed text-muted-foreground">
                  Summarizes older context to make room. The full transcript stays visible.
                </p>
              </div>
            ) : null}

            <p className="text-xs leading-relaxed text-muted-foreground">
              {known
                ? "Counted by the provider for the last completed response, so it settles when a turn ends."
                : "The provider reports token use when a response completes. Nothing has been counted for this conversation yet."}
            </p>
          </div>
        </Popover.Content>
      </Popover.Portal>
    </Popover.Root>
  );
}
