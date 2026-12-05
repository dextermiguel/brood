import type { ConversationSummary } from "@/api";

const STORAGE_KEY = "pilot:assistant-read-state:v1";

export type AssistantReadState = Record<string, string | null>;

export function unreadAssistantMessage(
  readState: AssistantReadState,
  conversation: ConversationSummary,
  initialized: boolean,
) {
  // A response still in flight is progress, not a finished message the user
  // needs to catch up on. Show the running spinner instead of an unread dot.
  if (conversation.running) return false;

  const latest = conversation.last_assistant_message_id;
  if (!latest || !initialized) return false;
  // No saved value after initialization means the conversation appeared later
  // (for example from Telegram) and its assistant message has not been opened
  // in this browser.
  const seen = readState[conversation.id];
  return seen === undefined || seen !== latest;
}

export function loadAssistantReadState(): AssistantReadState | null {
  if (typeof window === "undefined") return null;

  try {
    const value = window.localStorage.getItem(STORAGE_KEY);
    if (!value) return null;
    const parsed = JSON.parse(value);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};

    return Object.fromEntries(
      Object.entries(parsed).filter(
        (entry): entry is [string, string | null] =>
          typeof entry[0] === "string" && (typeof entry[1] === "string" || entry[1] === null),
      ),
    );
  } catch {
    return null;
  }
}

export function saveAssistantReadState(state: AssistantReadState) {
  if (typeof window === "undefined") return;

  try {
    window.localStorage.setItem(STORAGE_KEY, JSON.stringify(state));
  } catch {
    // Read state is a convenience. A disabled or full storage area must not
    // interfere with receiving messages.
  }
}

export function markConversationRead(
  readState: AssistantReadState,
  conversations: ConversationSummary[],
  conversationId: string,
  assistantMessageId?: string | null,
) {
  const conversation = conversations.find((item) => item.id === conversationId);
  if (!conversation && assistantMessageId === undefined) return;
  readState[conversationId] = assistantMessageId ?? conversation?.last_assistant_message_id ?? null;
}
