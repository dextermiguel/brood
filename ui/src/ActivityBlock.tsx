import { Check, ChevronRight, CircleAlert, MessageCircleQuestion } from "lucide-react";
import { useEffect, useId, useState } from "react";

import type { AskOption, DiffFile, DiffHunk, TimelineItem, ToolAttachment } from "@/api";
import { CompactionBoundary } from "@/CompactionBoundary";
import { readAttachment } from "@/gateway";
import { type HighlightToken, highlightCodeToHtml, highlightLinesToTokens } from "@/lib/highlight";
import { cn } from "@/lib/utils";

type ActivityItem = Exclude<TimelineItem, { type: "message" | "todo_update" }>;
type ToolCallItem = Extract<TimelineItem, { type: "tool_call" }>;
type ToolResultItem = Extract<TimelineItem, { type: "tool_result" }>;

type ResolvedCall = ToolCallItem & {
  text?: string | null;
  diffs?: DiffFile[];
  attachments?: ToolAttachment[];
  isError?: boolean;
};

export type DisplayItem =
  | Extract<
      TimelineItem,
      {
        type:
          | "message"
          | "reasoning"
          | "notice"
          | "compaction_boundary"
          | "ask_requested"
          | "permission_requested"
          | "ask_answered";
      }
    >
  | { type: "tool_card"; call: ResolvedCall; running: boolean };

export function toDisplayItems(
  items: TimelineItem[],
  { showThinking = false }: { showThinking?: boolean } = {},
): DisplayItem[] {
  const results = new Map<string, ToolResultItem>(
    items.flatMap((item) =>
      item.type === "tool_result" ? [[item.tool_call_id, item] as const] : [],
    ),
  );

  const display: DisplayItem[] = [];

  for (const item of items) {
    if (
      item.type === "tool_result" ||
      item.type === "todo_update" ||
      item.type === "ask_resolved"
    ) {
      continue;
    }

    if (item.type === "tool_call") {
      const result = results.get(item.id);
      display.push({
        type: "tool_card",
        call: {
          ...item,
          text: result?.text ?? null,
          diffs: result?.diffs,
          attachments: result?.attachments,
          isError: result?.is_error ?? false,
        },
        running: result === undefined,
      });
      continue;
    }

    if (item.type === "reasoning" && !showThinking) {
      continue;
    }

    display.push(item);
  }

  return display;
}

export function ActivityBlock({
  item,
  agentId,
  onOpenFile,
}: {
  item: ActivityItem | DisplayItem;
  agentId?: string;
  onOpenFile?: (path: string, line?: number) => void;
}) {
  if (item.type === "compaction_boundary") {
    return (
      <CompactionBoundary
        kind={item.kind}
        summary={item.summary}
        earlierMessageCount={item.earlier_message_count}
      />
    );
  }

  if (item.type === "notice") {
    return (
      <div
        role="alert"
        className="flex items-start gap-2 rounded-xl border border-destructive/25 bg-destructive/5 px-3 py-2.5 text-sm text-destructive"
      >
        <CircleAlert className="mt-0.5 size-4 shrink-0" />
        <p>{item.text}</p>
      </div>
    );
  }

  if (item.type === "reasoning") {
    return <ThinkingBlock text={item.text} />;
  }

  if (item.type === "tool_card") {
    return (
      <ToolCard call={item.call} running={item.running} agentId={agentId} onOpenFile={onOpenFile} />
    );
  }

  if (item.type === "ask_answered") {
    return (
      <AskAnswered
        question={item.question}
        options={item.options}
        answer={item.answer}
        notes={item.notes}
      />
    );
  }

  return null;
}

