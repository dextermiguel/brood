import { describe, expect, it } from "vitest";

import type { ContextUsageSnapshot, Conversation } from "@/api";
import { contextUsageFor, formatTokenCount } from "./contextUsage";

function conversation(context_usage?: ContextUsageSnapshot): Conversation {
  return {
    archived: false,
    id: "web:test",
    model: "gpt-5.6-sol",
    provider_id: "openai-codex",
    project_id: null,
    title: "Test",
    working_dir: "/tmp",
    messages: [],
    context_usage,
  };
}

describe("contextUsage", () => {
  it("passes through the figures the server reported", () => {
    const usage = contextUsageFor({
      conversation: conversation({
        model: "gpt-5.6-sol",
        limit_tokens: 272_000,
        used_tokens: 150_000,
        remaining_tokens: 122_000,
        ratio: 0.551,
        percent: 55.1,
      }),
    });

    expect(usage).toEqual({
      model: "gpt-5.6-sol",
      limitTokens: 272_000,
      usedTokens: 150_000,
      remainingTokens: 122_000,
      ratio: 0.551,
      percent: 55.1,
    });
  });

  it("reports unknown rather than zero before the server has counted anything", () => {
    const usage = contextUsageFor({ conversation: conversation() });

    expect(usage.model).toBe("gpt-5.6-sol");
    expect(usage.usedTokens).toBeNull();
    expect(usage.limitTokens).toBeNull();
    expect(usage.ratio).toBeNull();
    expect(usage.percent).toBeNull();
  });

  it("keeps a known usage figure alongside an unpublished context window", () => {
    const usage = contextUsageFor({
      conversation: conversation({
        model: "gpt-5.6-sol",
        limit_tokens: null,
        used_tokens: 4200,
        remaining_tokens: null,
        ratio: null,
        percent: null,
      }),
    });

    expect(usage.usedTokens).toBe(4200);
    expect(usage.limitTokens).toBeNull();
    expect(usage.percent).toBeNull();
  });

  it("falls back to the requested model when there is no conversation yet", () => {
    expect(contextUsageFor({ model: "grok-4.5", conversation: null }).model).toBe("grok-4.5");
    expect(contextUsageFor({}).model).toBe("unknown");
  });

  it("formats compact token counts", () => {
    expect(formatTokenCount(12)).toBe("12");
    expect(formatTokenCount(1500)).toBe("1.5k");
    expect(formatTokenCount(12_400)).toBe("12k");
    expect(formatTokenCount(1_250_000)).toBe("1.3M");
  });
});
