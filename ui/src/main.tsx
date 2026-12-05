import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

// Archivo carries the interface; Newsreader carries transcript prose. Both are
// bundled so the app renders identically on every platform.
//
// Newsreader uses the `opsz` build, not `standard`: `standard.css` pins its
// optical size axis at 16pt, so bold rendered at transcript size keeps 16pt
// hairlines and stroke contrast and goes blotchy. This build exposes `opsz`,
// which `font-optical-sizing: auto` then drives. Archivo has no such axis.
import "@fontsource-variable/archivo";
import "@fontsource-variable/newsreader/opsz.css";
import "@fontsource-variable/newsreader/opsz-italic.css";

import { installKeyboardInset } from "./keyboardInset";
import { AppRouter } from "./router";
import "./style.css";

installKeyboardInset();

const root = document.querySelector("#app");
if (!root) {
  throw new Error("missing app element");
}

createRoot(root).render(
  <StrictMode>
    <AppRouter />
  </StrictMode>,
);
