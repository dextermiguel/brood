import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

import { ResizeHandle } from "@/components/ui/resize-handle";

function setup(overrides: Partial<Parameters<typeof ResizeHandle>[0]> = {}) {
  const onResize = vi.fn();
  render(
    <ResizeHandle
      side="right"
      getSize={() => 300}
      min={200}
      max={480}
      onResize={onResize}
      label="Resize panel"
      {...overrides}
    />,
  );
  return { onResize, handle: screen.getByRole("separator", { name: "Resize panel" }) };
}

describe("ResizeHandle", () => {
  it("reports width growing with rightward drag on a right-edge handle", () => {
    const { onResize, handle } = setup();

    fireEvent.pointerDown(handle, { button: 0, pointerId: 1, clientX: 100 });
    fireEvent.pointerMove(handle, { pointerId: 1, clientX: 140 });

    // Started at 300, pointer moved +40, right-edge handle grows with the motion.
    expect(onResize).toHaveBeenLastCalledWith(340);
  });

  it("inverts the drag direction for a left-edge handle", () => {
    const { onResize, handle } = setup({ side: "left" });

    fireEvent.pointerDown(handle, { button: 0, pointerId: 1, clientX: 100 });
    fireEvent.pointerMove(handle, { pointerId: 1, clientX: 140 });

    // A left-edge handle shrinks when the pointer moves right.
    expect(onResize).toHaveBeenLastCalledWith(260);
  });

  it("ignores moves after the drag ends", () => {
    const { onResize, handle } = setup();

    fireEvent.pointerDown(handle, { button: 0, pointerId: 1, clientX: 100 });
    fireEvent.pointerUp(handle, { pointerId: 1, clientX: 120 });
    onResize.mockClear();
    fireEvent.pointerMove(handle, { pointerId: 1, clientX: 200 });

    expect(onResize).not.toHaveBeenCalled();
  });

  it("does not start a drag for non-primary buttons", () => {
    const { onResize, handle } = setup();

    fireEvent.pointerDown(handle, { button: 2, pointerId: 1, clientX: 100 });
    fireEvent.pointerMove(handle, { pointerId: 1, clientX: 200 });

    expect(onResize).not.toHaveBeenCalled();
  });

  it("nudges width with arrow keys in the handle's grow direction", () => {
    const { onResize, handle } = setup({ step: 16 });

    fireEvent.keyDown(handle, { key: "ArrowRight" });
    expect(onResize).toHaveBeenLastCalledWith(316);

    fireEvent.keyDown(handle, { key: "ArrowLeft" });
    expect(onResize).toHaveBeenLastCalledWith(284);
  });

  it("exposes the current size and bounds to assistive tech", () => {
    const { handle } = setup();

    expect(handle).toHaveAttribute("aria-valuenow", "300");
    expect(handle).toHaveAttribute("aria-valuemin", "200");
    expect(handle).toHaveAttribute("aria-valuemax", "480");
    expect(handle).toHaveAttribute("aria-orientation", "vertical");
  });
});
