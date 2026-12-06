#!/usr/bin/env bun
/**
 * Terminal analytics report for broodagent.com + dextermiguel/brood.
 *
 * Uses:
 *  - CLOUDFLARE_API_TOKEN (optional, needed for Workers Analytics Engine SQL funnel)
 *  - ~/.config/.wrangler/config/default.toml OAuth token (fallback for Cloudflare GraphQL zone/R2 stats)
 *  - `gh` CLI for GitHub traffic & release download counts
 *
 * Usage:
 *   bun run analytics          # last 7 days
 *   bun run analytics 14       # last 14 days
 */

import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const ACCOUNT_ID = process.env.CLOUDFLARE_ACCOUNT_ID || "acc5e35a500a65a40b57291fc0410088";
const ZONE_ID = process.env.CLOUDFLARE_ZONE_ID || "eedfeb801f2b3e208ec3dc8269b7caa0";
const DATASET = "broodagent_site";
const WORKER_NAME = "broodagent-site";
const R2_BUCKET = "brood-releases";
const REPO = "dextermiguel/brood";

const days = Math.max(1, Math.min(30, Number(process.argv[2] || 7) || 7));

function loadWranglerOAuthToken(): string | null {
  const path = join(homedir(), ".config", ".wrangler", "config", "default.toml");
  if (!existsSync(path)) return null;
  const text = readFileSync(path, "utf8");
  const match = text.match(/^oauth_token\s*=\s*"([^"]+)"/m);
  return match?.[1] ?? null;
}

function isoDate(daysAgo: number): string {
  const d = new Date(Date.now() - daysAgo * 86_400_000);
  return d.toISOString().slice(0, 10);
}

function fmtBytes(bytes: number): string {
  if (bytes >= 1e9) return `${(bytes / 1e9).toFixed(2)} GB`;
  if (bytes >= 1e6) return `${(bytes / 1e6).toFixed(1)} MB`;
  if (bytes >= 1e3) return `${(bytes / 1e3).toFixed(1)} KB`;
  return `${bytes} B`;
}

async function cfGraphQL(token: string, query: string, variables: Record<string, string>) {
  const res = await fetch("https://api.cloudflare.com/client/v4/graphql", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ query, variables }),
  });
  if (!res.ok) throw new Error(`Cloudflare GraphQL HTTP ${res.status}`);
  return res.json() as Promise<any>;
}

async function aeSql(token: string, sql: string) {
  const res = await fetch(
    `https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/analytics_engine/sql`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "text/plain",
      },
      body: sql,
    },
  );
  if (!res.ok) {
    const body = await res.text();
    throw new Error(`HTTP ${res.status}: ${body.slice(0, 160)}`);
  }
  return res.json() as Promise<{ data: Record<string, any>[] }>;
}

function runGh(args: string[]): any | null {
  const proc = Bun.spawnSync(["gh", ...args], { stdout: "pipe", stderr: "pipe" });
  if (proc.exitCode !== 0) return null;
  try {
    return JSON.parse(new TextDecoder().decode(proc.stdout));
  } catch {
    return null;
  }
}