function AskAnswered({
  question,
  options,
  answer,
  notes,
}: {
  question: string;
  options: AskOption[];
  answer: string | null;
  notes?: string | null;
}) {
  const selectedLabels = parseSelectedLabels(answer);

  return (
    <section
      aria-label="Answered question from Brood"
      className="rounded-xl border border-border/70 bg-muted/30 p-4"
    >
      <div className="flex items-start gap-3">
        <MessageCircleQuestion className="mt-0.5 size-5 shrink-0 text-muted-foreground" />
        <div className="min-w-0 flex-1">
          <h3 className="font-medium">{question}</h3>
          <ul className="mt-3 flex flex-col gap-2">
            {options.map((option) => {
              const chosen = selectedLabels.has(option.label);
              return (
                <li
                  key={option.label}
                  className={cn(
                    "flex items-start gap-3 rounded-lg border p-3 text-sm",
                    chosen
                      ? "border-sky-500/60 bg-background/80"
                      : "border-border/60 bg-background/30 text-muted-foreground",
                  )}
                >
                  <span className="mt-0.5 flex size-4 shrink-0 items-center justify-center">
                    {chosen ? <Check className="size-4 text-sky-600 dark:text-sky-400" /> : null}
                  </span>
                  <span className="min-w-0 flex-1">
                    <span className={chosen ? "font-medium text-foreground" : undefined}>
                      {option.label}
                    </span>
                    {option.description ? (
                      <span className="mt-0.5 block text-xs text-muted-foreground">
                        {option.description}
                      </span>
                    ) : null}
                  </span>
                </li>
              );
            })}
          </ul>
          {notes ? (
            <p className="mt-3 whitespace-pre-wrap text-sm text-muted-foreground">{notes}</p>
          ) : null}
          {answer ? (
            <div className="ml-auto mt-4 max-w-[85%] rounded-xl bg-secondary px-3 py-2 text-sm text-secondary-foreground sm:max-w-[75%]">
              <p className="text-xs font-medium text-muted-foreground">You submitted</p>
              <p className="mt-1 whitespace-pre-wrap">{answer}</p>
            </div>
          ) : null}
        </div>
      </div>
    </section>
  );
}

function parseSelectedLabels(answer: string | null): Set<string> {
  if (!answer) return new Set();
  const [firstLine] = answer.split("\n");
  const marker = "The user selected:";
  if (!firstLine || !firstLine.startsWith(marker)) return new Set();
  return new Set(
    firstLine
      .slice(marker.length)
      .split(",")
      .map((label) => label.trim())
      .filter((label) => label !== ""),
  );
}

function ThinkingBlock({ text }: { text: string }) {
  const [open, setOpen] = useState(false);

  return (
    <div aria-label="Thinking" className="text-sm text-muted-foreground">
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen((current) => !current)}
        className="inline-flex items-center gap-1 rounded-md text-left transition-colors hover:text-foreground"
      >
        <span>Thinking</span>
        <ChevronRight
          className={cn("size-3.5 shrink-0 transition-transform", open && "rotate-90")}
        />
      </button>
      {open && text.trim() !== "" ? (
        <p className="mt-1 whitespace-pre-wrap text-sm leading-6 text-muted-foreground">{text}</p>
      ) : null}
    </div>
  );
}

function ToolCard({
  call,
  running,
  agentId,
  onOpenFile,
}: {
  call: ResolvedCall;
  running: boolean;
  agentId?: string;
  onOpenFile?: (path: string, line?: number) => void;
}) {
  const failed = call.isError === true;
  const html = useHighlightedHtml(call.code, "elixir");
  const label = [
    "Tool call",
    call.description,
    failed ? "failed" : null,
    running ? "running" : null,
  ]
    .filter((part) => part != null && part !== "")
    .join(" ");

  return (
    <div
      aria-label={label}
      className={cn(
        "min-w-0 border border-border/70 text-sm",
        running && "animate-pulse motion-reduce:animate-none",
      )}
    >
      {call.description || failed ? (
        <div className="flex min-w-0 items-baseline gap-2 text-sm text-muted-foreground">
          {failed ? <FailureIcon /> : null}
          {call.description ? (
            <h3 className={cn("font-medium", failed ? "text-destructive" : "text-foreground/70")}>
              {call.description}
            </h3>
          ) : null}
        </div>
      ) : null}
      {html ? (
        <div
          className="code-viewer-shiki mt-1.5 overflow-x-auto font-mono text-xs"
          dangerouslySetInnerHTML={{ __html: html }}
        />
      ) : (
        <pre className="mt-1.5 overflow-x-auto font-mono text-xs">{call.code}</pre>
      )}
      {!running && call.text ? <CommandOutput text={call.text} /> : null}
      {agentId
        ? call.attachments?.map((attachment) => (
            <AttachmentImage
              key={attachment.sha256}
              agentId={agentId}
              sha256={attachment.sha256}
              mediaType={attachment.media_type}
            />
          ))
        : null}
      {call.diffs?.flatMap((file) =>
        file.hunks.map((hunk, index) => (
          <DiffBlock
            key={`${file.path}:${index}`}
            hunk={hunk}
            path={file.path}
            onOpenFile={onOpenFile}
          />
        )),
      )}
    </div>
  );
}

