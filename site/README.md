# Brood Agent marketing site

Astro 5 + Tailwind v4, deployed on Cloudflare Workers Static Assets with R2 release routing (`wrangler.jsonc` / `worker/index.ts`).

```sh
bun install
bun run dev       # local dev on :8765
bun run build     # static output to dist/
wrangler deploy   # deploy site + R2 release routes to broodagent.com
```
