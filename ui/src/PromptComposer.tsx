import { FileText, ImagePlus, ListPlus, LoaderCircle, Plus, Send, Square, X } from "lucide-react";
import { DropdownMenu } from "radix-ui";
import {
  type ChangeEvent,
  type ClipboardEvent,
  type FormEvent,
  forwardRef,
  type KeyboardEvent,
  useCallback,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import type { Attachment, Conversation, InboxEvent, ProviderCatalog, Todo } from "@/api";
import { ContextUsageRing } from "@/ContextUsageRing";
import { Button } from "@/components/ui/button";
import { type ContextUsage } from "@/contextUsage";
import { loadDraft, saveDraft } from "@/drafts";
import { ModelDrawer } from "@/ModelDrawer";
import type { QueuedMessage } from "@/messageQueue";
import { PermissionModeMenu } from "@/PermissionModeMenu";
import { QueuedMessages } from "@/QueuedMessages";
import { TodoList } from "@/TodoList";

type ProviderModelSelection = { provider_id: string; model: string };
type PendingModelSettings = {
  permission_mode?: import("@/api").PermissionMode | null;
  reasoning_effort?: import("@/api").ReasoningEffort | null;
  reasoning_mode?: import("@/api").ReasoningMode | null;
  fast_mode?: boolean | null;
};

export type PromptComposerHandle = {
  focus: () => void;
  restoreDraft: (text: string) => void;
};

type PromptComposerProps = {
  draftKey: string | null;
  placeholder?: string;
  ready: boolean;
  inFlight: boolean;
  allowQueue: boolean;
  sending: boolean;
  error: string;
  todos?: Todo[] | null;
  conversation: Conversation | null;
  hasPendingSelection: boolean;
  providers: ProviderCatalog[];
  providerModel: ProviderModelSelection | null;
  pendingModelSettings: PendingModelSettings;
  contextUsage: ContextUsage;
  messageQueue: QueuedMessage[];
  inboxEvents?: InboxEvent[];
  queueReason?: "responding" | "compacting" | "paused" | null;
  onReorderQueue: (order: string[]) => void;
  onRemoveQueued: (id: string) => void;
  onSteerQueued: (id: string) => void;
  canCompact?: boolean;
  compacting?: boolean;
  onCompact?: () => void | Promise<void>;
  onConversationSettingsChange?: (attributes: {
    allow_outside_workdir?: boolean;
    provider_id?: string;
    model?: string;
    permission_mode?: import("@/api").PermissionMode | null;
    reasoning_effort?: import("@/api").ReasoningEffort | null;
    reasoning_mode?: import("@/api").ReasoningMode | null;
    fast_mode?: boolean | null;
  }) => void | Promise<void>;
  onPendingModelSettingsChange?: (settings: PendingModelSettings) => void | Promise<void>;
  onProviderModelChange: (selection: ProviderModelSelection) => void;
  onSend: (text: string, attachments: Attachment[]) => void | Promise<void>;
  onStop: () => void | Promise<void>;
};

const FILE_ATTACHMENT_ACCEPT = "application/pdf,text/plain,text/markdown,text/csv,application/json";
const ATTACHMENT_ACCEPT = `image/jpeg,image/png,image/gif,image/webp,${FILE_ATTACHMENT_ACCEPT}`;
const SUPPORTED_ATTACHMENT_TYPES = new Set(ATTACHMENT_ACCEPT.split(","));
const MAX_ATTACHMENTS = 5;
const MAX_ATTACHMENT_BYTES = 5 * 1024 * 1024;
const TEXT_SNIPPET_CHARACTER_LIMIT = 1_000;

function fileAsBase64(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = typeof reader.result === "string" ? reader.result : "";
      const encoded = result.split(",", 2)[1];
      if (encoded) resolve(encoded);
      else reject(new Error(`Could not read ${file.name}.`));
    };
    reader.onerror = () => reject(new Error(`Could not read ${file.name}.`));
    reader.readAsDataURL(file);
  });
}

