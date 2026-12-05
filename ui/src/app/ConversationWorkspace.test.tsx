import { render, screen } from "@testing-library/react";
import { createRef } from "react";
import { describe, expect, it, vi } from "vitest";

import type { Conversation } from "@/api";
import { ConversationWorkspace } from "@/app/ConversationWorkspace";
import type { PromptComposerHandle } from "@/PromptComposer";

const conversation: Conversation = {
  id: "warden",
  archived: false,
  model: "gpt-5.6-sol",
  provider_id: "openai",
  project_id: null,
  title: "Warden",
  working_dir: "/workspace",
  messages: [],
};

function renderWorkspace({
  selectedId = null,
  conversation: loaded = null,
  composerReady = false,
}: {
  selectedId?: string | null;
  conversation?: Conversation | null;
  composerReady?: boolean;
} = {}) {
  render(
    <ConversationWorkspace
      sidebarOpen={false}
      sidebarCollapsed={false}
      onOpenSidebar={vi.fn()}
      onCloseSidebar={vi.fn()}
      onExpandSidebar={vi.fn()}
      mobileActions={null}
      mobileActionLabel="this conversation"
      error=""
      selectedId={selectedId}
      pendingSelection={null}
      conversation={loaded}
      liveTimeline={[]}
      showThinking={false}
      composerRef={createRef<PromptComposerHandle | null>()}
      draftKey={selectedId ? `conversation:${selectedId}` : null}
      composerReady={composerReady}
      inFlight={false}
      sending={false}
      providers={[]}
      providerModel={null}
      pendingModelSettings={{}}
      messageQueue={[]}
      inboxEvents={[]}
      compacting={false}
      onCompact={vi.fn()}
      onProviderModelChange={vi.fn()}
      onConversationSettingsChange={vi.fn()}
      onPendingModelSettingsChange={vi.fn()}
      onOpenFile={vi.fn()}
      onRegenerate={vi.fn()}
      onSend={vi.fn()}
      onStop={vi.fn()}
      onReorderQueue={vi.fn()}
      onRemoveQueued={vi.fn()}
      onSteerQueued={vi.fn()}
    />,
  );

  return screen.getByRole("textbox", { name: "Message Brood" });
}

describe("ConversationWorkspace composer placeholder", () => {
  it("asks the user to select an agent when nothing is chosen", () => {
    const composer = renderWorkspace();
    expect(composer).toHaveAttribute("placeholder", "Select an agent to send a message.");
  });

  it("shows a short connecting label while the selected conversation is still loading", () => {
    const composer = renderWorkspace({ selectedId: "warden" });
    expect(composer).toHaveAttribute("placeholder", "Connecting…");
  });

  it("shows a short connecting label while the selected stream is not ready", () => {
    const composer = renderWorkspace({
      selectedId: "warden",
      conversation,
      composerReady: false,
    });
    expect(composer).toHaveAttribute("placeholder", "Connecting…");
  });

  it("uses the live composer copy once the selected conversation is ready", () => {
    const composer = renderWorkspace({
      selectedId: "warden",
      conversation,
      composerReady: true,
    });
    expect(composer).toHaveAttribute("placeholder", "Message Brood…");
  });
});
