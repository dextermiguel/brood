import { describe, expect, it } from "vitest";

import { isConversationCompacting } from "@/app/compactionState";

describe("isConversationCompacting", () => {
  it("does not mistake a fresh draft for an idle compaction", () => {
    expect(isConversationCompacting(null, null)).toBe(false);
  });

  it("matches only the persisted conversation that started compaction", () => {
    expect(isConversationCompacting("conversation:one", "conversation:one")).toBe(true);
    expect(isConversationCompacting("conversation:one", "conversation:two")).toBe(false);
  });
});