function useHighlightedHtml(code: string, language: string): string | null {
  const [html, setHtml] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    setHtml(null);
    highlightCodeToHtml(code, language)
      .then((result) => {
        if (active) setHtml(result);
      })
      .catch(() => {
        if (active) setHtml(null);
      });

    return () => {
      active = false;
    };
  }, [code, language]);

  return html;
}

function FailureIcon() {
  return (
    <CircleAlert aria-hidden="true" className="size-3.5 shrink-0 self-center text-destructive" />
  );
}

const attachmentUrls = new Map<string, string>();
const attachmentLoads = new Map<string, Promise<string>>();

function loadAttachmentUrl(agentId: string, sha256: string): Promise<string> {
  const cached = attachmentUrls.get(sha256);
  if (cached !== undefined) return Promise.resolve(cached);

  const pending = attachmentLoads.get(sha256);
  if (pending) return pending;

  const load = readAttachment(agentId, sha256)
    .then((result) => {
      const url = `data:${result.mediaType};base64,${result.data}`;
      attachmentUrls.set(sha256, url);
      attachmentLoads.delete(sha256);
      return url;
    })
    .catch((error) => {
      attachmentLoads.delete(sha256);
      throw error;
    });

  attachmentLoads.set(sha256, load);
  return load;
}

function AttachmentImage({
  agentId,
  sha256,
  mediaType,
}: {
  agentId: string;
  sha256: string;
  mediaType: string;
}) {
  const cached = attachmentUrls.get(sha256);
  const [src, setSrc] = useState<string | null>(cached ?? null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    const existing = attachmentUrls.get(sha256);
    if (existing !== undefined) {
      setSrc(existing);
      return;
    }

    let active = true;
    loadAttachmentUrl(agentId, sha256)
      .then((url) => {
        if (active) setSrc(url);
      })
      .catch(() => {
        if (active) setFailed(true);
      });

    return () => {
      active = false;
    };
  }, [agentId, sha256]);

  if (failed) {
    return (
      <div
        role="alert"
        aria-label="Attachment failed to load"
        className="mt-1.5 inline-flex items-center text-destructive"
      >
        <CircleAlert aria-hidden="true" className="size-3.5" />
      </div>
    );
  }

  if (!src) {
    return (
      <div
        aria-label={`Loading ${mediaType} attachment`}
        className="mt-1.5 h-16 w-24 bg-muted/40"
      />
    );
  }

  return (
    <img src={src} alt="Tool attachment" className="mt-1.5 max-h-36 max-w-full object-contain" />
  );
}

const OUTPUT_TAIL_LINES = 8;

function CommandOutput({ text }: { text: string }) {
  const lines = text.replace(/\n+$/, "").split("\n");
  const tail = lines.slice(-OUTPUT_TAIL_LINES);
  if (tail.length === 0) return null;

  return (
    <pre aria-label="Command output" className="command-output mt-1.5 overflow-x-auto">
      {tail.join("\n")}
    </pre>
  );
}

const DIFF_COLLAPSE_THRESHOLD = 20;
const DIFF_PREVIEW_LINES = 12;

