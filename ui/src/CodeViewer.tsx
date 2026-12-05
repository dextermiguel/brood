import { ChevronRight, FileCode, FileText, FolderClosed, FolderOpen, X } from "lucide-react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";

import { type FileContent, type FileEntry } from "@/api";
import type { CodeViewerReveal } from "@/app/store/uiSlice";
import {
  CODE_VIEWER_MAX_WIDTH,
  CODE_VIEWER_MIN_WIDTH,
  CODE_VIEWER_TREE_MAX_WIDTH,
  CODE_VIEWER_TREE_MIN_WIDTH,
} from "@/appearance";
import { Button } from "@/components/ui/button";
import { ResizeHandle } from "@/components/ui/resize-handle";
import type { ProjectFileEntry } from "@/gateway";
import { highlightToHtml } from "@/lib/highlight";
import { cn } from "@/lib/utils";
import { useIsDesktop } from "@/useMediaQuery";

type CodeViewerProps = {
  sourceKey: string;
  files: ProjectFileEntry[];
  read: (path: string) => Promise<FileContent>;
  open: boolean;
  path: string | null;
  tabs: string[];
  reveal: CodeViewerReveal | null;
  width: number;
  onResize: (width: number) => void;
  treeWidth: number;
  onResizeTree: (width: number) => void;
  onClose: () => void;
  onSelectPath: (path: string) => void;
  onCloseTab: (path: string) => void;
};

export function CodeViewer({
  sourceKey,
  files,
  read,
  open,
  path,
  tabs,
  reveal,
  width,
  onResize,
  treeWidth,
  onResizeTree,
  onClose,
  onSelectPath,
  onCloseTab,
}: CodeViewerProps) {
  const isDesktop = useIsDesktop();

  if (!open) return null;

  return (
    <aside
      aria-label="Code viewer"
      style={isDesktop ? { width } : undefined}
      className="relative z-20 flex h-full w-[min(46rem,80vw)] shrink-0 flex-col border-l border-border bg-background"
    >
      <ResizeHandle
        side="left"
        getSize={() => width}
        min={CODE_VIEWER_MIN_WIDTH}
        max={CODE_VIEWER_MAX_WIDTH}
        onResize={onResize}
        label="Resize code viewer"
      />
      <header className="flex items-center justify-between gap-2 border-b border-border px-3 py-2">
        <div className="flex items-center gap-2 text-sm font-medium">
          <FileCode className="size-4 text-muted-foreground" />
          <span>Code</span>
        </div>
        <Button size="icon-sm" variant="ghost" aria-label="Close code viewer" onClick={onClose}>
          <X className="size-4" />
        </Button>
      </header>
      <TabStrip tabs={tabs} activePath={path} onSelectPath={onSelectPath} onCloseTab={onCloseTab} />
      <div className="flex min-h-0 flex-1">
        <DirectoryTree
          sourceKey={sourceKey}
          files={files}
          selectedPath={path}
          onSelectPath={onSelectPath}
          width={treeWidth}
          onResize={onResizeTree}
        />
        <FilePane sourceKey={sourceKey} read={read} path={path} reveal={reveal} />
      </div>
    </aside>
  );
}

type TabStripProps = {
  tabs: string[];
  activePath: string | null;
  onSelectPath: (path: string) => void;
  onCloseTab: (path: string) => void;
};

function basename(path: string): string {
  const parts = path.split("/");
  return parts[parts.length - 1] || path;
}

function TabStrip({ tabs, activePath, onSelectPath, onCloseTab }: TabStripProps) {
  if (tabs.length === 0) return null;

  return (
    <div
      role="tablist"
      aria-label="Open files"
      className="flex shrink-0 items-stretch overflow-x-auto border-b border-border bg-sidebar/40"
    >
      {tabs.map((tab) => {
        const active = tab === activePath;
        return (
          <div
            key={tab}
            className={cn(
              "group flex shrink-0 items-center gap-1 border-r border-border pl-3 pr-1.5 text-xs",
              active
                ? "bg-background font-medium text-foreground"
                : "text-muted-foreground hover:bg-muted",
            )}
          >
            <button
              type="button"
              role="tab"
              aria-selected={active}
              title={tab}
              className="max-w-[12rem] truncate py-1.5 text-left"
              onClick={() => onSelectPath(tab)}
            >
              {basename(tab)}
            </button>
            <button
              type="button"
              aria-label={`Close ${basename(tab)}`}
              className="flex size-4 shrink-0 items-center justify-center rounded-sm text-muted-foreground opacity-0 hover:bg-border hover:text-foreground focus-visible:opacity-100 group-hover:opacity-100"
              onClick={(event) => {
                event.stopPropagation();
                onCloseTab(tab);
              }}
            >
              <X className="size-3" />
            </button>
          </div>
        );
      })}
    </div>
  );
}

type DirectoryTreeProps = {
  sourceKey: string;
  files: ProjectFileEntry[];
  selectedPath: string | null;
  onSelectPath: (path: string) => void;
  width: number;
  onResize: (width: number) => void;
};

