import type { Conversation } from "@/api";

/**
 * Context accounting as reported by the server.
 *
 * Every figure originates from the provider: the token count it reported for
 * the most recent completed step, and the context window it published for the
 * model. Nothing here is estimated, so a figure the server could not establish
 * is `null` — "unknown", not zero. Callers must render unknown as unknown
 * rather than substituting a guess.
 *
 * Because usage describes the last completed step, it does not move while a
 * response streams or while a draft is being typed. It settles when the turn
 * does.
 */
export type ContextUsage = {
  model: string;
  limitTokens: number | null;
  usedTokens: number | null;
  remainingTokens: number | null;
  ratio: number | null;
  percent: number | null;
};

const UNKNOWN: Omit<ContextUsage, "model"> = {
  limitTokens: null,
  usedTokens: null,
  remainingTokens: null,
  ratio: null,
  percent: null,
};

export function contextUsageFor(input: {
  model?: string;
  conversation?: Conversation | null;
}): ContextUsage {
  const reported = input.conversation?.context_usage;
  const model = reported?.model || input.model || input.conversation?.model || "unknown";

  if (!reported) return { model, ...UNKNOWN };

  return {
    model,
    limitTokens: reported.limit_tokens,
    usedTokens: reported.used_tokens,
    remainingTokens: reported.remaining_tokens,
    ratio: reported.ratio,
    percent: reported.percent,
  };
}

export function formatTokenCount(value: number): string {
  if (value >= 1_000_000) {
    const millions = value / 1_000_000;
    return `${millions >= 10 ? Math.round(millions) : Math.round(millions * 10) / 10}M`;
  }
  if (value >= 10_000) return `${Math.round(value / 1000)}k`;
  if (value >= 1000) return `${Math.round(value / 100) / 10}k`;
  return String(value);
}
