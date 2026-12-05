import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { ModelSelector } from "@/ModelSelector";

const providers = [
  {
    id: "openai",
    name: "OpenAI",
    product: "Codex",
    models: [
      { id: "gpt-5.6-sol", name: "GPT-5.6 Sol", description: null },
      { id: "gpt-5.4-mini", name: "GPT-5.4 Mini", description: null },
    ],
  },
  {
    id: "xai",
    name: "xAI",
    product: "Grok",
    models: [
      {
        id: "grok-code-fast-1",
        name: "Grok Code Fast 1",
        description: "Fast coding model",
      },
    ],
  },
];

describe("ModelSelector", () => {
  const scrollIntoView = vi.fn();

  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("expands and scrolls to only the selected model's provider when opened", async () => {
    Object.defineProperty(Element.prototype, "scrollIntoView", {
      configurable: true,
      value: scrollIntoView,
    });

    render(
      <ModelSelector
        providers={providers}
        value={{ provider_id: "xai", model: "grok-code-fast-1" }}
        onChange={vi.fn()}
      />,
    );

    fireEvent.click(
      screen.getByRole("button", {
        name: "Choose model, current Grok Code Fast 1",
      }),
    );

    const picker = await screen.findByRole("dialog", { name: "Choose model" });
    expect(within(picker).getByRole("button", { name: "OpenAI Codex" })).toHaveAttribute(
      "aria-expanded",
      "false",
    );
    expect(within(picker).getByRole("button", { name: "xAI Grok" })).toHaveAttribute(
      "aria-expanded",
      "true",
    );
    expect(within(picker).getByRole("button", { name: "Grok Code Fast 1" })).toBeVisible();
    expect(within(picker).queryByRole("button", { name: "GPT-5.6 Sol" })).not.toBeInTheDocument();
    await waitFor(() => expect(scrollIntoView).toHaveBeenCalledWith({ block: "nearest" }));
  });

  it("shows only one provider group at a time when providers are toggled", async () => {
    render(
      <ModelSelector
        providers={providers}
        value={{ provider_id: "xai", model: "grok-code-fast-1" }}
        onChange={vi.fn()}
      />,
    );

    fireEvent.click(
      screen.getByRole("button", {
        name: "Choose model, current Grok Code Fast 1",
      }),
    );
    const picker = await screen.findByRole("dialog", { name: "Choose model" });

    fireEvent.click(within(picker).getByRole("button", { name: "OpenAI Codex" }));

    expect(within(picker).getByRole("button", { name: "OpenAI Codex" })).toHaveAttribute(
      "aria-expanded",
      "true",
    );
    expect(within(picker).getByRole("button", { name: "xAI Grok" })).toHaveAttribute(
      "aria-expanded",
      "false",
    );
    expect(within(picker).getByRole("button", { name: "GPT-5.6 Sol" })).toBeVisible();
    expect(
      within(picker).queryByRole("button", { name: "Grok Code Fast 1" }),
    ).not.toBeInTheDocument();
  });

  it("filters models across providers and reports when there are no matches", async () => {
    render(
      <ModelSelector
        providers={providers}
        value={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        onChange={vi.fn()}
      />,
    );

    fireEvent.click(screen.getByRole("button", { name: "Choose model, current GPT-5.6 Sol" }));
    const picker = await screen.findByRole("dialog", { name: "Choose model" });
    const search = within(picker).getByRole("searchbox", {
      name: "Search models",
    });

    fireEvent.change(search, { target: { value: "grok" } });

    expect(within(picker).getByRole("button", { name: "xAI Grok" })).toHaveAttribute(
      "aria-expanded",
      "true",
    );
    expect(within(picker).getByRole("button", { name: "Grok Code Fast 1" })).toBeVisible();
    expect(within(picker).queryByRole("button", { name: "OpenAI Codex" })).not.toBeInTheDocument();

    fireEvent.change(search, { target: { value: "unknown" } });

    expect(within(picker).getByRole("status")).toHaveTextContent("No models match “unknown”");
  });
});
