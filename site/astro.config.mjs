import { defineConfig } from "astro/config";
import mdx from "@astrojs/mdx";
import tailwindcss from "@tailwindcss/vite";

const rawBase = process.env.ASTRO_BASE ?? "/";
// Normalize: ensure single leading slash and a trailing slash (unless root)
let base = rawBase.startsWith("/") ? rawBase : `/${rawBase}`;
if (base !== "/" && !base.endsWith("/")) base = `${base}/`;

export default defineConfig({
  output: "static",
  base,
  integrations: [mdx()],
  markdown: {
    shikiConfig: {
      themes: {
        light: "github-light",
        dark: "github-dark",
      },
      defaultColor: false,
    },
  },

  server: {
    host: true,
    port: 8765,
    allowedHosts: true,
  },
  vite: {
    plugins: [tailwindcss()],
    server: {
      host: true,
      allowedHosts: true,
    },
    preview: {
      host: true,
      port: 8765,
      allowedHosts: true,
    },
  },
});
