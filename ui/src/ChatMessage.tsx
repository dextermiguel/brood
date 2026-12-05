import { Check, Copy, FileText, LoaderCircle, RefreshCw, Terminal } from "lucide-react";
import { memo, type ReactNode, type Ref, useEffect, useRef, useState } from "react";

import type { Attachment } from "@/api";
import { Button } from "@/components/ui/button";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import { Markdown } from "@/Markdown";

// Friendly headings for a message the system injected on the user's behalf.
// Anything unrecognized falls back to a generic label so a new inbox kind still
// renders as a system notice rather than a fake user turn.
const SYSTEM_KIND_LABELS: Record<string, string> = {
  monitor_completed: "Monitor finished",
  process_completed: "Background process finished",
  remote_job_completed: "Background job finished",
  remote_job_failed: "Background job failed",
};

function systemKindLabel(kind: string): string {
  return SYSTEM_KIND_LABELS[kind] ?? "System update";
}

type ChatMessageProps = {
  role: "user" | "assistant";
  text: string;
  attachments?: Attachment[];
  createdAt?: number | null;
  systemKind?: string | null;
  pending?: boolean;
  canRegenerate?: boolean;
  onRegenerate?: () => void;
  articleRef?: Ref<HTMLElement>;
};

export const ChatMessage = memo(function ChatMessage(props: ChatMessageProps) {
  // A system-injected turn (e.g. a monitor completion) reaches the client with
  // role "user" so the model treats it as input, but it was not typed by the
  // human — render it as a distinct notice instead of a chat bubble.
  const system =
    props.role === "user" && typeof props.systemKind === "string" && props.systemKind !== "";

  if (system) {
    return (
      <SystemNotice
        articleRef={props.articleRef}
        systemKind={props.systemKind as string}
        text={props.text}
        createdAt={props.createdAt}
      />
    );
  }

  return <RegularChatMessage {...props} />;
});

function SystemNotice({
  systemKind,
  text,
  createdAt,
  articleRef,
}: {
  systemKind: string;
  text: string;
  createdAt?: number | null;
  articleRef?: Ref<HTMLElement>;
}) {
  return (
    <article
      ref={articleRef}
      data-message-role="system"
      data-system-kind={systemKind}
      className="group/message mt-4 mr-auto w-full min-w-0 max-w-full"
    >
      <div className="flex items-start gap-2 rounded-xl border border-border bg-muted/40 px-3 py-2.5 text-sm text-muted-foreground">
        <Terminal className="mt-0.5 size-4 shrink-0" aria-hidden="true" />
        <div className="min-w-0 flex-1">
          <div className="flex items-baseline justify-between gap-2">
            <span className="font-medium text-foreground/70">{systemKindLabel(systemKind)}</span>
            <MessageTimestamp createdAt={createdAt} />
          </div>
          {text ? (
            <p className="mt-1 whitespace-pre-wrap break-words font-mono text-xs leading-5">
              {text}
            </p>
          ) : null}
        </div>
      </div>
    </article>
  );
}

