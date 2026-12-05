import { Link } from "@tanstack/react-router";
import {
  Archive,
  LoaderCircle,
  MessageCircleQuestion,
  PanelLeftClose,
  Plus,
  Settings,
  X,
} from "lucide-react";
import { useEffect, useLayoutEffect, useRef, useState } from "react";

import type { ConversationSummary } from "@/api";
import { type AssistantReadState, unreadAssistantMessage } from "@/app/conversationReadState";
import { copyConversationId } from "@/app/copyConversationId";
import { MeshRoster } from "@/app/MeshRoster";
import { RunningProcesses } from "@/app/RunningProcesses";
import type { DeleteTarget, RenameTarget } from "@/app/types";
import { useMeshStatus } from "@/app/use-mesh-status";
import { SIDEBAR_MAX_WIDTH, SIDEBAR_MIN_WIDTH } from "@/appearance";
import { Button } from "@/components/ui/button";
import { ResizeHandle } from "@/components/ui/resize-handle";
import { type MessageHit, searchConversation } from "@/gateway";
import { SidebarActionMenu } from "@/SidebarActionMenu";
import { useIsDesktop } from "@/useMediaQuery";
import { Wordmark } from "@/Wordmark";

const SEARCH_DEBOUNCE_MS = 150;

type ConversationSidebarProps = {
  open: boolean;
  collapsed: boolean;
  width: number;
  onResize: (width: number) => void;
  conversations: ConversationSummary[];
  assistantReadState: AssistantReadState;
  assistantReadStateInitialized: boolean;
  selectedId: string | null;
  inFlight: boolean;
  creating: boolean;
  onClose: () => void;
  onCollapse: () => void;
  onNewSession: () => void;
  onOpenSettings: () => void;
  onRename: (target: RenameTarget) => void;
  onDelete: (target: DeleteTarget) => void;
  onArchive: (item: ConversationSummary, archived: boolean) => void;
  onPin: (agentId: string, pinned: boolean) => void;
};

