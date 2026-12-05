/**
 * Context accounting as reported on the conversation snapshot.
 *
 * The authoritative figures are `conversation.context` (`Brood.context/0`'s
 * own accounting, forwarded verbatim: used, limit, the compaction threshold,
 * and whether the figure is provider-measured or transcript-estimated).
 * `context_limit` / `input_tokens` are the older, narrower fields and stay
 * as a fallback for a payload that predates them (or a test fixture that
 * only sets those). Nothing here is guessed from the draft: a figure the
 * payload does not carry is `null` — unknown, not zero — and callers must
 * render unknown as unknown.
 */
export type ContextSource = "measured" | "estimated" | "unknown";

export type ContextUsage = {
  model: string;
  limitTokens: number | null;
  usedTokens: number | null;
  remainingTokens: number | null;
  ratio: number | null;
  percent: number | null;
  /** The token count at which the next request compacts, or null if unknown. */
  compactsAt: number | null;
  /** The configured automatic-compaction fraction of the window (0–1), or null if unknown. */
  compactRatio: number | null;
  /** Tokens still available before that threshold, floored at 0. */
  headroomToCompact: number | null;
  /** True once the transcript is over the threshold and due to compact on the next request. */
  compactImminent: boolean;
  /** Whether `usedTokens` is the provider's own measurement or this server's estimate. */
  source: ContextSource;
};

export type ContextAccountingPayload = {
  used?: number | null;
  limit?: number | null;
  headroom?: number | null;
  used_pct?: number | null;
  compacts_at?: number | null;
  compact_ratio?: number | null;
  headroom_to_compact?: number | null;
  compact_imminent?: boolean;
  source?: string;
};

export type ContextUsageSource = {
  model?: string;
  context_limit?: number;
  input_tokens?: number;
  context?: ContextAccountingPayload | null;
};

const UNKNOWN: Omit<ContextUsage, "model"> = {
  limitTokens: null,
  usedTokens: null,
  remainingTokens: null,
  ratio: null,
  percent: null,
  compactsAt: null,
  compactRatio: null,
  headroomToCompact: null,
  compactImminent: false,
  source: "unknown",
};

function asSource(value: string | undefined): ContextSource {
  return value === "measured" || value === "estimated" ? value : "unknown";
}

export function contextUsageFor(input: {
  model?: string;
  conversation?: ContextUsageSource | null;
}): ContextUsage {
  const model = input.conversation?.model || input.model || "unknown";
  const reported = input.conversation;
  if (!reported) return { model, ...UNKNOWN };

  // The full accounting the server actually used to decide compaction. Its
  // `limit` is the real per-model window (catalog or a `/limit` override),
  // never a client-side guess.
  const accounting = reported.context;
  const accountingLimit =
    accounting && typeof accounting.limit === "number" && accounting.limit > 0
      ? accounting.limit
      : null;

  if (accountingLimit != null) {
    const used = typeof accounting!.used === "number" ? accounting!.used : null;
    const ratio = used != null ? Math.max(0, used / accountingLimit) : null;
    const percent =
      typeof accounting!.used_pct === "number"
        ? Math.round(accounting!.used_pct * 10) / 10
        : ratio == null
          ? null
          : Math.round(ratio * 1000) / 10;

    return {
      model,
      limitTokens: accountingLimit,
      usedTokens: used,
      remainingTokens:
        typeof accounting!.headroom === "number"
          ? accounting!.headroom
          : used == null
            ? null
            : Math.max(accountingLimit - used, 0),
      ratio,
      percent,
      compactsAt: typeof accounting!.compacts_at === "number" ? accounting!.compacts_at : null,
      compactRatio:
        typeof accounting!.compact_ratio === "number" ? accounting!.compact_ratio : null,
      headroomToCompact:
        typeof accounting!.headroom_to_compact === "number"
          ? accounting!.headroom_to_compact
          : null,
      compactImminent: accounting!.compact_imminent === true,
      source: asSource(accounting!.source),
    };
  }

  // Fallback: the narrower legacy fields, for a payload from before the
  // `context` object existed.
  const limitTokens =
    typeof reported.context_limit === "number" && reported.context_limit > 0
      ? reported.context_limit
      : null;
  const usedTokens = typeof reported.input_tokens === "number" ? reported.input_tokens : null;

  if (limitTokens == null && usedTokens == null) return { model, ...UNKNOWN };

  const remainingTokens =
    usedTokens != null && limitTokens != null ? Math.max(limitTokens - usedTokens, 0) : null;
  const ratio =
    usedTokens != null && limitTokens != null && limitTokens > 0 ? usedTokens / limitTokens : null;
  const percent = ratio == null ? null : Math.round(ratio * 1000) / 10;

  return {
    model,
    limitTokens,
    usedTokens,
    remainingTokens,
    ratio,
    percent,
    compactsAt: null,
    compactRatio: null,
    headroomToCompact: null,
    compactImminent: false,
    source: "unknown",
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

export function formatContextUsage(usage: ContextUsage): string {
  if (usage.usedTokens == null && usage.limitTokens == null) return "context unknown";
  const used = usage.usedTokens == null ? "—" : formatTokenCount(usage.usedTokens);
  const limit = usage.limitTokens == null ? "—" : formatTokenCount(usage.limitTokens);
  return `${used} / ${limit}`;
}