function RegularChatMessage({
  role,
  text,
  attachments = [],
  createdAt,
  pending = false,
  canRegenerate = false,
  onRegenerate,
  articleRef,
}: ChatMessageProps) {
  const user = role === "user";
  const [copied, setCopied] = useState(false);
  const copiedTimer = useRef<number | null>(null);

  useEffect(
    () => () => {
      if (copiedTimer.current !== null) window.clearTimeout(copiedTimer.current);
    },
    [],
  );

  const copy = async () => {
    try {
      await copyText(text);
      setCopied(true);
      if (copiedTimer.current !== null) window.clearTimeout(copiedTimer.current);
      copiedTimer.current = window.setTimeout(() => setCopied(false), 1600);
    } catch {
      setCopied(false);
    }
  };

  return (
    <article
      ref={articleRef}
      data-message-role={role}
      // mt-4 on top of the transcript's own gap keeps the space above a message
      // wider than the scroll anchor's top margin, so pinning one never leaves
      // the preceding row clipped against the viewport edge.
      className={`group/message mt-4 min-w-0 ${user ? "ml-auto max-w-[85%] sm:max-w-[75%]" : "mr-auto w-full max-w-full"}`}
    >
      {user ? (
        <div className="conversation-copy user-message-copy bg-secondary px-3 py-2 text-secondary-foreground">
          {text ? <p className="whitespace-pre-wrap">{text}</p> : null}
          {attachments.length > 0 ? (
            <ul aria-label="Message attachments" className={text ? "mt-2 space-y-1" : "space-y-1"}>
              {attachments.map((attachment) => (
                <li
                  key={`${attachment.name}:${attachment.data.length}`}
                  className="flex items-center gap-1.5 text-xs"
                >
                  {attachment.media_type.startsWith("image/") ? (
                    <img
                      src={`data:${attachment.media_type};base64,${attachment.data}`}
                      alt={attachment.name}
                      className="max-h-36 max-w-full rounded object-contain"
                    />
                  ) : (
                    <>
                      <FileText className="size-3.5" aria-hidden="true" />
                      <span>{attachment.name}</span>
                    </>
                  )}
                </li>
              ))}
            </ul>
          ) : null}
        </div>
      ) : text ? (
        <Markdown>{text}</Markdown>
      ) : null}

      {pending ? (
        <div
          role="status"
          aria-label={text ? "Brood is responding" : "Brood is thinking"}
          className={text ? "mt-3 w-fit" : "py-1"}
        >
          <LoaderCircle className="size-4 animate-spin text-muted-foreground" />
        </div>
      ) : null}

      {text && !pending ? (
        <TooltipProvider>
          <div
            className={`mt-1.5 flex items-center gap-0.5 ${user ? "justify-end" : "justify-start"}`}
          >
            {user ? (
              <>
                <MessageActions
                  user={user}
                  copied={copied}
                  canRegenerate={canRegenerate}
                  onCopy={() => void copy()}
                  onRegenerate={onRegenerate}
                />
                <MessageTimestamp createdAt={createdAt} />
              </>
            ) : (
              <>
                <MessageTimestamp createdAt={createdAt} />
                <MessageActions
                  user={user}
                  copied={copied}
                  canRegenerate={canRegenerate}
                  onCopy={() => void copy()}
                  onRegenerate={onRegenerate}
                />
              </>
            )}
          </div>
        </TooltipProvider>
      ) : null}
    </article>
  );
}

async function copyText(text: string) {
  if (navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return;
    } catch {
      // Fall back for browsers that block Clipboard API access.
    }
  }

  const textarea = document.createElement("textarea");
  textarea.value = text;
  textarea.setAttribute("aria-hidden", "true");
  textarea.style.cssText = "position:fixed;opacity:0;pointer-events:none";
  document.body.append(textarea);

  try {
    textarea.select();
    if (!document.execCommand("copy")) throw new Error("Unable to copy message");
  } finally {
    textarea.remove();
  }
}

const timeFormat = new Intl.DateTimeFormat(undefined, { timeStyle: "short" });
const dateTimeFormat = new Intl.DateTimeFormat(undefined, {
  dateStyle: "medium",
  timeStyle: "short",
});

function MessageTimestamp({ createdAt }: { createdAt?: number | null }) {
  if (typeof createdAt !== "number" || !Number.isFinite(createdAt)) return null;

  const date = new Date(createdAt * 1000);
  const sameDay = date.toDateString() === new Date().toDateString();

  return (
    <time
      dateTime={date.toISOString()}
      title={dateTimeFormat.format(date)}
      className="px-1 text-xs tabular-nums text-muted-foreground"
    >
      {sameDay ? timeFormat.format(date) : dateTimeFormat.format(date)}
    </time>
  );
}

function MessageActions({
  user,
  copied,
  canRegenerate,
  onCopy,
  onRegenerate,
}: {
  user: boolean;
  copied: boolean;
  canRegenerate: boolean;
  onCopy: () => void;
  onRegenerate?: () => void;
}) {
  return (
    <div
      aria-label={`${user ? "User" : "Assistant"} message actions`}
      className="pointer-events-none flex items-center gap-0.5 opacity-0 transition-opacity group-hover/message:pointer-events-auto group-hover/message:opacity-100 group-focus-within/message:pointer-events-auto group-focus-within/message:opacity-100"
    >
      <MessageAction label={copied ? "Copied" : "Copy message"} onClick={onCopy}>
        {copied ? <Check /> : <Copy />}
      </MessageAction>
      {canRegenerate && onRegenerate ? (
        <MessageAction label="Regenerate response" onClick={onRegenerate}>
          <RefreshCw />
        </MessageAction>
      ) : null}
    </div>
  );
}

function MessageAction({
  label,
  onClick,
  children,
}: {
  label: string;
  onClick: () => void;
  children: ReactNode;
}) {
  return (
    <Tooltip>
      <TooltipTrigger asChild>
        <Button
          type="button"
          size="icon-sm"
          variant="ghost"
          aria-label={label}
          onClick={onClick}
          className="text-muted-foreground hover:text-foreground"
        >
          {children}
        </Button>
      </TooltipTrigger>
      <TooltipContent>{label}</TooltipContent>
    </Tooltip>
  );
}
