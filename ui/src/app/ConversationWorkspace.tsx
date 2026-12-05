import { ArrowDown, Menu, PanelLeftOpen } from "lucide-react";
import { type RefObject, useLayoutEffect, useMemo, useState } from "react";

import { ActivityBlock, toDisplayItems } from "@/ActivityBlock";
import { AskRequest } from "@/AskRequest";
import type {
  Attachment,
  Conversation,
  ConversationSelection,
  InboxEvent,
  Message,
  ProviderCatalog,
  TimelineItem,
} from "@/api";
import type { ProviderModelSelection } from "@/app/types";
import { ChatMessage } from "@/ChatMessage";
import { Button } from "@/components/ui/button";
import { contextUsageFor } from "@/contextUsage";
import { ManualApprovalCard } from "@/ManualApprovalCard";
import type { QueuedMessage } from "@/messageQueue";
import { PermissionRequest } from "@/PermissionRequest";
import { PromptComposer, type PromptComposerHandle } from "@/PromptComposer";
import { type SidebarAction, SidebarActionMenu } from "@/SidebarActionMenu";
import { useConversationScroll } from "@/useConversationScroll";

type ConversationWorkspaceProps = {
  sidebarOpen: boolean;
  sidebarCollapsed: boolean;
  onOpenSidebar: () => void;
  onCloseSidebar: () => void;
  onExpandSidebar: () => void;
  mobileActions: SidebarAction[] | null;
  mobileActionLabel: string;
  error: string;
  selectedId: string | null;
  pendingSelection: ConversationSelection | null;
  conversation: Conversation | null;
  liveTimeline: TimelineItem[];
  showThinking: boolean;
  composerRef: RefObject<PromptComposerHandle | null>;
  draftKey: string | null;
  composerReady: boolean;
  inFlight: boolean;
  sending: boolean;
  providers: ProviderCatalog[];
  providerModel: ProviderModelSelection | null;
  pendingModelSettings: {
    permission_mode?: import("@/api").PermissionMode | null;
    reasoning_effort?: import("@/api").ReasoningEffort | null;
    reasoning_mode?: import("@/api").ReasoningMode | null;
    fast_mode?: boolean | null;
  };
  messageQueue: QueuedMessage[];
  inboxEvents: InboxEvent[];
  queueReason?: "responding" | "compacting" | "paused" | null;
  compacting: boolean;
  onCompact: () => void | Promise<void>;
  onProviderModelChange: (selection: ProviderModelSelection) => void;
  onConversationSettingsChange: (attributes: {
    allow_outside_workdir?: boolean;
    provider_id?: string;
    model?: string;
    permission_mode?: import("@/api").PermissionMode | null;
    reasoning_effort?: import("@/api").ReasoningEffort | null;
    reasoning_mode?: import("@/api").ReasoningMode | null;
    fast_mode?: boolean | null;
  }) => Promise<void>;
  onPendingModelSettingsChange: (attributes: {
    permission_mode?: import("@/api").PermissionMode | null;
    reasoning_effort?: import("@/api").ReasoningEffort | null;
    reasoning_mode?: import("@/api").ReasoningMode | null;
    fast_mode?: boolean | null;
  }) => void;
  onOpenFile: (path: string, line?: number) => void;
  onRegenerate: (index: number) => void;
  onSend: (text: string, attachments: Attachment[]) => void | Promise<void>;
  onStop: () => void | Promise<void>;
  onReorderQueue: (order: string[]) => void;
  onRemoveQueued: (id: string) => void;
  onSteerQueued: (id: string) => void;
};

