import { describe, expect, it } from "vitest";
import { contextUsageFor, formatContextUsage, formatTokenCount } from "./context-usage";

describe("contextUsage", () => {
  it("passes through the figures the conversation payload already carries", () => {
    const usage = contextUsageFor({
      conversation: {
        model: "grok-4.6",
        context_limit: 200_000,
        input_tokens: 25_000,
      },
    });

    expect(usage).toEqual({
      model: "grok-4.6",
      limitTokens: 200_000,
      usedTokens: 25_000,
      remainingTokens: 175_000,
      ratio: 0.125,
      percent: 12.5,
      compactsAt: null,
      compactRatio: null,
      headroomToCompact: null,
      compactImminent: false,
      source: "unknown",
    });
    expect(formatContextUsage(usage)).toBe("25k / 200k");
  });

  it("reports unknown rather than zero before the server has counted anything", () => {
    const usage = contextUsageFor({ conversation: { model: "grok-4.6" } });

    expect(usage.model).toBe("grok-4.6");
    expect(usage.usedTokens).toBeNull();
    expect(usage.limitTokens).toBeNull();
    expect(usage.ratio).toBeNull();
    expect(usage.percent).toBeNull();
    expect(usage.source).toBe("unknown");
    expect(formatContextUsage(usage)).toBe("context unknown");
  });

  it("keeps a known usage figure alongside an unpublished context window", () => {
    const usage = contextUsageFor({
      conversation: { model: "grok-4.6", input_tokens: 4200 },
    });

    expect(usage.usedTokens).toBe(4200);
    expect(usage.limitTokens).toBeNull();
    expect(usage.percent).toBeNull();
    expect(formatContextUsage(usage)).toBe("4.2k / —");
  });

  it("falls back to the requested model when there is no conversation yet", () => {
    expect(contextUsageFor({ model: "grok-4.6", conversation: null }).model).toBe("grok-4.6");
    expect(contextUsageFor({}).model).toBe("unknown");
  });

  it("formats compact token counts", () => {
    expect(formatTokenCount(12)).toBe("12");
    expect(formatTokenCount(1500)).toBe("1.5k");
    expect(formatTokenCount(12_400)).toBe("12k");
    expect(formatTokenCount(1_250_000)).toBe("1.3M");
  });

  it("prefers the genuine server accounting (Brood.context/0's own report) over the legacy fields when both are present", () => {
    const usage = contextUsageFor({
      conversation: {
        model: "claude-sonnet-5",
        context_limit: 1,
        input_tokens: 1,
        context: {
          used: 340_000,
          limit: 1_000_000,
          headroom: 660_000,
          used_pct: 34,
          compacts_at: 900_000,
          compact_ratio: 0.9,
          headroom_to_compact: 560_000,
          compact_imminent: false,
          source: "measured",
        },
      },
    });

    expect(usage.usedTokens).toBe(340_000);
    expect(usage.limitTokens).toBe(1_000_000);
    expect(usage.remainingTokens).toBe(660_000);
    expect(usage.percent).toBe(34);
    expect(usage.compactsAt).toBe(900_000);
    expect(usage.compactRatio).toBe(0.9);
    expect(usage.headroomToCompact).toBe(560_000);
    expect(usage.compactImminent).toBe(false);
    expect(usage.source).toBe("measured");
    expect(formatContextUsage(usage)).toBe("340k / 1M");
  });

  it("carries the compaction threshold and an estimated source when the provider has not measured a turn yet", () => {
    const usage = contextUsageFor({
      conversation: {
        model: "grok-4.6",
        context: {
          used: 12_000,
          limit: 500_000,
          used_pct: 2.4,
          compacts_at: 450_000,
          compact_imminent: false,
          source: "estimated",
        },
      },
    });

    expect(usage.source).toBe("estimated");
    expect(usage.compactsAt).toBe(450_000);
    expect(usage.percent).toBe(2.4);
  });

  it("flags imminent compaction from the accounting object rather than inferring it from percent", () => {
    const usage = contextUsageFor({
      conversation: {
        model: "grok-4.6",
        context: {
          used: 460_000,
          limit: 500_000,
          used_pct: 92,
          compacts_at: 450_000,
          headroom_to_compact: 0,
          compact_imminent: true,
          source: "measured",
        },
      },
    });

    expect(usage.compactImminent).toBe(true);
    expect(usage.headroomToCompact).toBe(0);
  });

  it("treats a context object with no positive limit as absent, falling back to the legacy fields", () => {
    const usage = contextUsageFor({
      conversation: {
        model: "grok-4.6",
        context_limit: 200_000,
        input_tokens: 5_000,
        context: { used: 5_000, limit: 0, source: "measured" },
      },
    });

    expect(usage.limitTokens).toBe(200_000);
    expect(usage.usedTokens).toBe(5_000);
    expect(usage.source).toBe("unknown");
  });
});
