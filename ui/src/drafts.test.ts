import { afterEach, describe, expect, it, vi } from "vitest";

import {
  clearDraft,
  conversationDraftKey,
  DRAFT_STORAGE_KEY,
  loadDraft,
  pendingDraftKey,
  saveDraft,
  transferDraft,
} from "./drafts";

describe("drafts", () => {
  afterEach(() => {
    window.localStorage.clear();
  });

  it("queues every update in order and exposes the latest value immediately", async () => {
    const storageWrite = vi.spyOn(Storage.prototype, "setItem");
    const key = conversationDraftKey("web:queued");

    saveDraft(key, "H");
    saveDraft(key, "He");
    saveDraft(key, "Hello");

    expect(loadDraft(key)).toBe("Hello");
    expect(storageWrite).not.toHaveBeenCalled();

    await Promise.resolve();

    expect(storageWrite.mock.calls.map(([, value]) => JSON.parse(value as string)[key])).toEqual([
      "H",
      "He",
      "Hello",
    ]);
    expect(loadDraft(key)).toBe("Hello");
  });

  it("stores and clears draft text by key", async () => {
    saveDraft(conversationDraftKey("web:first"), "Hello");
    expect(loadDraft(conversationDraftKey("web:first"))).toBe("Hello");
    await Promise.resolve();
    expect(JSON.parse(window.localStorage.getItem(DRAFT_STORAGE_KEY) ?? "{}")).toEqual({
      "conversation:web:first": "Hello",
    });

    clearDraft(conversationDraftKey("web:first"));
    expect(loadDraft(conversationDraftKey("web:first"))).toBe("");
    await Promise.resolve();
    expect(window.localStorage.getItem(DRAFT_STORAGE_KEY)).toBeNull();
  });

  it("transfers a draft onto another key without clobbering existing text", () => {
    saveDraft(pendingDraftKey({}), "Pending");
    transferDraft(pendingDraftKey({}), conversationDraftKey("web:blank"));

    expect(loadDraft(pendingDraftKey({}))).toBe("");
    expect(loadDraft(conversationDraftKey("web:blank"))).toBe("Pending");

    saveDraft(pendingDraftKey({}), "Newer pending");
    saveDraft(conversationDraftKey("web:blank"), "Existing blank");
    transferDraft(pendingDraftKey({}), conversationDraftKey("web:blank"));

    expect(loadDraft(conversationDraftKey("web:blank"))).toBe("Existing blank");
    expect(loadDraft(pendingDraftKey({}))).toBe("");
  });
});