export function ConversationWorkspace({
  sidebarOpen,
  sidebarCollapsed,
  onOpenSidebar,
  onCloseSidebar,
  onExpandSidebar,
  mobileActions,
  mobileActionLabel,
  error,
  selectedId,
  pendingSelection,
  conversation,
  liveTimeline,
  showThinking,
  composerRef,
  draftKey,
  composerReady,
  inFlight,
  sending,
  providers,
  providerModel,
  pendingModelSettings,
  messageQueue,
  inboxEvents,
  queueReason,
  compacting,
  onCompact,
  onProviderModelChange,
  onConversationSettingsChange,
  onPendingModelSettingsChange,
  onSend,
  onStop,
  onReorderQueue,
  onRemoveQueued,
  onSteerQueued,
  onOpenFile,
  onRegenerate,
}: ConversationWorkspaceProps) {
  const [transcriptContinues, setTranscriptContinues] = useState(false);

  const timelineItems: TimelineItem[] = useMemo(
    () =>
      conversation?.timeline ??
      conversation?.messages.map((message) => ({
        type: "message" as const,
        id: message.id,
        role: message.role,
        text: message.text,
        created_at: message.created_at,
      })) ??
      [],
    [conversation],
  );
  const todoList = useMemo(
    () => latestTodoUpdate([...timelineItems, ...liveTimeline]),
    [liveTimeline, timelineItems],
  );
  const durableDisplayItems = useMemo(
    () => toDisplayItems(timelineItems, { showThinking }),
    [showThinking, timelineItems],
  );
  const liveDisplayItems = useMemo(
    () => toDisplayItems(liveTimeline, { showThinking }),
    [liveTimeline, showThinking],
  );

  const messageCount =
    durableDisplayItems.filter((item) => item.type === "message").length +
    liveDisplayItems.filter((item) => item.type === "message").length;

  const {
    transcriptRef,
    contentRef: transcriptContentRef,
    onTranscriptScroll,
    scrollToBottom,
    showScrollToBottom,
  } = useConversationScroll({
    conversationId: selectedId,
    loaded: conversation?.id === selectedId,
    pending: Boolean(pendingSelection),
    messageCount,
    liveItemCount: liveTimeline.length,
  });

  const transcriptElement = transcriptRef.current;

  useLayoutEffect(() => {
    if (!transcriptElement || pendingSelection || !selectedId) {
      setTranscriptContinues(false);
      return;
    }

    const transcript = transcriptElement;

    const updateTranscriptContinues = () => {
      const content = transcript.firstElementChild as HTMLElement | null;
      const contentBottom = content ? content.offsetTop + content.offsetHeight : 0;
      setTranscriptContinues(contentBottom - transcript.scrollTop - transcript.clientHeight > 1);
    };

    updateTranscriptContinues();
    transcript.addEventListener("scroll", updateTranscriptContinues, {
      passive: true,
    });
    const resizeObserver =
      typeof ResizeObserver === "undefined" ? null : new ResizeObserver(updateTranscriptContinues);
    resizeObserver?.observe(transcript);
    if (transcript.firstElementChild) {
      resizeObserver?.observe(transcript.firstElementChild);
    }

    return () => {
      transcript.removeEventListener("scroll", updateTranscriptContinues);
      resizeObserver?.disconnect();
    };
  }, [pendingSelection, selectedId, transcriptElement]);

  const contextUsage = useMemo(
    () =>
      contextUsageFor({
        model: conversation?.model ?? providerModel?.model,
        conversation,
      }),
    [conversation, providerModel?.model],
  );

  return (
    <section
      aria-label="Conversation"
      data-sidebar-revealed={sidebarOpen}
      className={`relative z-30 flex min-w-0 flex-1 flex-col bg-background transition-[transform,border-radius,box-shadow] duration-[180ms] ease-[cubic-bezier(0.2,0,0,1)] motion-reduce:duration-0 md:z-auto md:translate-x-0 md:rounded-none md:shadow-none ${
        sidebarOpen ? "translate-x-[var(--drawer-width)] rounded-l-3xl shadow-2xl" : "translate-x-0"
      }`}
    >
      {sidebarOpen ? (
        <button
          type="button"
          aria-label="Close conversations"
          onClick={onCloseSidebar}
          className="absolute inset-0 z-50 md:hidden"
        />
      ) : null}
      <header className="absolute inset-x-0 top-0 z-40 flex items-center justify-between px-3 pt-3 md:hidden">
        <Button
          size="icon"
          variant="ghost"
          aria-label="Open conversations"
          aria-controls="conversation-sidebar"
          aria-expanded={sidebarOpen}
          className="size-10 border border-border bg-card hover:bg-muted"
          onClick={onOpenSidebar}
        >
          <Menu className="size-5" />
        </Button>
        {mobileActions ? (
          <SidebarActionMenu
            label={mobileActionLabel}
            ariaLabel="Conversation actions"
            actions={mobileActions}
            className="size-10 border border-border bg-card opacity-100 hover:bg-muted"
          />
        ) : null}
      </header>

      {sidebarCollapsed ? (
        <div className="absolute left-3 top-3 z-40 hidden md:block">
          <Button
            size="icon"
            variant="ghost"
            aria-label="Expand conversations"
            aria-controls="conversation-sidebar"
            aria-expanded={false}
            className="size-9 border border-border bg-card hover:bg-muted"
            onClick={onExpandSidebar}
          >
            <PanelLeftOpen className="size-4" />
          </Button>
        </div>
      ) : null}

      <div className="relative min-h-0 flex-1">
        <div
          ref={transcriptRef}
          data-slot="transcript"
          className="conversation-transcript h-full overflow-x-hidden overflow-y-auto"
          onScroll={onTranscriptScroll}
        >
          <div
            ref={transcriptContentRef}
            className="mx-auto flex min-h-full w-[calc(100%-2.5rem)] max-w-3xl flex-col gap-2 pb-5 pt-16 sm:w-[calc(100%-4rem)] md:py-6"
          >
            {conversation?.pending_manual_approvals?.map((item) => (
              <ManualApprovalCard key={item.call_id} agentId={conversation.id} request={item} />
            ))}

            {pendingSelection || timelineItems.length === 0 ? (
              <div className="text-center text-sm text-muted-foreground">
                {pendingSelection ? (
                  <p className="font-medium text-foreground">New session</p>
                ) : (
                  "Select an agent to get started."
                )}
              </div>
            ) : null}

            {renderDurableItems(durableDisplayItems, conversation?.messages ?? [], {
              agentId: selectedId ?? conversation?.id,
              onOpenFile,
              onRegenerate,
            })}

            {liveDisplayItems.map((item, index) =>
              item.type === "message" ? (
                <ChatMessage
                  key={`live-message-${item.role}-${index}`}
                  role={item.role}
                  text={item.text}
                  attachments={item.attachments}
                  createdAt={item.created_at}
                  systemKind={item.system_kind}
                />
              ) : item.type === "ask_requested" && selectedId ? (
                <AskRequest key={`ask-${item.question}`} agentId={selectedId} request={item} />
              ) : item.type === "permission_requested" && selectedId ? (
                <PermissionRequest
                  key={`permission-${item.prompt}`}
                  agentId={selectedId}
                  request={item}
                />
              ) : (
                <ActivityBlock
                  key={`live-activity-${item.type}-${index}`}
                  item={item}
                  agentId={selectedId ?? conversation?.id}
                  onOpenFile={onOpenFile}
                />
              ),
            )}

            {inFlight ? <ChatMessage role="assistant" text="" pending /> : null}
          </div>
        </div>
        <div
          aria-hidden="true"
          data-slot="transcript-overflow-fade"
          data-visible={transcriptContinues}
          className="pointer-events-none absolute inset-x-0 bottom-0 h-16 bg-linear-to-b from-transparent to-background opacity-0 transition-opacity duration-200 data-[visible=true]:opacity-100 motion-reduce:transition-none"
        />
        {showScrollToBottom ? (
          <Button
            type="button"
            size="icon"
            variant="secondary"
            aria-label="Scroll to bottom"
            className="absolute bottom-4 left-1/2 z-10 -translate-x-1/2 rounded-full border border-border shadow-md"
            onClick={scrollToBottom}
          >
            <ArrowDown className="size-4" />
          </Button>
        ) : null}
      </div>

      <PromptComposer
        ref={composerRef}
        draftKey={draftKey}
        placeholder={
          selectedId || pendingSelection
            ? composerReady
              ? undefined
              : "Connecting…"
            : "Select an agent to send a message."
        }
        ready={composerReady}
        inFlight={inFlight}
        allowQueue={Boolean(selectedId) && !pendingSelection}
        sending={sending}
        error={error}
        todos={todoList?.todos}
        conversation={conversation}
        hasPendingSelection={Boolean(pendingSelection)}
        providers={providers}
        providerModel={providerModel}
        pendingModelSettings={{
          permission_mode: pendingSelection?.permission_mode,
          reasoning_effort: pendingSelection?.reasoning_effort,
          reasoning_mode: pendingSelection?.reasoning_mode,
          fast_mode: pendingSelection?.fast_mode,
        }}
        contextUsage={contextUsage}
        messageQueue={messageQueue}
        inboxEvents={inboxEvents}
        queueReason={queueReason}
        canCompact={Boolean(conversation)}
        compacting={compacting}
        onCompact={onCompact}
        onProviderModelChange={onProviderModelChange}
        onConversationSettingsChange={onConversationSettingsChange}
        onPendingModelSettingsChange={onPendingModelSettingsChange}
        onSend={(text, attachments) => {
          scrollToBottom();
          return onSend(text, attachments);
        }}
        onStop={onStop}
        onReorderQueue={onReorderQueue}
        onRemoveQueued={onRemoveQueued}
        onSteerQueued={onSteerQueued}
      />
    </section>
  );
}

