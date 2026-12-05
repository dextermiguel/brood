import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

import { createQueuedMessage } from "@/messageQueue";
import { QueuedMessages } from "@/QueuedMessages";

function dataTransfer() {
  const store: Record<string, string> = {};
  return {
    setData: (key: string, value: string) => {
      store[key] = value;
    },
    getData: (key: string) => store[key] ?? "",
    effectAllowed: "move",
    dropEffect: "move",
  };
}

describe("QueuedMessages", () => {
  it("combines steering updates and queued messages without a panel header", () => {
    render(
      <QueuedMessages
        items={[createQueuedMessage("Follow up", "queued-5")]}
        inboxEvents={[
          {
            id: "steer-1",
            kind: "user_steer",
            text: "Focus on the simpler path",
            status: "pending",
            created_at: 1,
          },
        ]}
        onReorder={vi.fn()}
        onRemove={vi.fn()}
        onSteer={vi.fn()}
      />,
    );

    const panel = screen.getByLabelText("Queued messages");
    expect(panel).toHaveAttribute("data-slot", "queued-messages");
    expect(panel).toHaveTextContent("Steering update");
    const message = screen.getByText("Follow up");
    const rowNumber = screen.getByText("#1");

    expect(panel).toHaveTextContent("Focus on the simpler path");
    expect(message.parentElement?.parentElement).toContainElement(rowNumber);
    expect(message).not.toContainElement(rowNumber);
    expect(screen.getByRole("button", { name: "Send queued message 1 now" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Remove queued message 1" })).toBeInTheDocument();
  });

  it("emits the new id order when row B is dropped on the first row", () => {
    const onReorder = vi.fn();
    const items = [
      createQueuedMessage("alpha", "id-a"),
      createQueuedMessage("beta", "id-b"),
      createQueuedMessage("gamma", "id-c"),
    ];

    render(
      <QueuedMessages items={items} onReorder={onReorder} onRemove={vi.fn()} onSteer={vi.fn()} />,
    );

    const transfer = dataTransfer();
    const source = screen.getByText("beta").closest("li");
    const target = screen.getByText("alpha").closest("li");
    if (!source || !target) throw new Error("queue rows missing");

    fireEvent.dragStart(source, { dataTransfer: transfer });
    fireEvent.dragOver(target, { dataTransfer: transfer });
    fireEvent.drop(target, { dataTransfer: transfer });

    expect(onReorder).toHaveBeenCalledWith(["id-b", "id-a", "id-c"]);
  });

  it("emits B's id when its remove control is clicked", () => {
    const onRemove = vi.fn();
    render(
      <QueuedMessages
        items={[
          createQueuedMessage("alpha", "id-a"),
          createQueuedMessage("beta", "id-b"),
          createQueuedMessage("gamma", "id-c"),
        ]}
        onReorder={vi.fn()}
        onRemove={onRemove}
        onSteer={vi.fn()}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Remove queued message 2" }));
    expect(onRemove).toHaveBeenCalledWith("id-b");
  });

  it("emits B's id when its send-now control is clicked", () => {
    const onSteer = vi.fn();
    render(
      <QueuedMessages
        items={[
          createQueuedMessage("alpha", "id-a"),
          createQueuedMessage("beta", "id-b"),
          createQueuedMessage("gamma", "id-c"),
        ]}
        onReorder={vi.fn()}
        onRemove={vi.fn()}
        onSteer={onSteer}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Send queued message 2 now" }));
    expect(onSteer).toHaveBeenCalledWith("id-b");
  });
});
