import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { Profiler, type ProfilerOnRenderCallback } from "react";
import { describe, expect, it, vi } from "vitest";

import type { ContextUsage } from "@/contextUsage";
import { PromptComposer } from "@/PromptComposer";

const emptyUsage: ContextUsage = {
  model: "gpt-5.6-sol",
  limitTokens: 272_000,
  usedTokens: 0,
  remainingTokens: 272_000,
  ratio: 0,
  percent: 0,
};

const settingsProps = {
  draftKey: "scope-settings",
  ready: true,
  inFlight: false,
  allowQueue: true,
  sending: false,
  error: "",
  conversation: null,
  hasPendingSelection: true,
  providers: [],
  providerModel: null,
  pendingModelSettings: {},
  contextUsage: emptyUsage,
  messageQueue: [],
  onProviderModelChange: vi.fn(),
  onStop: vi.fn(),
  onReorderQueue: vi.fn(),
  onRemoveQueued: vi.fn(),
  onSteerQueued: vi.fn(),
};
const settingsConversation = {
  id: "warden",
  title: "Warden",
  provider_id: "openai",
  model: "gpt-5.6-sol",
  project_id: null,
  working_dir: "/project",
  archived: false,
  messages: [],
};

describe("PromptComposer performance boundary", () => {
  it("updates only the selected agent's outside-workdir authorization", () => {
    const onConversationSettingsChange = vi.fn();
    render(
      <PromptComposer
        {...settingsProps}
        conversation={{
          ...settingsConversation,
          permission_mode: "manual",
          allow_outside_workdir: false,
        }}
        onSend={vi.fn()}
        onConversationSettingsChange={onConversationSettingsChange}
      />,
    );
    fireEvent.click(screen.getByRole("button", { name: "Permission review, current Manual" }));
    fireEvent.click(screen.getByRole("switch", { name: /Allow outside working directory/ }));
    expect(onConversationSettingsChange).toHaveBeenCalledExactlyOnceWith({
      allow_outside_workdir: true,
    });
  });

  it("does not offer a per-agent path grant before an agent exists", () => {
    render(
      <PromptComposer {...settingsProps} onSend={vi.fn()} onConversationSettingsChange={vi.fn()} />,
    );
    fireEvent.click(screen.getByRole("button", { name: /Permission review, current/ }));
    expect(
      screen.queryByRole("switch", { name: /Allow outside working directory/ }),
    ).not.toBeInTheDocument();
  });

  it("sets a permission mode for a new conversation before its first message", () => {
    const onPendingModelSettingsChange = vi.fn();
    const providers = [
      {
        id: "openai",
        name: "OpenAI",
        product: null,
        models: [{ id: "gpt-5.6-sol", name: "GPT-5.6 Sol", description: null }],
      },
    ];

    render(
      <PromptComposer
        draftKey="conversation:permission-new"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection
        providers={providers}
        providerModel={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onPendingModelSettingsChange={onPendingModelSettingsChange}
        onConversationSettingsChange={vi.fn()}
        onSend={vi.fn()}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    fireEvent.click(
      screen.getByRole("button", {
        name: "Permission review, current Allow all",
      }),
    );
    fireEvent.click(screen.getByRole("button", { name: /^Approve for me/ }));

    expect(onPendingModelSettingsChange).toHaveBeenCalledWith({
      permission_mode: "approve",
    });
  });

  it("opens the left-side add menu before choosing an attachment", () => {
    const providers = [
      {
        id: "openai",
        name: "OpenAI",
        product: null,
        models: [
          {
            id: "gpt-5.6-sol",
            name: "GPT-5.6 Sol",
            description: null,
            vision: true,
          },
        ],
      },
    ];

    render(
      <PromptComposer
        draftKey="conversation:attachment-menu"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection
        providers={providers}
        providerModel={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onPendingModelSettingsChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={vi.fn()}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    const addAttachment = screen.getByRole("button", {
      name: "Add attachment",
    });
    fireEvent.pointerDown(addAttachment, { button: 0, ctrlKey: false });

    expect(addAttachment).toHaveAttribute("aria-expanded", "true");
    expect(screen.getByRole("menuitem", { name: "Add photos or files" })).toBeVisible();
  });

  it("attaches a pasted image and sends it to a vision model", async () => {
    const onSend = vi.fn();
    const image = new File(["image bytes"], "clipboard.png", {
      type: "image/png",
    });

    render(
      <PromptComposer
        draftKey="conversation:paste-image"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection
        providers={[
          {
            id: "openai",
            name: "OpenAI",
            product: null,
            models: [
              {
                id: "gpt-5.6-sol",
                name: "GPT-5.6 Sol",
                description: null,
                vision: true,
              },
            ],
          },
        ]}
        providerModel={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onPendingModelSettingsChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={onSend}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    const composer = screen.getByRole("textbox", { name: "Message Brood" });
    const pasted = fireEvent.paste(composer, {
      clipboardData: {
        items: [
          {
            kind: "file",
            type: "image/png",
            getAsFile: () => image,
          },
        ],
      },
    });

    expect(pasted).toBe(false);
    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Remove clipboard.png" })).toBeVisible(),
    );
    expect(screen.getByRole("img", { name: "Preview of clipboard.png" })).toHaveAttribute(
      "src",
      expect.stringMatching(/^data:image\/png;base64,/),
    );

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    expect(onSend).toHaveBeenCalledWith("", [
      expect.objectContaining({
        name: "clipboard.png",
        media_type: "image/png",
        data: expect.any(String),
      }),
    ]);
  });

  it("attaches files dropped onto the window and sends them", async () => {
    const onSend = vi.fn();
    const dropped = new File(["image bytes"], "dropped.png", {
      type: "image/png",
    });

    render(
      <PromptComposer
        draftKey="conversation:drop-file"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection
        providers={[
          {
            id: "openai",
            name: "OpenAI",
            product: null,
            models: [
              {
                id: "gpt-5.6-sol",
                name: "GPT-5.6 Sol",
                description: null,
                vision: true,
              },
            ],
          },
        ]}
        providerModel={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onPendingModelSettingsChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={onSend}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    // Dragging files over the window surfaces the drop affordance.
    fireEvent.dragEnter(window, {
      dataTransfer: { types: ["Files"], files: [] },
    });
    expect(screen.getByText("Drop images or files to attach")).toBeVisible();

    // Dropping hands the files to the same validation path as the picker.
    fireEvent.drop(window, {
      dataTransfer: { types: ["Files"], files: [dropped] },
    });

    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Remove dropped.png" })).toBeVisible(),
    );
    // The overlay clears once the drop completes.
    expect(screen.queryByText("Drop images or files to attach")).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    expect(onSend).toHaveBeenCalledWith("", [
      expect.objectContaining({
        name: "dropped.png",
        media_type: "image/png",
        data: expect.any(String),
      }),
    ]);
  });

  it("promotes text pastes over 1,000 characters to a text attachment", async () => {
    const onSend = vi.fn();
    const pastedText = "a".repeat(1_001);

    render(
      <PromptComposer
        draftKey="conversation:paste-text"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection
        providers={[
          {
            id: "openai",
            name: "OpenAI",
            product: null,
            models: [
              {
                id: "gpt-5.6-sol",
                name: "GPT-5.6 Sol",
                description: null,
              },
            ],
          },
        ]}
        providerModel={{ provider_id: "openai", model: "gpt-5.6-sol" }}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onPendingModelSettingsChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={onSend}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    const composer = screen.getByRole("textbox", { name: "Message Brood" });
    fireEvent.paste(composer, {
      clipboardData: {
        files: [],
        items: [],
        getData: (format: string) => (format === "text/plain" ? pastedText : ""),
      },
    });

    await waitFor(() =>
      expect(screen.getByRole("button", { name: /Remove pasted-text-\d+\.txt/ })).toBeVisible(),
    );

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    expect(onSend).toHaveBeenCalledWith("", [
      expect.objectContaining({
        name: expect.stringMatching(/^pasted-text-\d+\.txt$/),
        media_type: "text/plain",
        data: btoa(pastedText),
      }),
    ]);
  });

  it("sets a permission mode for an existing conversation", () => {
    const onConversationSettingsChange = vi.fn();
    const providers = [
      {
        id: "openai",
        name: "OpenAI",
        product: null,
        models: [{ id: "gpt-5.6-sol", name: "GPT-5.6 Sol", description: null }],
      },
    ];

    render(
      <PromptComposer
        draftKey="conversation:permission-existing"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={{
          id: "web:permission",
          archived: false,
          model: "gpt-5.6-sol",
          provider_id: "openai",
          project_id: null,
          title: "Permission",
          working_dir: "/workspace",
          messages: [],
          permission_mode: "manual",
        }}
        hasPendingSelection={false}
        providers={providers}
        providerModel={null}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onConversationSettingsChange={onConversationSettingsChange}
        onSend={vi.fn()}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    fireEvent.click(
      screen.getByRole("button", {
        name: "Permission review, current Manual",
      }),
    );
    fireEvent.click(screen.getByRole("button", { name: /^Allow all/ }));

    expect(onConversationSettingsChange).toHaveBeenCalledWith({
      permission_mode: "allow_all",
    });
  });

  it("shows a clear status above the composer while compacting", () => {
    render(
      <PromptComposer
        draftKey="conversation:compacting"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection={false}
        providers={[]}
        providerModel={null}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        todos={[
          {
            id: "todo:compacting",
            content: "Keep this visible beneath the compaction status",
            status: "in_progress",
            priority: "high",
          },
        ]}
        compacting
        onProviderModelChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={vi.fn()}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    const status = screen.getByText("Compacting conversation").closest("[role='status']");
    if (!(status instanceof HTMLElement)) {
      throw new Error("compacting status missing");
    }
    const composer = screen.getByRole("textbox", {
      name: "Message Brood",
    });
    const todoList = screen.getByRole("region", {
      name: "TODO list (0 of 1 completed)",
    });
    expect(
      status.compareDocumentPosition(todoList) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
    expect(
      todoList.compareDocumentPosition(composer) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
  });

  it("queues every keypress for immediate draft persistence without extra React commits", async () => {
    const phases: string[] = [];
    const onRender: ProfilerOnRenderCallback = (_id, phase) => {
      phases.push(phase);
    };
    const storageWrite = vi.spyOn(Storage.prototype, "setItem");

    render(
      <Profiler id="composer" onRender={onRender}>
        <PromptComposer
          draftKey="conversation:performance-test"
          ready
          inFlight={false}
          allowQueue
          sending={false}
          error=""
          conversation={null}
          hasPendingSelection={false}
          providers={[]}
          providerModel={null}
          pendingModelSettings={{}}
          contextUsage={emptyUsage}
          messageQueue={[]}
          onProviderModelChange={vi.fn()}
          onConversationSettingsChange={vi.fn()}
          onSend={vi.fn()}
          onStop={vi.fn()}
          onReorderQueue={vi.fn()}
          onRemoveQueued={vi.fn()}
          onSteerQueued={vi.fn()}
        />
      </Profiler>,
    );

    const composer = screen.getByRole("textbox", { name: "Message Brood" });
    const initialCommits = phases.length;

    // The empty -> non-empty transition updates the send button once. Draft
    // persistence is queued rather than performed synchronously.
    fireEvent.change(composer, { target: { value: "a" } });
    expect(phases.length).toBe(initialCommits + 1);
    expect(storageWrite).not.toHaveBeenCalled();
    await Promise.resolve();
    expect(storageWrite).toHaveBeenLastCalledWith(
      "pilot-drafts",
      JSON.stringify({ "conversation:performance-test": "a" }),
    );

    storageWrite.mockClear();

    // Continuing to type leaves the browser-owned textarea alone and queues
    // the new value immediately without waiting for the context-usage debounce.
    fireEvent.change(composer, { target: { value: "ab" } });
    expect(composer).toHaveValue("ab");
    expect(phases.length).toBe(initialCommits + 1);
    expect(storageWrite).not.toHaveBeenCalled();
    await Promise.resolve();
    expect(storageWrite).toHaveBeenLastCalledWith(
      "pilot-drafts",
      JSON.stringify({ "conversation:performance-test": "ab" }),
    );
  });

  it("keeps the composer focused after sending via the Send button", () => {
    const onSend = vi.fn();

    render(
      <PromptComposer
        draftKey="conversation:refocus-after-send"
        ready
        inFlight={false}
        allowQueue
        sending={false}
        error=""
        conversation={null}
        hasPendingSelection={false}
        providers={[]}
        providerModel={null}
        pendingModelSettings={{}}
        contextUsage={emptyUsage}
        messageQueue={[]}
        onProviderModelChange={vi.fn()}
        onConversationSettingsChange={vi.fn()}
        onSend={onSend}
        onStop={vi.fn()}
        onReorderQueue={vi.fn()}
        onRemoveQueued={vi.fn()}
        onSteerQueued={vi.fn()}
      />,
    );

    const composer = screen.getByRole("textbox", { name: "Message Brood" });
    fireEvent.change(composer, { target: { value: "Hello Pilot" } });

    // Clicking the button moves focus off the textarea; the composer must take
    // it back so the next message can be typed without a manual click.
    const send = screen.getByRole("button", { name: "Send message" });
    fireEvent.click(send);

    expect(onSend).toHaveBeenCalledWith("Hello Pilot", []);
    expect(composer).toHaveFocus();
  });
});
