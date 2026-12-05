import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

import { ChatMessage } from "@/ChatMessage";

describe("ChatMessage", () => {
  it("copies with the Clipboard API and confirms success", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    render(<ChatMessage role="assistant" text="Copy this message" />);
    fireEvent.click(screen.getByRole("button", { name: "Copy message" }));

    expect(writeText).toHaveBeenCalledWith("Copy this message");
    expect(await screen.findByRole("button", { name: "Copied" })).toBeInTheDocument();
  });

  it("falls back when the Clipboard API is unavailable", async () => {
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: undefined,
    });
    const execCommand = vi.fn().mockReturnValue(true);
    Object.defineProperty(document, "execCommand", {
      configurable: true,
      value: execCommand,
    });

    render(<ChatMessage role="assistant" text="Copy this message" />);
    fireEvent.click(screen.getByRole("button", { name: "Copy message" }));

    expect(execCommand).toHaveBeenCalledWith("copy");
    expect(await screen.findByRole("button", { name: "Copied" })).toBeInTheDocument();
  });
  it("places the user timestamp to the right of its message actions", () => {
    const createdAt = Math.floor(Date.now() / 1000);
    const { container } = render(<ChatMessage role="user" text="hello" createdAt={createdAt} />);

    const actions = screen.getByLabelText("User message actions");
    const stamp = container.querySelector("time");

    expect(stamp).not.toBeNull();
    expect(actions.compareDocumentPosition(stamp!)).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
  });

  it("keeps the assistant timestamp to the left of its message actions", () => {
    const createdAt = Math.floor(Date.now() / 1000);
    const { container } = render(
      <ChatMessage role="assistant" text="hello" createdAt={createdAt} />,
    );

    const actions = screen.getByLabelText("Assistant message actions");
    const stamp = container.querySelector("time");

    expect(stamp).not.toBeNull();
    expect(stamp!.compareDocumentPosition(actions)).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
  });

  it("renders the message timestamp", () => {
    const createdAt = Math.floor(Date.now() / 1000);

    render(<ChatMessage role="user" text="hello" createdAt={createdAt} />);

    const stamp = screen.getByText(
      new Intl.DateTimeFormat(undefined, { timeStyle: "short" }).format(new Date(createdAt * 1000)),
    );

    expect(stamp.tagName).toBe("TIME");
    expect(stamp).toHaveAttribute("dateTime", new Date(createdAt * 1000).toISOString());
  });

  it("omits the timestamp when the message has none", () => {
    const { container } = render(<ChatMessage role="assistant" text="hi" />);

    expect(container.querySelector("time")).toBeNull();
  });

  it("renders a system-injected user turn as a labeled notice, not a chat bubble", () => {
    const { container } = render(
      <ChatMessage
        role="user"
        text={"[monitor completed]\nstatus: exited\nexit_code: 0"}
        systemKind="monitor_completed"
      />,
    );

    // It is presented as a system notice, not as something the human typed, so
    // it exposes neither the user bubble's actions nor a role of "user".
    expect(container.querySelector('[data-message-role="system"]')).not.toBeNull();
    expect(container.querySelector('[data-message-role="user"]')).toBeNull();
    expect(screen.queryByLabelText("User message actions")).toBeNull();
    expect(screen.getByText("Monitor finished")).toBeInTheDocument();
  });

  it("labels an unrecognized system kind generically while still marking it a notice", () => {
    const { container } = render(
      <ChatMessage role="user" text="something happened" systemKind="brand_new_kind" />,
    );

    expect(container.querySelector('[data-message-role="system"]')).not.toBeNull();
    expect(screen.getByText("System update")).toBeInTheDocument();
  });

  it("still renders an ordinary user turn as a chat bubble when system_kind is absent", () => {
    const { container } = render(<ChatMessage role="user" text="hello" />);

    expect(container.querySelector('[data-message-role="user"]')).not.toBeNull();
    expect(container.querySelector('[data-message-role="system"]')).toBeNull();
  });
});
