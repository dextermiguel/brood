import type { Highlighter } from "shiki";

// Shiki carries a WASM regex engine plus TextMate grammars, so we keep a single
// highlighter for the whole app and load languages lazily as files are opened.
// Two themes are registered up front; the viewer renders both and CSS picks the
// active one from the `.dark` class (see `.shiki` rules in style.css).
export const SHIKI_LIGHT_THEME = "github-light";
export const SHIKI_DARK_THEME = "github-dark";

// Extension → Shiki language id. Unmapped files fall back to plain text, which
// still renders (just without token colors) rather than throwing.
const EXTENSION_LANGUAGE: Record<string, string> = {
  ex: "elixir",
  exs: "elixir",
  ts: "typescript",
  tsx: "tsx",
  js: "javascript",
  jsx: "jsx",
  mjs: "javascript",
  cjs: "javascript",
  json: "json",
  jsonc: "json",
  css: "css",
  scss: "scss",
  html: "html",
  md: "markdown",
  markdown: "markdown",
  sh: "bash",
  bash: "bash",
  zsh: "bash",
  py: "python",
  rb: "ruby",
  go: "go",
  rs: "rust",
  java: "java",
  c: "c",
  h: "c",
  cpp: "cpp",
  hpp: "cpp",
  yml: "yaml",
  yaml: "yaml",
  toml: "toml",
  sql: "sql",
  php: "php",
  swift: "swift",
  kt: "kotlin",
  ex_s: "elixir",
  heex: "html",
  eex: "html",
};

export function languageForPath(path: string): string | null {
  const name = path.split("/").pop() ?? path;
  const extension = name.includes(".") ? (name.split(".").pop() ?? "") : "";
  return EXTENSION_LANGUAGE[extension.toLowerCase()] ?? null;
}

let highlighterPromise: Promise<Highlighter> | null = null;

function getHighlighter(): Promise<Highlighter> {
  if (!highlighterPromise) {
    highlighterPromise = import("shiki").then(({ createHighlighter }) =>
      createHighlighter({
        themes: [SHIKI_LIGHT_THEME, SHIKI_DARK_THEME],
        langs: [],
      }),
    );
  }
  return highlighterPromise;
}

/**
 * Highlights `code` to dual-theme HTML for an explicitly named Shiki language.
 * Returns `null` when the language cannot be loaded or Shiki failed, so the
 * caller can render the raw text.
 */
export async function highlightCodeToHtml(code: string, language: string): Promise<string | null> {
  try {
    const highlighter = await getHighlighter();

    if (!highlighter.getLoadedLanguages().includes(language)) {
      await highlighter.loadLanguage(language as Parameters<Highlighter["loadLanguage"]>[0]);
    }

    return highlighter.codeToHtml(code, {
      lang: language,
      themes: { light: SHIKI_LIGHT_THEME, dark: SHIKI_DARK_THEME },
      // `false` emits both colors as `--shiki-light`/`--shiki-dark` CSS
      // variables rather than baking one theme in as an inline `color:`. The
      // `.code-viewer-shiki` rules in style.css pick the active variable off the
      // `.dark` class. Using a concrete default (e.g. "light") writes the light
      // color inline, which wins over the stylesheet and pins the viewer to the
      // light theme even in dark mode.
      defaultColor: false,
    });
  } catch {
    return null;
  }
}

/**
 * Highlights `code` to dual-theme HTML. Returns `null` when the content cannot
 * be highlighted (unknown/unsupported language, or Shiki failed to load), so
 * the caller can fall back to rendering the raw text.
 */
export async function highlightToHtml(code: string, path: string): Promise<string | null> {
  const language = languageForPath(path);
  if (!language) return null;
  return highlightCodeToHtml(code, language);
}

// A single highlighted run of text: its content plus the dual-theme colors
// Shiki resolved for it. Colors are emitted as CSS custom properties so the
// same span can follow the app's light/dark toggle.
export type HighlightToken = { content: string; light: string; dark: string };

/**
 * Tokenizes each line of `lines` independently for the language inferred from
 * `path`, returning one token array per input line in the same order. Returns
 * `null` when the language is unknown or Shiki failed to load, so callers can
 * fall back to rendering the raw text.
 *
 * Each line is tokenized on its own rather than as one joined block: a diff
 * interleaves added and removed lines that never coexisted in the file, so
 * carrying grammar state across them (an unterminated string on a removed line,
 * say) would mis-color the lines that follow.
 */
export async function highlightLinesToTokens(
  lines: string[],
  path: string,
): Promise<HighlightToken[][] | null> {
  const language = languageForPath(path);
  if (!language) return null;

  try {
    const highlighter = await getHighlighter();

    if (!highlighter.getLoadedLanguages().includes(language)) {
      await highlighter.loadLanguage(language as Parameters<Highlighter["loadLanguage"]>[0]);
    }

    // `codeToTokens` is synchronous once the grammar is loaded, so per-line
    // tokenization is a tight loop rather than a fan-out of awaits.
    return lines.map((line) => {
      const { tokens } = highlighter.codeToTokens(line, {
        lang: language as Parameters<Highlighter["codeToTokens"]>[1]["lang"],
        themes: { light: SHIKI_LIGHT_THEME, dark: SHIKI_DARK_THEME },
        defaultColor: false,
      });

      return (tokens[0] ?? []).map((token) => ({
        content: token.content,
        light: token.htmlStyle?.["--shiki-light"] ?? "",
        dark: token.htmlStyle?.["--shiki-dark"] ?? "",
      }));
    });
  } catch {
    return null;
  }
}
