const escape = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

const TOKEN =
  /(#[^\n]*)|("(?:[^"\\]|\\.)*")|(~[a-z]\/(?:[^\/\\]|\\.)*\/[a-z]*)|(\b[A-Z][A-Za-z0-9]*(?:\.[A-Z][A-Za-z0-9]*)*\b)|(:[a-z_][a-z0-9_]*|\b[a-z_][a-z0-9_]*:(?=\s))|(\b(?:for|in|fn|end|if|case|with|true|false|nil)\b)|(\b\d[\d_.]*\b)/g;

export function highlightElixir(src: string): string {
  let out = "";
  let last = 0;
  for (const m of src.matchAll(TOKEN)) {
    const i = m.index ?? 0;
    out += escape(src.slice(last, i));
    const [tok, comment, str, sigil, mod, atom, kw, num] = m;
    const cls = comment
      ? "syn-comment"
      : str || sigil
        ? "syn-string"
        : mod
          ? "syn-module"
          : atom
            ? "syn-atom"
            : kw || num
              ? "syn-bool"
              : "";
    out += cls ? `<span class="${cls}">${escape(tok)}</span>` : escape(tok);
    last = i + tok.length;
  }
  return out + escape(src.slice(last));
}