function DirectoryTree({
  sourceKey,
  files,
  selectedPath,
  onSelectPath,
  width,
  onResize,
}: DirectoryTreeProps) {
  const entries = useMemo(() => entriesFromFlat(files), [files]);

  return (
    <div className="relative flex shrink-0" style={{ width }}>
      <nav
        aria-label="Files"
        className="min-w-0 flex-1 overflow-y-auto border-r border-border bg-sidebar/40 py-1.5"
      >
        <DirectoryNode
          key={sourceKey}
          entries={entries}
          path="."
          depth={0}
          expanded
          selectedPath={selectedPath}
          onSelectPath={onSelectPath}
        />
      </nav>
      <ResizeHandle
        side="right"
        getSize={() => width}
        min={CODE_VIEWER_TREE_MIN_WIDTH}
        max={CODE_VIEWER_TREE_MAX_WIDTH}
        onResize={onResize}
        label="Resize file tree"
      />
    </div>
  );
}

type DirectoryNodeProps = {
  entries: FileEntry[];
  path: string;
  depth: number;
  expanded: boolean;
  selectedPath: string | null;
  onSelectPath: (path: string) => void;
};

function DirectoryNode({
  entries,
  path,
  depth,
  expanded,
  selectedPath,
  onSelectPath,
}: DirectoryNodeProps) {
  if (!expanded) return null;

  const children = childrenOf(entries, path);

  return (
    <ul>
      {children.map((entry) => (
        <TreeEntry
          key={entry.path}
          entries={entries}
          entry={entry}
          depth={depth}
          selectedPath={selectedPath}
          onSelectPath={onSelectPath}
        />
      ))}
    </ul>
  );
}

type TreeEntryProps = {
  entries: FileEntry[];
  entry: FileEntry;
  depth: number;
  selectedPath: string | null;
  onSelectPath: (path: string) => void;
};

function TreeEntry({ entries, entry, depth, selectedPath, onSelectPath }: TreeEntryProps) {
  const [expanded, setExpanded] = useState(false);
  const indent = { paddingLeft: `${0.5 + depth * 0.75}rem` };

  if (entry.type === "directory") {
    return (
      <li>
        <button
          type="button"
          style={indent}
          className={cn(
            "flex w-full items-center gap-1 py-1 pr-2 text-left text-xs text-foreground hover:bg-muted",
            entry.ignored && "opacity-50",
          )}
          onClick={() => setExpanded((value) => !value)}
        >
          <ChevronRight
            className={cn(
              "size-3 shrink-0 text-muted-foreground transition-transform",
              expanded && "rotate-90",
            )}
          />
          {expanded ? (
            <FolderOpen className="size-3.5 shrink-0 text-muted-foreground" />
          ) : (
            <FolderClosed className="size-3.5 shrink-0 text-muted-foreground" />
          )}
          <span className="truncate">{entry.name}</span>
        </button>
        <DirectoryNode
          entries={entries}
          path={entry.path}
          depth={depth + 1}
          expanded={expanded}
          selectedPath={selectedPath}
          onSelectPath={onSelectPath}
        />
      </li>
    );
  }

  const selected = selectedPath === entry.path;

  return (
    <li>
      <button
        type="button"
        style={indent}
        aria-current={selected}
        className={cn(
          "flex w-full items-center gap-1 py-1 pr-2 text-left text-xs hover:bg-muted",
          selected ? "bg-muted font-medium text-foreground" : "text-muted-foreground",
          entry.ignored && "opacity-50",
        )}
        onClick={() => onSelectPath(entry.path)}
      >
        <span className="size-3 shrink-0" />
        <FileText className="size-3.5 shrink-0" />
        <span className="truncate">{entry.name}</span>
      </button>
    </li>
  );
}