export const PromptComposer = forwardRef<PromptComposerHandle, PromptComposerProps>(
  function PromptComposer(
    {
      draftKey,
      placeholder,
      ready,
      inFlight,
      allowQueue,
      sending,
      error,
      todos,
      conversation,
      hasPendingSelection,
      providers,
      providerModel,
      pendingModelSettings,
      contextUsage,
      messageQueue,
      inboxEvents = [],
      onReorderQueue,
      onRemoveQueued,
      onSteerQueued,
      canCompact = false,
      compacting = false,
      onCompact,
      onConversationSettingsChange,
      onPendingModelSettingsChange,
      onProviderModelChange,
      onSend,
      onStop,
    },
    forwardedRef,
  ) {
    const initialDraftRef = useRef(draftKey ? loadDraft(draftKey) : "");
    const [draftDirty, setDraftDirty] = useState(() => initialDraftRef.current.trim().length > 0);
    const draftDirtyRef = useRef(initialDraftRef.current.trim().length > 0);
    const textareaRef = useRef<HTMLTextAreaElement | null>(null);
    const fileInputRef = useRef<HTMLInputElement | null>(null);
    const draftRef = useRef(initialDraftRef.current);
    const [attachments, setAttachments] = useState<Attachment[]>([]);
    const [attachmentError, setAttachmentError] = useState("");
    const [isDraggingFiles, setIsDraggingFiles] = useState(false);
    const dragDepthRef = useRef(0);
    const draftKeyRef = useRef(draftKey);
    const resizeFrameRef = useRef<number | null>(null);
    const addFilesRef = useRef<(files: File[]) => void | Promise<void>>(() => {});

    const persistCurrentDraft = useCallback(() => {
      const key = draftKeyRef.current;
      if (key) saveDraft(key, draftRef.current);
    }, []);

    const resizeTextarea = useCallback(() => {
      resizeFrameRef.current = null;
      const textarea = textareaRef.current;
      if (!textarea) return;

      textarea.style.height = "0px";
      const contentHeight = Math.max(40, textarea.scrollHeight);
      textarea.style.height = `${Math.min(contentHeight, 160)}px`;
      textarea.style.overflowY = contentHeight > 160 ? "auto" : "hidden";
    }, []);

    const scheduleResize = useCallback(() => {
      if (resizeFrameRef.current !== null) return;
      resizeFrameRef.current = window.requestAnimationFrame(resizeTextarea);
    }, [resizeTextarea]);

    const replaceDraft = useCallback(
      (value: string, options: { updateTextarea?: boolean } = {}) => {
        draftRef.current = value;
        if (options.updateTextarea !== false && textareaRef.current) {
          textareaRef.current.value = value;
        }

        const dirty = value.trim().length > 0;
        if (draftDirtyRef.current !== dirty) {
          draftDirtyRef.current = dirty;
          setDraftDirty(dirty);
        }
        scheduleResize();

        // Persistence is queued on every change so no draft update is lost. The
        // draft no longer feeds context usage — the provider counts tokens for a
        // completed response, and an unsent draft is not in any request yet — so
        // there is nothing here to debounce.
        persistCurrentDraft();
      },
      [persistCurrentDraft, scheduleResize],
    );

    useEffect(() => {
      if (draftKeyRef.current === draftKey) return;

      persistCurrentDraft();
      draftKeyRef.current = draftKey;
      replaceDraft(draftKey ? loadDraft(draftKey) : "");
    }, [draftKey, persistCurrentDraft, replaceDraft]);

    useEffect(
      () => () => {
        if (resizeFrameRef.current !== null) {
          window.cancelAnimationFrame(resizeFrameRef.current);
        }
        persistCurrentDraft();
      },
      [persistCurrentDraft],
    );

    useImperativeHandle(
      forwardedRef,
      () => ({
        focus: () => textareaRef.current?.focus(),
        restoreDraft: (text: string) => replaceDraft(text),
      }),
      [replaceDraft],
    );

    useLayoutEffect(resizeTextarea, [resizeTextarea]);

    useEffect(() => {
      const stopWithEscape = (event: globalThis.KeyboardEvent) => {
        // Escape is a conversation-wide shortcut. Respect controls such as
        // dialogs that have already consumed it to dismiss themselves.
        if (event.key !== "Escape" || event.defaultPrevented || !inFlight) return;

        event.preventDefault();
        void onStop();
      };

      window.addEventListener("keydown", stopWithEscape);
      return () => window.removeEventListener("keydown", stopWithEscape);
    }, [inFlight, onStop]);

    const selectedProviderId = conversation?.provider_id ?? providerModel?.provider_id;
    const selectedModelId = conversation?.model ?? providerModel?.model;
    const selectedModel = providers
      .find((provider) => provider.id === selectedProviderId)
      ?.models.find((model) => model.id === selectedModelId);
    const supportsVision = selectedModel?.vision === true;
    const acceptedAttachmentTypes = supportsVision ? ATTACHMENT_ACCEPT : FILE_ATTACHMENT_ACCEPT;
    const hasContent = draftDirty || attachments.length > 0;
    const canQueue = inFlight && hasContent && allowQueue;
    const action: "stop" | "queue" | "send" =
      inFlight && !hasContent ? "stop" : canQueue ? "queue" : "send";

    const submit = (event?: FormEvent) => {
      event?.preventDefault();
      const text = draftRef.current.trim();
      if ((!text && attachments.length === 0) || !ready || action === "stop") return;

      // Clear immediately in the isolated composer. App only receives complete
      // submissions and never participates in ordinary keypresses.
      replaceDraft("");
      setAttachments([]);
      setAttachmentError("");
      // Keep the composer focused so the next message can be typed straight
      // away. Submitting via the Send button (rather than Enter) would
      // otherwise leave focus on the button. When the send disables the
      // textarea (e.g. a new conversation reconnecting), usePilotEffects
      // restores focus once it is ready again.
      textareaRef.current?.focus();
      void onSend(text, attachments);
    };

    const addFiles = async (files: File[]) => {
      if (files.length === 0) return;

      const remaining = MAX_ATTACHMENTS - attachments.length;
      if (files.length > remaining) {
        setAttachmentError(`You can attach up to ${MAX_ATTACHMENTS} files at once.`);
      }

      const accepted = files.slice(0, Math.max(remaining, 0));
      try {
        const read = await Promise.all(
          accepted.map(async (file, index) => {
            if (file.size === 0 || file.size > MAX_ATTACHMENT_BYTES) {
              throw new Error(`${file.name || "This file"} must be between 1 byte and 5 MB.`);
            }
            const mediaType = file.type || "application/octet-stream";
            if (
              !SUPPORTED_ATTACHMENT_TYPES.has(mediaType) ||
              (!supportsVision && mediaType.startsWith("image/"))
            ) {
              throw new Error(
                supportsVision
                  ? `${file.name || "This file"} is not a supported image or file type.`
                  : `${file.name || "This file"} is not supported by the selected model.`,
              );
            }
            const data = await fileAsBase64(file);
            const extension = mediaType.split("/")[1] || "png";
            return {
              name: file.name || `pasted-image-${Date.now()}-${index + 1}.${extension}`,
              media_type: mediaType,
              data,
            } satisfies Attachment;
          }),
        );

        setAttachments((current) => [...current, ...read]);
        if (files.length <= remaining) setAttachmentError("");
      } catch (error) {
        setAttachmentError(error instanceof Error ? error.message : "Could not attach that file.");
      }
    };

    // Window-level drag-and-drop reuses the same validation path as the file
    // input and paste handler. A ref keeps the latest closure (attachments,
    // vision support) reachable from the stable window listeners below.
    addFilesRef.current = addFiles;

    useEffect(() => {
      const hasFiles = (event: DragEvent) =>
        Array.from(event.dataTransfer?.types ?? []).includes("Files");

      const onDragEnter = (event: DragEvent) => {
        if (!hasFiles(event)) return;
        event.preventDefault();
        dragDepthRef.current += 1;
        setIsDraggingFiles(true);
      };

      const onDragOver = (event: DragEvent) => {
        if (!hasFiles(event)) return;
        // Preventing default marks this as a valid drop target and stops the
        // browser from navigating to the dropped file.
        event.preventDefault();
        if (event.dataTransfer) event.dataTransfer.dropEffect = "copy";
      };

      const onDragLeave = (event: DragEvent) => {
        if (!hasFiles(event)) return;
        dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
        if (dragDepthRef.current === 0) setIsDraggingFiles(false);
      };

      const onDrop = (event: DragEvent) => {
        dragDepthRef.current = 0;
        setIsDraggingFiles(false);
        const files = Array.from(event.dataTransfer?.files ?? []);
        if (files.length === 0) return;
        event.preventDefault();
        void addFilesRef.current(files);
      };

      window.addEventListener("dragenter", onDragEnter);
      window.addEventListener("dragover", onDragOver);
      window.addEventListener("dragleave", onDragLeave);
      window.addEventListener("drop", onDrop);
      return () => {
        window.removeEventListener("dragenter", onDragEnter);
        window.removeEventListener("dragover", onDragOver);
        window.removeEventListener("dragleave", onDragLeave);
        window.removeEventListener("drop", onDrop);
      };
    }, []);

    const addAttachments = (event: ChangeEvent<HTMLInputElement>) => {
      const files = Array.from(event.target.files ?? []);
      event.target.value = "";
      void addFiles(files);
    };

    const handlePaste = (event: ClipboardEvent<HTMLTextAreaElement>) => {
      const clipboard = event.clipboardData;
      const imageItems = Array.from(clipboard.items).filter(
        (item) => item.kind === "file" && item.type.startsWith("image/"),
      );
      const files =
        imageItems.length > 0
          ? imageItems.map((item) => item.getAsFile()).filter((file): file is File => file !== null)
          : Array.from(clipboard.files).filter((file) => file.type.startsWith("image/"));

      if (files.length > 0) {
        // Images in the clipboard are attachments rather than text content.
        event.preventDefault();
        void addFiles(files);
        return;
      }

      const text = clipboard.getData("text/plain");
      if (Array.from(text).length <= TEXT_SNIPPET_CHARACTER_LIMIT) return;

      // Keep ordinary text pastes in the draft, but promote large pastes to a
      // durable attachment. This avoids turning the composer into an unwieldy
      // scroll area and lets the recipient treat the content as a file.
      event.preventDefault();
      void addFiles([new File([text], `pasted-text-${Date.now()}.txt`, { type: "text/plain" })]);
    };

    const handleKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
      if (event.key !== "Enter" || event.shiftKey) return;
      event.preventDefault();
      if (action === "stop") return;
      submit();
    };

    return (
      <footer className="shrink-0 bg-background/95 px-5 py-3 backdrop-blur sm:px-8 sm:py-3">
        <div data-slot="composer-stack" className="mx-auto flex w-full max-w-3xl flex-col gap-2">
          {compacting ? (
            <div
              role="status"
              aria-live="polite"
              className="flex items-center gap-2 rounded-lg border border-primary/25 bg-primary/8 px-3 py-2 text-sm text-foreground"
            >
              <LoaderCircle
                className="size-4 shrink-0 animate-spin text-primary"
                aria-hidden="true"
              />
              <span>
                <strong>Compacting conversation</strong>
                <span className="text-muted-foreground">
                  {" — summarizing context to make room for what’s next."}
                </span>
              </span>
            </div>
          ) : null}
          {todos ? <TodoList todos={todos} /> : null}
          <form onSubmit={submit} className="w-full">
            {error || attachmentError ? (
              <p role="alert" className="mb-2 text-sm text-destructive">
                {error || attachmentError}
              </p>
            ) : null}
            <QueuedMessages
              items={messageQueue}
              inboxEvents={inboxEvents}
              onReorder={onReorderQueue}
              onRemove={onRemoveQueued}
              onSteer={onSteerQueued}
            />
            {/*
          Flat: a hairline border and a card fill marginally lighter than the
          canvas. The reference has no shadow anywhere, so surfaces separate by
          tint alone and the only ring is the focus state.
        */}
            <div
              data-slot="prompt-composer"
              data-dragging={isDraggingFiles ? "true" : undefined}
              className="relative rounded-xl border border-border bg-card p-1.5 transition-colors focus-within:border-ring/40 focus-within:ring-2 focus-within:ring-ring/15"
            >
              {isDraggingFiles ? (
                <div
                  data-slot="composer-drop-overlay"
                  className="pointer-events-none absolute inset-0 z-10 flex items-center justify-center gap-2 rounded-xl border-2 border-dashed border-primary/60 bg-card/90 text-sm font-medium text-foreground backdrop-blur-sm"
                >
                  <ImagePlus className="size-4 text-primary" aria-hidden="true" />
                  <span>
                    {supportsVision ? "Drop images or files to attach" : "Drop files to attach"}
                  </span>
                </div>
              ) : null}
              <input
                ref={fileInputRef}
                type="file"
                multiple
                accept={acceptedAttachmentTypes}
                className="sr-only"
                aria-label="Attach images or files"
                onChange={(event) => void addAttachments(event)}
              />
              {attachments.length > 0 ? (
                <ul aria-label="Attached files" className="flex flex-wrap gap-2 px-2 pt-2">
                  {attachments.map((attachment) => (
                    <li
                      key={`${attachment.name}:${attachment.data.length}`}
                      className="flex max-w-full items-center gap-1.5 rounded-md bg-muted px-2 py-1 text-xs"
                    >
                      {attachment.media_type.startsWith("image/") ? (
                        <img
                          src={`data:${attachment.media_type};base64,${attachment.data}`}
                          alt={`Preview of ${attachment.name}`}
                          className="size-6 shrink-0 rounded-sm object-cover"
                        />
                      ) : (
                        <FileText className="size-3.5 shrink-0" aria-hidden="true" />
                      )}
                      <span className="truncate">{attachment.name}</span>
                      <button
                        type="button"
                        aria-label={`Remove ${attachment.name}`}
                        className="text-muted-foreground hover:text-foreground"
                        onClick={() =>
                          setAttachments((current) => current.filter((item) => item !== attachment))
                        }
                      >
                        <X className="size-3.5" />
                      </button>
                    </li>
                  ))}
                </ul>
              ) : null}
              <textarea
                ref={textareaRef}
                aria-label="Message Brood"
                defaultValue={initialDraftRef.current}
                onChange={(event) =>
                  replaceDraft(event.target.value, {
                    updateTextarea: false,
                  })
                }
                onKeyDown={handleKeyDown}
                onPaste={handlePaste}
                rows={1}
                placeholder={placeholder ?? "Message Brood…"}
                disabled={!ready}
                className="block max-h-40 min-h-10 w-full min-w-0 resize-none bg-transparent px-3 py-2 text-base outline-none placeholder:text-muted-foreground sm:text-sm"
              />
              <div className="flex items-center justify-between gap-2 px-1 pt-1">
                <div className="flex min-w-0 items-center gap-1.5">
                  <DropdownMenu.Root>
                    <DropdownMenu.Trigger asChild>
                      <Button
                        type="button"
                        size="icon"
                        variant="ghost"
                        aria-label="Add attachment"
                        disabled={!ready || attachments.length >= MAX_ATTACHMENTS}
                        className="text-muted-foreground hover:text-foreground"
                      >
                        <Plus className="size-4" />
                      </Button>
                    </DropdownMenu.Trigger>
                    <DropdownMenu.Portal>
                      <DropdownMenu.Content
                        align="start"
                        side="top"
                        sideOffset={8}
                        aria-label="Add to message"
                        className="z-[80] min-w-48 rounded-lg border border-border/70 bg-popover p-1 text-sm text-popover-foreground shadow-xl outline-none"
                      >
                        <DropdownMenu.Item
                          onSelect={() => fileInputRef.current?.click()}
                          className="flex cursor-default select-none items-center gap-2 rounded-md px-2.5 py-1.5 outline-none data-[highlighted]:bg-accent data-[highlighted]:text-accent-foreground"
                        >
                          <ImagePlus className="size-4 text-muted-foreground" aria-hidden="true" />
                          {supportsVision ? "Add photos or files" : "Add files"}
                        </DropdownMenu.Item>
                      </DropdownMenu.Content>
                    </DropdownMenu.Portal>
                  </DropdownMenu.Root>
                  {conversation ? (
                    <ModelDrawer
                      providers={providers}
                      value={
                        conversation.provider_id
                          ? {
                              provider_id: conversation.provider_id,
                              model: conversation.model,
                            }
                          : null
                      }
                      settings={{
                        reasoning_effort: conversation.reasoning_effort,
                        reasoning_mode: conversation.reasoning_mode,
                        fast_mode: conversation.fast_mode,
                      }}
                      onModelChange={(selection) => onConversationSettingsChange?.(selection)}
                      onSettingsChange={(settings) => onConversationSettingsChange?.(settings)}
                    />
                  ) : hasPendingSelection ? (
                    <ModelDrawer
                      providers={providers}
                      value={providerModel}
                      settings={{
                        reasoning_effort: pendingModelSettings.reasoning_effort,
                        reasoning_mode: pendingModelSettings.reasoning_mode,
                        fast_mode: pendingModelSettings.fast_mode,
                      }}
                      onModelChange={onProviderModelChange}
                      onSettingsChange={(settings) => onPendingModelSettingsChange?.(settings)}
                    />
                  ) : (
                    <span />
                  )}
                </div>
                <div className="flex shrink-0 items-center gap-1">
                  {conversation || hasPendingSelection ? (
                    <PermissionModeMenu
                      allowOutsideWorkdir={conversation?.allow_outside_workdir ?? false}
                      onAllowOutsideWorkdirChange={
                        conversation && onConversationSettingsChange
                          ? (allow) =>
                              onConversationSettingsChange({ allow_outside_workdir: allow })
                          : undefined
                      }
                      mode={conversation?.permission_mode ?? pendingModelSettings.permission_mode}
                      onChange={(permission_mode) => {
                        if (conversation) {
                          return onConversationSettingsChange?.({
                            permission_mode,
                          });
                        }
                        return onPendingModelSettingsChange?.({
                          permission_mode,
                        });
                      }}
                    />
                  ) : null}
                  {conversation || hasPendingSelection ? (
                    <ContextUsageRing
                      usage={contextUsage}
                      canCompact={canCompact}
                      compacting={compacting}
                      onCompact={conversation ? onCompact : undefined}
                    />
                  ) : null}
                  {action === "stop" ? (
                    <Button
                      type="button"
                      size="icon"
                      aria-label="Stop response"
                      onClick={() => void onStop()}
                      className="bg-primary text-primary-foreground hover:bg-primary/85"
                    >
                      <Square className="size-3.5 fill-current" />
                    </Button>
                  ) : (
                    <Button
                      type="submit"
                      size="icon"
                      aria-label={action === "queue" ? "Queue message" : "Send message"}
                      disabled={
                        !ready ||
                        (action === "send" && (!hasContent || sending)) ||
                        (action === "queue" && (!hasContent || !allowQueue))
                      }
                      className="bg-primary text-primary-foreground hover:bg-primary/85"
                    >
                      {action === "queue" ? <ListPlus /> : <Send />}
                    </Button>
                  )}
                </div>
              </div>
            </div>
          </form>
        </div>
      </footer>
    );
  },
);
