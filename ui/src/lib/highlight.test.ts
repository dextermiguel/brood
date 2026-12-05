import { describe, expect, it } from "vitest";

import {
  highlightCodeToHtml,
  highlightLinesToTokens,
  highlightToHtml,
  languageForPath,
} from "@/lib/highlight";

describe("languageForPath", () => {
  it("maps the requested languages by extension", () => {
    expect(languageForPath("README.md")).toBe("markdown");
    expect(languageForPath("lib/pilot/conversation.ex")).toBe("elixir");
    expect(languageForPath("mix.exs")).toBe("elixir");
    expect(languageForPath("src/app/store/uiSlice.ts")).toBe("typescript");
    expect(languageForPath("src/App.tsx")).toBe("tsx");
    expect(languageForPath("vite.config.js")).toBe("javascript");
    expect(languageForPath("package.json")).toBe("json");
  });

  it("returns null for unknown extensions and extensionless files", () => {
    expect(languageForPath("mystery.zzz")).toBeNull();
    expect(languageForPath("Dockerfile")).toBeNull();
  });
});

describe("highlightToHtml", () => {
  // Each sample contains a token the grammar must recognize as a keyword or
  // string, so a successful highlight wraps it in a colored span rather than
  // leaving it as bare text. We assert the token is styled, which only holds
  // when the correct grammar actually parsed the source.
  const cases: Array<{ name: string; path: string; code: string; token: string }> = [
    { name: "markdown", path: "doc.md", code: "# Heading\n\n**bold** text", token: "Heading" },
    { name: "elixir", path: "mod.ex", code: "defmodule Foo do\n  :ok\nend", token: "defmodule" },
    {
      name: "typescript",
      path: "a.ts",
      code: "export const x: number = 1;",
      token: "const",
    },
    {
      name: "javascript",
      path: "a.js",
      code: "function greet() { return 42; }",
      token: "function",
    },
    { name: "json", path: "a.json", code: '{ "key": "value" }', token: "key" },
  ];

  for (const { name, path, code, token } of cases) {
    it(`highlights ${name} into dual-theme token spans`, async () => {
      const html = await highlightToHtml(code, path);
      expect(html).not.toBeNull();
      const markup = html as string;
      // Shiki wraps output in a `.shiki` pre. Dual-theme output must carry BOTH
      // colors as `--shiki-light` AND `--shiki-dark` custom properties. A baked
      // default (defaultColor: "light") instead writes the light color inline
      // as `color:` and emits only `--shiki-dark`; that inline style then beats
      // the `.dark` stylesheet rule and pins the viewer to the light theme even
      // in dark mode (the reported bug). Requiring both variables locks in the
      // CSS-variable mode the `.code-viewer-shiki` rules in style.css depend on.
      expect(markup).toContain('class="shiki');
      expect(markup).toContain("--shiki-light");
      expect(markup).toContain("--shiki-dark");
      // The keyword/string token must sit inside a span that carries the theme
      // variables, proving the grammar parsed it rather than emitting one plain
      // text node.
      const tokenSpan = new RegExp(`<span[^>]*style="[^"]*--shiki-dark:[^"]*"[^>]*>[^<]*${token}`);
      expect(markup).toMatch(tokenSpan);
    });
  }

  it("returns null for unsupported files so the caller can fall back to raw text", async () => {
    expect(await highlightToHtml("binary-ish", "image.png")).toBeNull();
  });
});

describe("highlightCodeToHtml", () => {
  it("highlights an explicitly named language without a path", async () => {
    const html = await highlightCodeToHtml("defmodule Foo do\n  :ok\nend", "elixir");
    expect(html).not.toBeNull();
    const markup = html as string;
    expect(markup).toContain('class="shiki');
    expect(markup).toContain("--shiki-light");
    expect(markup).toContain("--shiki-dark");
    expect(markup).toMatch(/<span[^>]*style="[^"]*--shiki-dark:[^"]*"[^>]*>[^<]*defmodule/);
  });
});

describe("highlightLinesToTokens", () => {
  it("tokenizes each line independently and aligns tokens by input order", async () => {
    const lines = ["export const x = 1;", "function greet() {}"];
    const result = await highlightLinesToTokens(lines, "a.ts");

    expect(result).not.toBeNull();
    const tokensByLine = result as NonNullable<typeof result>;
    // One token array per input line, in the same order.
    expect(tokensByLine).toHaveLength(2);

    // Reassembling a line's token contents must reproduce that line exactly,
    // proving the tokens cover the whole line with nothing dropped or reordered.
    expect(tokensByLine[0]!.map((token) => token.content).join("")).toBe(lines[0]);
    expect(tokensByLine[1]!.map((token) => token.content).join("")).toBe(lines[1]);

    // The `const` keyword must be its own token carrying both theme colors,
    // which only holds when the TypeScript grammar actually parsed the line.
    const keyword = tokensByLine[0]!.find((token) => token.content === "const");
    expect(keyword).toBeDefined();
    expect(keyword?.light).toMatch(/^#/);
    expect(keyword?.dark).toMatch(/^#/);
    expect(keyword?.light).not.toBe(keyword?.dark);
  });

  it("does not carry grammar state across lines", async () => {
    // A lone unterminated string on the first line must not bleed into the
    // second: each line is tokenized on its own, so the `const` keyword below
    // is still recognized as a keyword rather than swallowed by an open string.
    const result = await highlightLinesToTokens(['const s = "open', "const n = 1;"], "a.ts");

    expect(result).not.toBeNull();
    const tokensByLine = result as NonNullable<typeof result>;
    const keyword = tokensByLine[1]!.find((token) => token.content === "const");
    expect(keyword).toBeDefined();
    expect(keyword?.dark).toMatch(/^#/);
  });

  it("returns null for unsupported files so the diff falls back to raw text", async () => {
    expect(await highlightLinesToTokens(["anything"], "image.png")).toBeNull();
  });
});