export function ConversationSidebar({
  open,
  collapsed,
  width,
  onResize,
  conversations,
  assistantReadState,
  assistantReadStateInitialized,
  selectedId,
  inFlight,
  creating,
  onClose,
  onCollapse,
  onNewSession,
  onOpenSettings,
  onRename,
  onDelete,
  onArchive,
  onPin,
}: ConversationSidebarProps) {
  const [showArchived, setShowArchived] = useState(false);
  const [searchQuery, setSearchQuery] = useState("");
  const [searchHits, setSearchHits] = useState<MessageHit[]>([]);
  const [showTopScrollGradient, setShowTopScrollGradient] = useState(false);
  const [showBottomScrollGradient, setShowBottomScrollGradient] = useState(false);
  const conversationListRef = useRef<HTMLElement>(null);
  const mesh = useMeshStatus();

  useEffect(() => {
    const trimmed = searchQuery.trim();
    if (!trimmed) {
      setSearchHits([]);
      return;
    }

    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      void searchConversation(trimmed, { archived: showArchived }, controller.signal).then(
        (payload) => {
          if (!controller.signal.aborted) setSearchHits(payload.results);
        },
        (error: unknown) => {
          if (error instanceof DOMException && error.name === "AbortError") return;
        },
      );
    }, SEARCH_DEBOUNCE_MS);

    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [searchQuery, showArchived]);

  const archivedCount = conversations.filter((item) => item.archived).length;
  const visibleConversations = conversations.filter((item) => item.archived === showArchived);

  const updateScrollGradients = () => {
    const list = conversationListRef.current;
    if (!list) return;

    const hasScrolledPastTop = list.scrollTop > 0;
    const hasMoreBelow = list.scrollTop + list.clientHeight < list.scrollHeight - 1;

    setShowTopScrollGradient((current) =>
      current === hasScrolledPastTop ? current : hasScrolledPastTop,
    );
    setShowBottomScrollGradient((current) => (current === hasMoreBelow ? current : hasMoreBelow));
  };

  useLayoutEffect(() => {
    updateScrollGradients();
  });

  const renderSession = (item: ConversationSummary) => {
    const running = item.running || (item.id === selectedId && inFlight);
    const awaiting = item.awaiting === true;
    const unread =
      item.id !== selectedId &&
      unreadAssistantMessage(assistantReadState, item, assistantReadStateInitialized);
    const actions = [
      {
        label: "Copy conversation ID",
        onSelect: () => void copyConversationId(item.id),
      },
      {
        label: "Rename",
        separatorBefore: true,
        onSelect: () =>
          onRename({
            kind: "conversation",
            id: item.id,
            name: item.title,
          }),
      },
      {
        label: item.pinned ? "Unpin" : "Pin",
        onSelect: () => onPin(item.id, !item.pinned),
      },
      {
        label: item.archived ? "Unarchive" : "Archive",
        onSelect: () => onArchive(item, !item.archived),
      },
      {
        label: "Delete",
        destructive: true,
        separatorBefore: true,
        onSelect: () => onDelete({ kind: "conversation", item }),
      },
    ];

    return (
      <div
        key={item.id}
        data-conversation-row
        className={`group/row flex min-w-0 items-center rounded-lg transition-colors ${
          item.id === selectedId
            ? "bg-sidebar-accent text-sidebar-accent-foreground"
            : unread
              ? "text-sidebar-foreground hover:bg-sidebar-accent/70"
              : "text-muted-foreground hover:bg-sidebar-accent/70 hover:text-sidebar-foreground"
        }`}
      >
        <Link
          to="/agents/$agentId"
          params={{ agentId: item.id }}
          aria-label={item.title}
          onClick={onClose}
          className="min-w-0 flex-1 truncate px-2 py-1 text-left outline-none"
        >
          <span className={unread ? "font-medium" : undefined}>{item.title}</span>
        </Link>
        {unread ? (
          <span
            aria-label={`${item.title} has unread messages`}
            title="Unread agent message"
            className="mr-1 size-2 shrink-0 rounded-full bg-primary"
          />
        ) : null}
        {awaiting ? (
          <div className="relative mr-1 size-7 shrink-0">
            <MessageCircleQuestion
              aria-label={`${item.title} is waiting for your answer`}
              className="absolute inset-0 m-auto size-3.5 text-sky-600 transition-opacity group-hover/row:opacity-0 group-focus-within/row:opacity-0 dark:text-sky-400"
            />
            <SidebarActionMenu label={item.title} className="absolute inset-0" actions={actions} />
          </div>
        ) : running ? (
          <div className="relative mr-1 size-7 shrink-0">
            <LoaderCircle
              aria-label={`${item.title} is responding`}
              className="absolute inset-0 m-auto size-3.5 animate-spin text-muted-foreground transition-opacity group-hover/row:opacity-0 group-focus-within/row:opacity-0"
            />
            <SidebarActionMenu label={item.title} className="absolute inset-0" actions={actions} />
          </div>
        ) : (
          <SidebarActionMenu label={item.title} actions={actions} />
        )}
      </div>
    );
  };

  const isDesktop = useIsDesktop();

  return (
    <aside
      id="conversation-sidebar"
      aria-label="Conversation sidebar"
      data-mobile-open={open}
      data-collapsed={collapsed}
      style={isDesktop ? { width } : undefined}
      className={`absolute inset-y-0 left-0 z-20 flex w-[var(--drawer-width)] shrink-0 flex-col bg-sidebar text-sidebar-foreground md:relative md:z-auto ${
        collapsed ? "md:hidden" : ""
      }`}
    >
      <div data-sidebar-header className="z-10 shrink-0 bg-sidebar">
        <header className="flex h-14 items-center justify-between px-4">
          <Wordmark height={18} className="text-sidebar-foreground" />
          <div className="flex items-center gap-1">
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label="Collapse conversations"
              className="hidden md:inline-flex"
              onClick={onCollapse}
            >
              <PanelLeftClose />
            </Button>
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label="Close conversations"
              className="md:hidden"
              onClick={onClose}
            >
              <X />
            </Button>
          </div>
        </header>

        <footer className="flex shrink-0 items-center gap-2 px-3 pb-3 md:h-9 md:px-3 md:pb-0">
          <Button
            type="button"
            variant="ghost"
            className="h-11 min-w-0 flex-1 justify-start gap-2 rounded-xl px-3 text-sidebar-foreground hover:bg-sidebar-accent md:h-9 md:rounded-lg md:px-2.5"
            onClick={onNewSession}
            disabled={creating}
          >
            <Plus />
            New session
          </Button>
          <Button
            type="button"
            size="icon-lg"
            variant="ghost"
            aria-label="Settings"
            className="size-11 text-muted-foreground hover:bg-sidebar-accent md:size-9"
            onClick={onOpenSettings}
          >
            <Settings aria-hidden="true" className="size-4" />
          </Button>
        </footer>
      </div>

      <div className="relative flex min-h-0 flex-1">
        <nav
          ref={conversationListRef}
          aria-label="Conversations"
          onScroll={updateScrollGradients}
          className="flex-1 space-y-3 overflow-y-auto px-2 py-3"
        >
          <div
            role="group"
            aria-label="Conversation filter"
            className="flex items-center gap-1 px-2"
          >
            <Button
              type="button"
              size="sm"
              variant="ghost"
              aria-pressed={!showArchived}
              onClick={() => setShowArchived(false)}
              className="h-7 flex-1 justify-start px-2 text-muted-foreground aria-pressed:bg-sidebar-accent aria-pressed:text-sidebar-foreground"
            >
              Active
            </Button>
            <Button
              type="button"
              size="sm"
              variant="ghost"
              aria-pressed={showArchived}
              onClick={() => setShowArchived(true)}
              className="h-7 flex-1 justify-start gap-1.5 px-2 text-muted-foreground aria-pressed:bg-sidebar-accent aria-pressed:text-sidebar-foreground"
            >
              <Archive aria-hidden="true" className="size-3.5" />
              Archived
              {archivedCount ? (
                <span aria-hidden="true" className="label-mono opacity-70">
                  {archivedCount}
                </span>
              ) : null}
            </Button>
          </div>

          <label className="sr-only" htmlFor="conversation-search">
            Search messages
          </label>
          <input
            id="conversation-search"
            type="search"
            value={searchQuery}
            onChange={(event) => setSearchQuery(event.target.value)}
            placeholder="Search messages"
            className="h-7 w-full border border-border bg-transparent px-2 outline-none placeholder:text-muted-foreground"
          />

          {searchHits.length > 0 ? (
            <ul aria-label="Search results" className="space-y-0.5">
              {searchHits.map((hit) => (
                <li key={`${hit.agent_id}:${hit.message_index}`}>
                  <Link
                    to="/agents/$agentId"
                    params={{ agentId: hit.agent_id }}
                    onClick={onClose}
                    className="block border border-border px-2 py-1"
                  >
                    <span className="flex min-w-0 items-center gap-1.5">
                      <span className="min-w-0 flex-1 truncate">{hit.title}</span>
                      <span className="label-mono">{hit.role === "user" ? ">" : "•"}</span>
                    </span>
                    <span className="meta-mono">{hit.agent_id}</span>
                    <span className="block truncate">
                      <HighlightedSnippet text={hit.snippet} query={searchQuery} />
                    </span>
                  </Link>
                </li>
              ))}
            </ul>
          ) : null}

          <RunningProcesses />

          <MeshRoster mesh={mesh} />

          <div className="space-y-0.5">{visibleConversations.map(renderSession)}</div>
        </nav>
        {showTopScrollGradient ? (
          <div
            aria-hidden="true"
            data-scroll-edge="top"
            className="pointer-events-none absolute inset-x-0 top-0 z-10 h-8 bg-gradient-to-b from-sidebar via-sidebar/70 to-transparent"
          />
        ) : null}
        {showBottomScrollGradient ? (
          <div
            aria-hidden="true"
            data-scroll-edge="bottom"
            className="pointer-events-none absolute inset-x-0 bottom-0 z-10 h-8 bg-gradient-to-t from-sidebar via-sidebar/70 to-transparent"
          />
        ) : null}
      </div>
      {collapsed ? null : (
        <ResizeHandle
          side="right"
          getSize={() => width}
          min={SIDEBAR_MIN_WIDTH}
          max={SIDEBAR_MAX_WIDTH}
          onResize={onResize}
          label="Resize conversation sidebar"
        />
      )}
    </aside>
  );
}

function HighlightedSnippet({ text, query }: { text: string; query: string }) {
  const needle = query.trim();
  if (!needle) return text;
  const escaped = needle.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return text.split(new RegExp(`(${escaped})`, "i")).map((part, index) =>
    part.toLowerCase() === needle.toLowerCase() ? <mark key={index}>{part}</mark> : part,
  );
}
