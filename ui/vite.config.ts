import { fileURLToPath, URL } from "node:url";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import type { Plugin } from "vite";
import { defineConfig } from "vitest/config";

function broodSocketURL(): string {
  const port = process.env.BROOD_WEB_PORT || "3031";
  return `ws://127.0.0.1:${port}/socket`;
}

function injectBroodSocketURL(command: string, mode: string): Plugin {
  const replacement =
    command === "serve" && mode !== "test" ? JSON.stringify(broodSocketURL()) : null;
  return {
    name: "brood-socket-url",
    transform(code) {
      if (replacement == null || !code.includes("__BROOD_SOCKET_URL__")) return;
      return code.replaceAll("__BROOD_SOCKET_URL__", replacement);
    },
  };
}

export default defineConfig(({ command, mode }) => ({
  plugins: [react(), tailwindcss(), injectBroodSocketURL(command, mode)],
  define: {
    __BROOD_SOCKET_URL__:
      mode === "test"
        ? "globalThis.__BROOD_SOCKET_URL__"
        : JSON.stringify(command === "serve" ? broodSocketURL() : ""),
  },
  build: {
    outDir: "../server/priv/static",
    emptyOutDir: true,
  },
  resolve: {
    alias: {
      "@": fileURLToPath(new URL("./src", import.meta.url)),
    },
  },
  server: {
    host: "127.0.0.1",
    port: 3030,
    strictPort: true,
  },
  test: {
    environment: "jsdom",
    setupFiles: ["./src/test/setup.ts"],
  },
}));