function DiffBlock({
  hunk,
  path,
  onOpenFile,
}: {
  hunk: DiffHunk;
  path: string;
  onOpenFile?: (path: string, line?: number) => void;
}) {
  const collapsible = hunk.lines.length > DIFF_COLLAPSE_THRESHOLD;
  const [expanded, setExpanded] = useState(false);
  const detailsId = useId();

  let oldLine = hunk.start_line;
  let newLine = hunk.start_line;

  const visibleLines =
    collapsible && !expanded ? hunk.lines.slice(0, DIFF_PREVIEW_LINES) : hunk.lines;
  const hiddenCount = hunk.lines.length - visibleLines.length;

  const highlighted = useDiffHighlight(visibleLines, path);

  const clickable = Boolean(onOpenFile);

  return (
    <div className="diff-block mt-1.5">
      <div className="overflow-x-auto">
        <table className="w-full border-collapse font-mono text-xs">
          <tbody>
            {visibleLines.map((line, index) => {
              const old = line.kind === "added" ? null : oldLine++;
              const next = line.kind === "removed" ? null : newLine++;
              const tokens = highlighted?.[index];
              const targetLine = next ?? newLine;
              const openLine = () => {
                if (onOpenFile) onOpenFile(path, targetLine);
              };

              return (
                <tr
                  key={index}
                  data-kind={line.kind}
                  className={clickable ? "diff-line-clickable" : undefined}
                  onClick={clickable ? openLine : undefined}
                  onKeyDown={
                    clickable
                      ? (event) => {
                          if (event.key === "Enter" || event.key === " ") {
                            event.preventDefault();
                            openLine();
                          }
                        }
                      : undefined
                  }
                  role={clickable ? "button" : undefined}
                  tabIndex={clickable ? 0 : undefined}
                  aria-label={clickable ? `Open ${path} at line ${targetLine}` : undefined}
                >
                  <td className="diff-gutter">{old ?? ""}</td>
                  <td className="diff-gutter">{next ?? ""}</td>
                  <td className="diff-marker" aria-hidden="true">
                    {line.kind === "added" ? "+" : line.kind === "removed" ? "−" : ""}
                  </td>
                  <td className="diff-text">
                    {tokens ? <HighlightedLine tokens={tokens} /> : line.text || " "}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {collapsible ? (
        <button
          type="button"
          aria-controls={detailsId}
          aria-expanded={expanded}
          onClick={() => setExpanded((current) => !current)}
          className="diff-expand mt-1 inline-flex items-center gap-1 text-xs text-muted-foreground transition-colors hover:text-foreground"
        >
          <ChevronRight
            aria-hidden="true"
            className={cn("size-3.5 shrink-0 transition-transform", expanded && "rotate-90")}
          />
          <span>{expanded ? "Collapse diff" : `Show ${hiddenCount} more lines`}</span>
        </button>
      ) : null}
      {hunk.truncated ? <p className="diff-truncated">Diff truncated</p> : null}
    </div>
  );
}

function useDiffHighlight(lines: { text: string }[], path: string): HighlightToken[][] | null {
  const [tokens, setTokens] = useState<HighlightToken[][] | null>(null);

  const key = lines.map((line) => line.text).join("\n");

  useEffect(() => {
    let active = true;
    setTokens(null);
    highlightLinesToTokens(key.split("\n"), path)
      .then((result) => {
        if (active) setTokens(result);
      })
      .catch(() => {
        if (active) setTokens(null);
      });

    return () => {
      active = false;
    };
  }, [key, path]);

  return tokens;
}

function HighlightedLine({ tokens }: { tokens: HighlightToken[] }) {
  if (tokens.length === 0) return <>{"\u00a0"}</>;

  return (
    <>
      {tokens.map((token, index) => (
        <span
          key={index}
          className="diff-token"
          style={
            {
              "--shiki-light": token.light,
              "--shiki-dark": token.dark,
            } as React.CSSProperties
          }
        >
          {token.content}
        </span>
      ))}
    </>
  );
}
