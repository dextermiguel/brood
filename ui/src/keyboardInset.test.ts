import { describe, expect, it } from "vitest";

import { calculateKeyboardInset } from "./keyboardInset";

describe("calculateKeyboardInset", () => {
  it("returns the obscured bottom edge while an editor is focused", () => {
    expect(
      calculateKeyboardInset({
        layoutHeight: 800,
        visualHeight: 470,
        visualOffsetTop: 0,
        editableFocused: true,
      }),
    ).toBe(330);
  });

  it("does not treat ordinary browser chrome as a keyboard", () => {
    expect(
      calculateKeyboardInset({
        layoutHeight: 800,
        visualHeight: 740,
        visualOffsetTop: 0,
        editableFocused: false,
      }),
    ).toBe(0);
  });

  it("accounts for a visual viewport shifted down from the layout viewport", () => {
    expect(
      calculateKeyboardInset({
        layoutHeight: 800,
        visualHeight: 500,
        visualOffsetTop: 50,
        editableFocused: true,
      }),
    ).toBe(250);
  });
});
