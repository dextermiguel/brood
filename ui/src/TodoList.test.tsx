import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

import { TodoList } from "@/TodoList";

describe("TodoList", () => {
  it("does not render an empty list", () => {
    render(<TodoList todos={[]} />);

    expect(
      screen.queryByRole("region", { name: "TODO list (0 of 0 completed)" }),
    ).not.toBeInTheDocument();
  });

  it("starts collapsed on mobile and can be expanded", () => {
    vi.mocked(window.matchMedia).mockImplementationOnce((query) => ({
      matches: query === "(max-width: 39.999rem)",
      media: query,
      onchange: null,
      addListener: vi.fn(),
      removeListener: vi.fn(),
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      dispatchEvent: vi.fn(),
    }));

    render(
      <TodoList
        todos={[{ id: "pending", content: "Review change", status: "pending", priority: "medium" }]}
      />,
    );

    const toggle = screen.getByRole("button", { name: "Expand TODO list" });
    expect(toggle).toHaveAttribute("aria-expanded", "false");
    expect(screen.queryByText("Review change")).not.toBeInTheDocument();

    fireEvent.click(toggle);

    expect(screen.getByRole("button", { name: "Collapse TODO list" })).toHaveAttribute(
      "aria-expanded",
      "true",
    );
    expect(screen.getByText("Review change")).toBeInTheDocument();
  });

  it("renders an in-progress item with only a spinner, not a checkbox", () => {
    const { container } = render(
      <TodoList
        todos={[
          { id: "active", content: "Review change", status: "in_progress", priority: "medium" },
        ]}
      />,
    );

    const item = container.querySelector('[data-status="in_progress"]');
    expect(item).toHaveTextContent("Review change");
    expect(item).toHaveTextContent("P1");
    expect(item?.querySelector('[data-slot="todo-checkbox"]')).not.toBeInTheDocument();
    expect(screen.getByRole("status", { name: "In progress" })).toBeInTheDocument();
  });

  it("renders explicit priority-level badges with their meanings", () => {
    render(
      <TodoList
        todos={[
          { id: "high", content: "Unblock release", status: "pending", priority: "high" },
          { id: "medium", content: "Review change", status: "in_progress", priority: "medium" },
          { id: "low", content: "Polish copy", status: "completed", priority: "low" },
        ]}
      />,
    );

    expect(screen.getByLabelText("P0: high priority")).toHaveTextContent("P0");
    expect(screen.getByLabelText("P1: medium priority")).toHaveTextContent("P1");
    expect(screen.getByLabelText("P2: low priority")).toHaveTextContent("P2");
  });
});
