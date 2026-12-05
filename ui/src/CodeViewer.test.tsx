import { render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

import type { FileContent } from "@/api";
import { CodeViewer } from "@/CodeViewer";
import type { ProjectFileEntry } from "@/gateway";

vi.mock("@/lib/highlight", () => ({
  highlightToHtml: vi.fn().mockResolvedValue(null),
}));

const noop = () => {};
const readStub = (_path: string): Promise<FileContent> =>
  Promise.resolve({ path: ".", kind: "text", content: "", truncated: false, bytes: 0 });

function renderViewer(
  sourceKey: string,
  files: ProjectFileEntry[],
  overrides: Partial<{
    read: (path: string) => Promise<FileContent>;
    path: string | null;
  }> = {},
) {
  return render(
    <CodeViewer
      sourceKey={sourceKey}
      files={files}
      read={overrides.read ?? readStub}
      open
      path={overrides.path ?? null}
      tabs={[]}
      reveal={null}
      width={640}
      onResize={noop}
      treeWidth={240}
      onResizeTree={noop}
      onClose={noop}
      onSelectPath={noop}
      onCloseTab={noop}
    />,
  );
}

describe("CodeViewer directory tree", () => {
  it("shows the files belonging to the current source", async () => {
    const { rerender } = renderViewer("conv-a", [{ path: "alpha.ts", kind: "file" }]);

    expect(await screen.findByText("alpha.ts")).toBeInTheDocument();

    rerender(
      <CodeViewer
        sourceKey="conv-b"
        files={[{ path: "beta.ts", kind: "file" }]}
        read={readStub}
        open
        path={null}
        tabs={[]}
        reveal={null}
        width={640}
        onResize={noop}
        treeWidth={240}
        onResizeTree={noop}
        onClose={noop}
        onSelectPath={noop}
        onCloseTab={noop}
      />,
    );

    expect(await screen.findByText("beta.ts")).toBeInTheDocument();
    expect(screen.queryByText("alpha.ts")).not.toBeInTheDocument();
  });

  it("builds a directory hierarchy from a flat path list", async () => {
    renderViewer("tree", [
      { path: "src/app/App.tsx", kind: "file" },
      { path: "src/lib/utils.ts", kind: "file" },
    ]);

    expect(await screen.findByText("src")).toBeInTheDocument();
    expect(screen.queryByText("App.tsx")).not.toBeInTheDocument();
  });
});

describe("CodeViewer file pane", () => {
  it("renders an image file as an inline data-URL image instead of text", async () => {
    const base64 = "aGVsbG8=";
    const read = vi.fn(
      (_path: string): Promise<FileContent> =>
        Promise.resolve({
          path: "logo.png",
          kind: "image",
          mime: "image/png",
          content: base64,
          truncated: false,
          bytes: 5,
        }),
    );

    renderViewer("conv-img", [{ path: "logo.png", kind: "file" }], { read, path: "logo.png" });

    const image = await screen.findByRole("img", { name: "logo.png" });
    expect(image).toHaveAttribute("src", `data:image/png;base64,${base64}`);
  });

  it("shows a read error when the file cannot be read", async () => {
    const read = vi.fn((_path: string): Promise<FileContent> => Promise.reject(new Error("binary_file")));

    renderViewer("conv-err", [{ path: "logo.png", kind: "file" }], { read, path: "logo.png" });

    expect(await screen.findByText(/binary or too large/i)).toBeInTheDocument();
  });
});
