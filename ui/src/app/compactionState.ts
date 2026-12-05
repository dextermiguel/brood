/**
 * A compaction indicator belongs only to a persisted conversation whose id
 * matches the action currently in progress. `null` is absence, not an id: a
 * fresh draft has no selected id and must not match an idle compaction state.
 */
export function isConversationCompacting(
  compactingConversationId: string | null,
  selectedConversationId: string | null,
): boolean {
  return compactingConversationId !== null && compactingConversationId === selectedConversationId;
}
