import { describe, expect, it } from "vitest";

import {
  acknowledgeQueuedMessage,
  createQueuedMessage,
  describeQueueItem,
  promoteQueuedMessage,
  removeQueuedMessage,
  removeStartedQueuedMessage,
  reorderQueuedMessages,
  takeQueuedMessage,
  updateQueuedMessageStatus,
} from "./messageQueue";

describe("messageQueue", () => {
  it("acknowledges a queued submission even if an earlier event removed its optimistic row", () => {
    const sending = createQueuedMessage("follow up", "local_1", "sending");

    expect(acknowledgeQueuedMessage([sending], "follow up", "local_1", 100)).toEqual([
      { ...sending, status: "queued" },
    ]);
    expect(acknowledgeQueuedMessage([], "follow up", "local_1", 100)).toEqual([
      {
        id: "local_1",
        text: "follow up",
        status: "queued",
        optimistic: true,
        createdAt: 100,
      },
    ]);
  });

  it("reorders queued messages by id and keeps sending items pinned", () => {
    const items = [
      createQueuedMessage("one", "1"),
      createQueuedMessage("two", "2"),
      createQueuedMessage("three", "3"),
    ];

    expect(reorderQueuedMessages(items, "3", "1").map((item) => item.id)).toEqual(["3", "1", "2"]);
    expect(reorderQueuedMessages(items, "1", "3").map((item) => item.id)).toEqual(["2", "3", "1"]);
    expect(reorderQueuedMessages(items, "2", "2")).toEqual(items);

    const withSending = [
      createQueuedMessage("sending", "s", "sending"),
      createQueuedMessage("two", "2"),
      createQueuedMessage("three", "3"),
    ];
    expect(reorderQueuedMessages(withSending, "3", "s")).toEqual(withSending);
    expect(reorderQueuedMessages(withSending, "s", "3")).toEqual(withSending);
  });

  it("removes, updates, promotes, and takes queued messages", () => {
    const items = [createQueuedMessage("one", "1"), createQueuedMessage("two", "2")];

    expect(removeQueuedMessage(items, "1").map((item) => item.text)).toEqual(["two"]);
    expect(updateQueuedMessageStatus(items, "1", "sending")[0]?.status).toBe("sending");
    expect(promoteQueuedMessage(items, "2").map((item) => item.id)).toEqual(["2", "1"]);

    expect(takeQueuedMessage(items).taken?.text).toBe("one");
    expect(takeQueuedMessage(items).next.map((item) => item.id)).toEqual(["2"]);
    expect(takeQueuedMessage(items, "2").taken?.text).toBe("two");
    expect(takeQueuedMessage(items, "missing").taken).toBeNull();
  });

  it("removes the consumed head when its user message starts", () => {
    const items = [createQueuedMessage("first", "1"), createQueuedMessage("second", "2")];

    expect(removeStartedQueuedMessage(items, "first")).toEqual([items[1]]);
    expect(removeStartedQueuedMessage(items, "second")).toBe(items);
    expect(removeStartedQueuedMessage([], "first")).toEqual([]);
  });

  it("labels queue item status for the UI without a redundant next row", () => {
    const items = [
      createQueuedMessage("sending", "s", "sending"),
      createQueuedMessage("first queued", "n"),
      createQueuedMessage("later", "l"),
      createQueuedMessage("failed", "f", "failed"),
    ];

    expect(describeQueueItem(items[0]!)).toBe("Sending");
    expect(describeQueueItem(items[1]!)).toBe("Queued");
    expect(describeQueueItem(items[2]!)).toBe("Queued");
    expect(describeQueueItem(items[3]!)).toBe("Failed");
  });
});