async function main() {
  const sinceDate = isoDate(days - 1);
  const untilDate = isoDate(0);
  const sinceTime = `${sinceDate}T00:00:00Z`;
  const untilTime = new Date(Date.now() + 86_400_000).toISOString().slice(0, 10) + "T00:00:00Z";

  const apiToken = process.env.CLOUDFLARE_API_TOKEN || "";
  const cfToken = apiToken || loadWranglerOAuthToken() || "";

  console.log(`=== Brood Agent Analytics (last ${days}d: ${sinceDate} .. ${untilDate}) ===\n`);

  // 1. Cloudflare Zone + R2 via GraphQL
  if (cfToken) {
    try {
      const zoneRes = await cfGraphQL(
        cfToken,
        `query($zoneTag: string!, $since: Date!, $until: Date!) {
          viewer {
            zones(filter: {zoneTag: $zoneTag}) {
              httpRequests1dGroups(limit: 31, filter: {date_geq: $since, date_leq: $until}, orderBy: [date_ASC]) {
                dimensions { date }
                sum {
                  requests pageViews bytes
                  responseStatusMap { edgeResponseStatus requests }
                }
                uniq { uniques }
              }
            }
          }
        }`,
        { zoneTag: ZONE_ID, since: sinceDate, until: untilDate },
      );
      const rows = zoneRes?.data?.viewer?.zones?.[0]?.httpRequests1dGroups ?? [];
      console.log("Cloudflare Zone (broodagent.com):");
      if (rows.length === 0) {
        console.log("  (no data)");
      } else {
        for (const r of rows) {
          const ok200 =
            r.sum.responseStatusMap?.find((s: any) => s.edgeResponseStatus === 200)?.requests ?? 0;
          const err404 =
            r.sum.responseStatusMap?.find((s: any) => s.edgeResponseStatus === 404)?.requests ?? 0;
          console.log(
            `  ${r.dimensions.date}  uniques=${String(r.uniq.uniques).padStart(4)}  pageViews=${String(r.sum.pageViews).padStart(4)}  200s=${String(ok200).padStart(4)}  404s=${String(err404).padStart(4)}  bytes=${fmtBytes(r.sum.bytes)}`,
          );
        }
      }

      const r2Res = await cfGraphQL(
        cfToken,
        `query($acct: string!, $since: Time!, $until: Time!) {
          viewer {
            accounts(filter: {accountTag: $acct}) {
              r2OperationsAdaptiveGroups(limit: 20, filter: {bucketName: "${R2_BUCKET}", datetime_geq: $since, datetime_leq: $until}) {
                dimensions { actionType }
                sum { requests responseObjectSize }
              }
              workersInvocationsAdaptive(limit: 20, filter: {scriptName: "${WORKER_NAME}", datetime_geq: $since, datetime_leq: $until}) {
                dimensions { status }
                sum { requests errors }
              }
            }
          }
        }`,
        { acct: ACCOUNT_ID, since: sinceTime, until: untilTime },
      );
      const acct = r2Res?.data?.viewer?.accounts?.[0];
      const getObj = acct?.r2OperationsAdaptiveGroups?.find(
        (g: any) => g.dimensions.actionType === "GetObject",
      );
      const workerErrs = (acct?.workersInvocationsAdaptive ?? []).reduce(
        (acc: number, g: any) => acc + (g.sum.errors || 0),
        0,
      );
      console.log(
        `  R2 (${R2_BUCKET}) GetObject: ${getObj?.sum?.requests ?? 0} (${fmtBytes(getObj?.sum?.responseObjectSize ?? 0)})  |  Worker errors: ${workerErrs}\n`,
      );
    } catch (err: any) {
      console.log(`Cloudflare GraphQL error: ${err.message}\n`);
    }
  } else {
    console.log("Cloudflare: no CLOUDFLARE_API_TOKEN or wrangler OAuth token found.\n");
  }

  // 2. Workers Analytics Engine Funnel (requires API token with Account Analytics: Read)
  console.log(`Workers Analytics Engine Funnel (${DATASET}):`);
  if (!apiToken) {
    console.log(
      "  Set CLOUDFLARE_API_TOKEN (with Account -> Account Analytics -> Read) to query exact funnel & referrers.\n",
    );
  } else {
    try {
      const funnel = await aeSql(
        apiToken,
        `SELECT
           blob1 AS event,
           blob5 AS ua_class,
           blob6 AS platform,
           SUM(_sample_interval) AS hits
         FROM ${DATASET}
         WHERE timestamp >= NOW() - INTERVAL '${days}' DAY
         GROUP BY event, ua_class, platform
         ORDER BY hits DESC
         LIMIT 25`,
      );
      if (funnel.data.length === 0) {
        console.log("  (no datapoints yet)");
      } else {
        for (const r of funnel.data) {
          const plat = r.platform ? ` [${r.platform}]` : "";
          console.log(
            `  ${String(r.event).padEnd(17)} ${String(r.ua_class).padEnd(8)} hits=${String(r.hits).padStart(5)}${plat}`,
          );
        }
      }

      const refs = await aeSql(
        apiToken,
        `SELECT
           blob3 AS referer,
           blob7 AS source,
           SUM(_sample_interval) AS hits
         FROM ${DATASET}
         WHERE timestamp >= NOW() - INTERVAL '${days}' DAY
           AND blob1 = 'pageview'
           AND blob5 != 'bot'
         GROUP BY referer, source
         ORDER BY hits DESC
         LIMIT 12`,
      );
      if (refs.data.length > 0) {
        console.log("  Top human pageview referrers/sources:");
        for (const r of refs.data) {
          const src = r.source ? ` (ref=${r.source})` : "";
          console.log(`    ${String(r.referer).padEnd(28)} hits=${r.hits}${src}`);
        }
      }
      console.log("");
    } catch (err: any) {
      console.log(`  Query error: ${err.message}\n`);
    }
  }

  // 3. GitHub Traffic + Releases
  const repoInfo = runGh([
    "repo",
    "view",
    REPO,
    "--json",
    "stargazerCount,forkCount",
  ]);
  const views = runGh(["api", `repos/${REPO}/traffic/views`]);
  const clones = runGh(["api", `repos/${REPO}/traffic/clones`]);
  const referrers = runGh(["api", `repos/${REPO}/traffic/popular/referrers`]);
  const latest = runGh(["api", `repos/${REPO}/releases/latest`]);

  console.log(`GitHub (${REPO}):`);
  if (repoInfo) {
    console.log(`  Stars: ${repoInfo.stargazerCount}  |  Forks: ${repoInfo.forkCount}`);
  }
  if (views) {
    console.log(`  14d Views:  ${views.count} total (${views.uniques} unique)`);
  }
  if (clones) {
    console.log(`  14d Clones: ${clones.count} total (${clones.uniques} unique)`);
  }
  if (Array.isArray(referrers) && referrers.length > 0) {
    console.log(
      "  Referrers:  " +
        referrers.map((r: any) => `${r.referrer}(${r.uniques}u/${r.count})`).join(", "),
    );
  }
  if (latest?.assets) {
    const assets = latest.assets
      .filter((a: any) => !String(a.name).startsWith("SHA256"))
      .map((a: any) => `${a.name}=${a.download_count}`)
      .join(", ");
    console.log(`  Latest release (${latest.tag_name}): ${assets}`);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
