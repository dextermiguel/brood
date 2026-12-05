export const DRAFT_STORAGE_KEY = "pilot-drafts";

type DraftMap = Record<string, string>;
type QueuedDraftSave = { key: string; value: string };

const draftSaveQueue: QueuedDraftSave[] = [];
let draftSaveFlushScheduled = false;

function readDrafts(): DraftMap {
  try {
    const raw = window.localStorage.getItem(DRAFT_STORAGE_KEY);
    if (!raw) return {};
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};

    const drafts: DraftMap = {};
    for (const [key, value] of Object.entries(parsed)) {
      if (typeof value === "string" && value.length > 0) drafts[key] = value;
    }
    return drafts;
  } catch {
    return {};
  }
}

function writeDrafts(drafts: DraftMap) {
  try {
    if (Object.keys(drafts).length === 0) {
      window.localStorage.removeItem(DRAFT_STORAGE_KEY);
      return;
    }
    window.localStorage.setItem(DRAFT_STORAGE_KEY, JSON.stringify(drafts));
  } catch {
    // Draft persistence is best-effort when storage is unavailable.
  }
}

function applyDraftSave(drafts: DraftMap, key: string, value: string) {
  if (value.length === 0) {
    delete drafts[key];
  } else {
    drafts[key] = value;
  }
}

function flushDraftSaveQueue() {
  draftSaveFlushScheduled = false;

  while (draftSaveQueue.length > 0) {
    const pending = draftSaveQueue.shift();
    if (!pending) continue;

    const drafts = readDrafts();
    applyDraftSave(drafts, pending.key, pending.value);
    writeDrafts(drafts);
  }
}

function queueDraftSave(key: string, value: string) {
  draftSaveQueue.push({ key, value });
  if (draftSaveFlushScheduled) return;

  draftSaveFlushScheduled = true;
  queueMicrotask(flushDraftSaveQueue);
}

export function conversationDraftKey(conversationId: string) {
  return `conversation:${conversationId}`;
}

export function pendingDraftKey(selection: {
  project_id?: string | null;
  working_dir?: string | null;
}) {
  if (selection.project_id) return `pending:project:${selection.project_id}`;
  if (selection.working_dir) return `pending:dir:${selection.working_dir}`;
  return "pending";
}

export function loadDraft(key: string): string {
  for (let index = draftSaveQueue.length - 1; index >= 0; index -= 1) {
    const pending = draftSaveQueue[index];
    if (pending?.key === key) return pending.value;
  }
  return readDrafts()[key] ?? "";
}

export function saveDraft(key: string, value: string) {
  if (loadDraft(key) === value) return;
  queueDraftSave(key, value);
}

export function clearDraft(key: string) {
  saveDraft(key, "");
}

export function transferDraft(fromKey: string, toKey: string) {
  if (fromKey === toKey) return;

  const value = loadDraft(fromKey);
  if (!value) return;

  if (!loadDraft(toKey)) saveDraft(toKey, value);
  clearDraft(fromKey);
}
