import { PanelRightOpen } from "lucide-react";
import { useCallback, useEffect, useState } from "react";

import { usePilotStore } from "@/app/store/PilotStoreProvider";
import {
  selectCodeViewerOpen,
  selectCodeViewerPath,
  selectCodeViewerReveal,
  selectCodeViewerTabs,
} from "@/app/store/selectors";
import { useResourceActions } from "@/app/useResourceActions";
import { CodeViewer } from "@/CodeViewer";
import { Button } from "@/components/ui/button";
import type { FileContent } from "@/api";
import type { ProjectFile, ProjectFileEntry } from "@/gateway";

function toFileContent(file: ProjectFile): FileContent {
  return {
    path: file.path,
    kind: "text",
    content: file.content,
    truncated: false,
    bytes: file.bytes,
  };
}

export function PilotCodeViewer() {
  const { listProjectFiles, readProjectFile } = useResourceActions();
  const [files, setFiles] = useState<ProjectFileEntry[]>([]);
  const [projectRoot, setProjectRoot] = useState("");
  const open = usePilotStore(selectCodeViewerOpen);
  const path = usePilotStore(selectCodeViewerPath);
  const tabs = usePilotStore(selectCodeViewerTabs);
  const reveal = usePilotStore(selectCodeViewerReveal);
  const width = usePilotStore((state) => state.codeViewerWidth);
  const treeWidth = usePilotStore((state) => state.codeViewerTreeWidth);
  const setOpen = usePilotStore((state) => state.setCodeViewerOpen);
  const setPath = usePilotStore((state) => state.setCodeViewerPath);
  const closeTab = usePilotStore((state) => state.closeCodeViewerTab);
  const setWidth = usePilotStore((state) => state.setCodeViewerWidth);
  const setTreeWidth = usePilotStore((state) => state.setCodeViewerTreeWidth);

  const read = useCallback(
    async (filePath: string) => toFileContent(await readProjectFile(filePath)),
    [readProjectFile],
  );

  useEffect(() => {
    let active = true;
    void listProjectFiles().then(
      (result) => {
        if (!active) return;
        setFiles(result.files);
        setProjectRoot(result.projectRoot);
      },
      () => {
        if (!active) return;
        setFiles([]);
        setProjectRoot("");
      },
    );
    return () => {
      active = false;
    };
  }, [listProjectFiles]);

  if (!open) return null;

  return (
    <CodeViewer
      sourceKey={projectRoot || "project"}
      files={files}
      read={read}
      open={open}
      path={path}
      tabs={tabs}
      reveal={reveal}
      width={width}
      onResize={setWidth}
      treeWidth={treeWidth}
      onResizeTree={setTreeWidth}
      onClose={() => setOpen(false)}
      onSelectPath={setPath}
      onCloseTab={closeTab}
    />
  );
}

export function CodeViewerToggle() {
  const open = usePilotStore(selectCodeViewerOpen);
  const setOpen = usePilotStore((state) => state.setCodeViewerOpen);

  if (open) return null;

  return (
    <Button
      size="icon"
      variant="ghost"
      aria-label="Open code viewer"
      aria-expanded={open}
      className="size-9 border border-border bg-card hover:bg-muted"
      onClick={() => setOpen(true)}
    >
      <PanelRightOpen className="size-4" />
    </Button>
  );
}