function FilePane({
  sourceKey,
  read,
  path,
  reveal,
}: {
  sourceKey: string;
  read: (path: string) => Promise<FileContent>;
  path: string | null;
  reveal: CodeViewerReveal | null;
}) {
  const [file, setFile] = useState<FileContent | null>(null);
  const [html, setHtml] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<string | null>(null);

  const load = useCallback(() => {
    if (!path) {
      contentRef.current = null;
      setFile(null);
      setHtml(null);
      setError(null);
      return () => {};
    }
    let active = true;
    setLoading(true);
    setError(null);
    setHtml(null);
    read(path)
      .then(async (result) => {
        if (!active) return;
        contentRef.current = result.content;
        setFile(result);
        setError(null);
        if (result.kind === "image") {
          setHtml(null);
          return;
        }
        const highlighted = await highlightToHtml(result.content, path);
        if (active) setHtml(highlighted);
      })
      .catch(() => {
        if (active) {
          setError("Could not read this file. It may be binary or too large.");
        }
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [read, path]);

  useEffect(() => load(), [load, sourceKey]);

  const handledRevealNonce = useRef<number | null>(null);
  useEffect(() => {
    const container = scrollRef.current;
    if (!container || !reveal || !path || reveal.path !== path) return;
    if (loading || (!html && !file)) return;
    if (handledRevealNonce.current === reveal.nonce) return;

    const raf = requestAnimationFrame(() => {
      handledRevealNonce.current = reveal.nonce;
      const target = findLineElement(container, reveal.line, file?.content ?? null);
      if (target) {
        centerInScroll(container, target);
        flashLine(target);
      } else {
        approximateScroll(container, reveal.line, file?.content ?? null);
      }
    });
    return () => cancelAnimationFrame(raf);
  }, [reveal, path, html, file, loading]);

  if (!path) {
    return (
      <div className="flex flex-1 items-center justify-center p-6 text-sm text-muted-foreground">
        Select a file to view its contents.
      </div>
    );
  }

  return (
    <div className="flex min-w-0 flex-1 flex-col">
      <div className="flex items-center gap-2 border-b border-border px-3 py-1.5 font-mono text-xs text-muted-foreground">
        <span className="truncate">{path}</span>
        {file?.truncated ? (
          <span className="shrink-0 rounded-sm bg-muted px-1.5 py-0.5 text-[0.65rem] uppercase tracking-wide">
            Truncated
          </span>
        ) : null}
      </div>
      <div ref={scrollRef} className="min-h-0 flex-1 overflow-auto">
        {loading ? (
          <p className="p-4 text-xs text-muted-foreground">Loading…</p>
        ) : error ? (
          <p className="p-4 text-xs text-destructive">{error}</p>
        ) : file?.kind === "image" ? (
          <div className="flex min-h-full items-center justify-center p-4">
            <img
              src={`data:${file.mime ?? "image/png"};base64,${file.content}`}
              alt={basename(path)}
              className="max-h-full max-w-full object-contain"
            />
          </div>
        ) : html ? (
          <div
            className="code-viewer-shiki text-xs leading-relaxed"
            dangerouslySetInnerHTML={{ __html: html }}
          />
        ) : (
          <pre className="m-0 min-h-full whitespace-pre p-4 font-mono text-xs leading-relaxed text-foreground">
            {file?.content ?? ""}
          </pre>
        )}
      </div>
    </div>
  );
}

function entriesFromFlat(files: ProjectFileEntry[]): FileEntry[] {
  const byPath = new Map<string, FileEntry>();

  const ensureDir = (path: string) => {
    if (path === "" || path === ".") return;
    if (byPath.has(path)) return;
    const name = path.split("/").pop() ?? path;
    byPath.set(path, { name, path, type: "directory", ignored: false });
    const parent = path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "";
    if (parent) ensureDir(parent);
  };

  for (const file of files) {
    const path = file.path.replace(/^\/+/, "");
    if (!path) continue;
    const parent = path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "";
    if (parent) ensureDir(parent);
    const name = path.split("/").pop() ?? path;
    byPath.set(path, {
      name,
      path,
      type: file.kind === "dir" ? "directory" : "file",
      ignored: false,
    });
  }

  return [...byPath.values()];
}

function childrenOf(entries: FileEntry[], dirPath: string): FileEntry[] {
  const prefix = dirPath === "." || dirPath === "" ? "" : `${dirPath}/`;
  return entries
    .filter((entry) => {
      if (prefix === "") return !entry.path.includes("/");
      if (!entry.path.startsWith(prefix)) return false;
      return !entry.path.slice(prefix.length).includes("/");
    })
    .sort((left, right) => {
      if (left.type !== right.type) return left.type === "directory" ? -1 : 1;
      return left.name.localeCompare(right.name);
    });
}

function findLineElement(
  container: HTMLElement,
  line: number,
  _content: string | null,
): HTMLElement | null {
  const lines = container.querySelectorAll<HTMLElement>(".shiki .line");
  if (lines.length === 0) return null;
  const index = Math.min(Math.max(line - 1, 0), lines.length - 1);
  return lines[index] ?? null;
}

function centerInScroll(container: HTMLElement, target: HTMLElement): void {
  const containerRect = container.getBoundingClientRect();
  const targetRect = target.getBoundingClientRect();
  const delta =
    targetRect.top - containerRect.top - container.clientHeight / 2 + targetRect.height / 2;
  container.scrollTop += delta;
}

function approximateScroll(container: HTMLElement, line: number, content: string | null): void {
  if (!content) return;
  const total = content.split("\n").length;
  if (total <= 0) return;
  const ratio = Math.min(Math.max((line - 1) / total, 0), 1);
  container.scrollTop = ratio * container.scrollHeight - container.clientHeight / 2;
}

function flashLine(target: HTMLElement): void {
  target.classList.remove("code-viewer-line-flash");
  void target.offsetWidth;
  target.classList.add("code-viewer-line-flash");
  window.setTimeout(() => {
    target.classList.remove("code-viewer-line-flash");
  }, 1400);
}
