import { useCallback, useRef } from "react";

import { cn } from "@/lib/utils";

type ResizeHandleProps = {
  /**
   * Which edge of the resized panel this handle sits on. It sets the drag
   * direction: a handle on a panel's right edge grows the panel as the pointer
   * moves right, while a handle on the left edge grows it as the pointer moves
   * left.
   */
  side: "left" | "right";
  /** Current panel width in pixels, read at the start of each drag. */
  getSize: () => number;
  /** Smallest allowed width; keyboard resizing and drags both respect it. */
  min: number;
  /** Largest allowed width. */
  max: number;
  /** Receives the requested width in pixels; the caller clamps and persists. */
  onResize: (width: number) => void;
  /** Accessible name, e.g. "Resize conversation sidebar". */
  label: string;
  /** Pixels moved per arrow key press. */
  step?: number;
  className?: string;
};

/**
 * A vertical divider the user drags to resize an adjacent panel. It reports a
 * requested width to the caller rather than owning size state, so the same
 * handle drives the sidebar and the code viewer. Pointer capture keeps the drag
 * alive even when the pointer outruns the thin hit target, and arrow keys give
 * a keyboard-only path that mirrors the drag direction.
 */
export function ResizeHandle({
  side,
  getSize,
  min,
  max,
  onResize,
  label,
  step = 16,
  className,
}: ResizeHandleProps) {
  const dragStateRef = useRef<{ pointerId: number; startX: number; startWidth: number } | null>(
    null,
  );

  // A handle on the right edge grows the panel with rightward motion (+1); a
  // left-edge handle grows it with leftward motion (-1).
  const direction = side === "right" ? 1 : -1;

  const onPointerMove = useCallback(
    (event: React.PointerEvent<HTMLDivElement>) => {
      const drag = dragStateRef.current;
      if (!drag || event.pointerId !== drag.pointerId) return;
      const delta = (event.clientX - drag.startX) * direction;
      onResize(drag.startWidth + delta);
    },
    [direction, onResize],
  );

  const endDrag = useCallback((event: React.PointerEvent<HTMLDivElement>) => {
    const drag = dragStateRef.current;
    if (!drag || event.pointerId !== drag.pointerId) return;
    dragStateRef.current = null;
    event.currentTarget.releasePointerCapture?.(drag.pointerId);
  }, []);

  const onPointerDown = useCallback(
    (event: React.PointerEvent<HTMLDivElement>) => {
      // Only respond to the primary button so a right-click menu or middle-click
      // never starts a resize the user cannot see.
      if (event.button !== 0) return;
      event.preventDefault();
      dragStateRef.current = {
        pointerId: event.pointerId,
        startX: event.clientX,
        startWidth: getSize(),
      };
      event.currentTarget.setPointerCapture?.(event.pointerId);
    },
    [getSize],
  );

  const onKeyDown = useCallback(
    (event: React.KeyboardEvent<HTMLDivElement>) => {
      // Left/right always mean the same physical direction; the side only
      // changes which way the panel grows, so fold it in with `direction`.
      let keyDelta = 0;
      if (event.key === "ArrowLeft") keyDelta = -step;
      else if (event.key === "ArrowRight") keyDelta = step;
      else if (event.key === "Home") keyDelta = -(max - min);
      else if (event.key === "End") keyDelta = max - min;
      else return;

      event.preventDefault();
      onResize(getSize() + keyDelta * direction);
    },
    [direction, getSize, max, min, onResize, step],
  );

  return (
    <div
      role="separator"
      aria-orientation="vertical"
      aria-label={label}
      aria-valuemin={min}
      aria-valuemax={max}
      aria-valuenow={getSize()}
      tabIndex={0}
      onPointerDown={onPointerDown}
      onPointerMove={onPointerMove}
      onPointerUp={endDrag}
      onPointerCancel={endDrag}
      onKeyDown={onKeyDown}
      className={cn(
        // A wide, invisible hit area straddling the border makes the thin seam
        // easy to grab; the visible indicator only appears on hover/focus.
        "group/resize absolute inset-y-0 z-30 hidden w-2 cursor-col-resize touch-none select-none md:block",
        "after:absolute after:inset-y-0 after:left-1/2 after:w-px after:-translate-x-1/2 after:bg-transparent after:transition-colors",
        "hover:after:bg-border focus-visible:after:bg-ring focus-visible:outline-none",
        side === "right" ? "-right-1" : "-left-1",
        className,
      )}
    />
  );
}