function canRegenerateMessage(messages: Message[], index: number): boolean {
  const message = messages[index];
  if (!message || message.role !== "assistant" || message.optimistic) return false;
  return messages.slice(0, index).some((entry) => entry.role === "user");
}

function renderDurableItems(
  items: ReturnType<typeof toDisplayItems>,
  messages: Message[],
  {
    agentId,
    onOpenFile,
    onRegenerate,
  }: {
    agentId?: string;
    onOpenFile: (path: string, line?: number) => void;
    onRegenerate: (index: number) => void;
  },
) {
  let nextMessageIndex = 0;
  return items.map((item, index) => {
    if (item.type !== "message") {
      return (
        <ActivityBlock
          key={`activity-${item.type}-${index}`}
          item={item}
          agentId={agentId}
          onOpenFile={onOpenFile}
        />
      );
    }

    const conversationIndex = nextMessageIndex++;
    const canRegenerate = canRegenerateMessage(messages, conversationIndex);
    return (
      <ChatMessage
        key={`message-${item.role}-${index}`}
        role={item.role}
        text={item.text}
        attachments={item.attachments}
        createdAt={item.created_at}
        systemKind={item.system_kind}
        canRegenerate={canRegenerate}
        onRegenerate={canRegenerate ? () => onRegenerate(conversationIndex) : undefined}
      />
    );
  });
}

function latestTodoUpdate(items: TimelineItem[]) {
  for (let index = items.length - 1; index >= 0; index -= 1) {
    const item = items[index];
    if (item?.type === "todo_update") return item;
  }

  return null;
}
