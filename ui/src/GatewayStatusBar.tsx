import { useState } from "react";

export function GatewayStatusBar({
  connected,
  streamReady,
}: {
  connected: boolean;
  streamReady: boolean;
}) {
  const [open, setOpen] = useState(false);

  return (
    <div
      data-slot="gateway-status-bar"
      className="flex h-6 shrink-0 items-center gap-3 border-t border-border/60 bg-sidebar px-3 text-[11px] leading-none text-muted-foreground"
    >
      <div
        className="relative"
        onMouseEnter={() => setOpen(true)}
        onMouseLeave={() => setOpen(false)}
      >
        <button
          type="button"
          aria-expanded={open}
          aria-haspopup="dialog"
          aria-label="Gateway status"
          onFocus={() => setOpen(true)}
          onBlur={(event) => {
            if (!event.currentTarget.parentElement?.contains(event.relatedTarget)) setOpen(false);
          }}
          className="flex items-center gap-1.5 rounded px-1 py-0.5 outline-none hover:bg-sidebar-accent focus-visible:ring-1 focus-visible:ring-ring"
        >
          <span
            aria-hidden="true"
            className={`inline-block size-1.5 rounded-full ${connected ? "bg-emerald-500" : "bg-destructive"}`}
          />
          {connected ? "Gateway" : "Gateway offline"}
        </button>

        {open ? (
          <div
            role="dialog"
            aria-label="Gateway status details"
            className="absolute bottom-6 left-0 z-50 w-72 rounded-xl border border-border bg-popover p-3 text-popover-foreground shadow-xl"
          >
            <div className="flex items-start justify-between gap-3">
              <div>
                <p className="font-medium">Gateway</p>
                <p className="mt-1 text-xs text-muted-foreground">
                  {connected ? "Connected to the local gateway." : "The gateway is unavailable."}
                </p>
              </div>
              <span
                className={`mt-1 size-2 rounded-full ${connected ? "bg-emerald-500" : "bg-destructive"}`}
              />
            </div>
          </div>
        ) : null}
      </div>

      <span className="flex items-center gap-1.5">
        <span
          aria-label={streamReady ? "Stream connected" : "Stream disconnected"}
          className={`inline-block size-1.5 rounded-full ${streamReady ? "bg-emerald-500" : "bg-yellow-500"}`}
        />
        {streamReady ? "Stream" : "Stream connecting"}
      </span>
    </div>
  );
}
