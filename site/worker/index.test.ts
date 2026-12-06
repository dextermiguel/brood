import { describe, expect, test } from "bun:test";
import worker, {
  classifyReleaseEvent,
  classifyUserAgent,
  extractPlatform,
  extractRefererHost,
  type AnalyticsEngineDataPoint,
  type Env,
} from "./index";

function makeEnv(opts?: {
  assetResponse?: Response;
  r2Objects?: Record<string, { body: string | null; size: number; contentType?: string }>;
  throwOnWrite?: boolean;
}) {
  const points: AnalyticsEngineDataPoint[] = [];
  const env = {
    ASSETS: {
      async fetch(_req: Request) {
        return (
          opts?.assetResponse ??
          new Response("<html>brood</html>", {
            status: 200,
            headers: { "content-type": "text/html", "content-length": "18" },
          })
        );
      },
    },
    RELEASES: {
      async head(key: string) {
        const obj = opts?.r2Objects?.[key];
        if (!obj) return null;
        return {
          size: obj.size,
          httpEtag: `"etag-${key}"`,
          httpMetadata: obj.contentType ? { contentType: obj.contentType } : {},
          writeHttpMetadata() {},
        };
      },
      async get(key: string) {
        const obj = opts?.r2Objects?.[key];
        if (!obj) return null;
        return {
          size: obj.size,
          body: obj.body,
          httpEtag: `"etag-${key}"`,
          httpMetadata: obj.contentType ? { contentType: obj.contentType } : {},
          writeHttpMetadata() {},
        };
      },
    },
    ANALYTICS: {
      writeDataPoint(point: AnalyticsEngineDataPoint) {
        if (opts?.throwOnWrite) throw new Error("analytics down");
        points.push(point);
      },
    },
  } as unknown as Env;

  return { env, points };
}

describe("broodagent-site worker funnel analytics", () => {
  test("records browser pageview with referrer, utm_source, and country on /", async () => {
    const { env, points } = makeEnv();
    const req = new Request("https://broodagent.com/?ref=hn", {
      headers: {
        "user-agent":
          "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36",
        referer: "https://news.ycombinator.com/item?id=12345",
        "cf-ipcountry": "US",
      },
    });

    const res = await worker.fetch(req, env);
    expect(res.status).toBe(200);
    expect(points).toHaveLength(1);
    expect(points[0]).toEqual({
      indexes: ["pageview"],
      blobs: ["pageview", "/", "news.ycombinator.com", "US", "browser", "", "hn"],
      doubles: [200, 18],
    });
  });

  test("classifies crawler user agents as bot without dropping the response", async () => {
    const { env, points } = makeEnv();
    const req = new Request("https://broodagent.com/", {
      headers: {
        "user-agent": "Mozilla/5.0 (compatible; Twitterbot/1.0)",
        "cf-ipcountry": "DE",
      },
    });

    const res = await worker.fetch(req, env);
    expect(res.status).toBe(200);
    expect(points).toHaveLength(1);
    expect(points[0]?.blobs?.[4]).toBe("bot");
  });

  test("does not record analytics for non-pageview static assets", async () => {
    const { env, points } = makeEnv();
    const res = await worker.fetch(new Request("https://broodagent.com/favicon.ico"), env);
    expect(res.status).toBe(200);
    expect(points).toHaveLength(0);
  });

  test("records install_script and binary_download funnel events from R2", async () => {
    const { env, points } = makeEnv({
      r2Objects: {
        "install.sh": { body: "#!/bin/sh", size: 1200 },
        "latest/VERSION": { body: "v0.6.12\n", size: 8 },
        "latest/brood-darwin-arm64": { body: "binary", size: 42_000_000 },
      },
    });

    const r1 = await worker.fetch(
      new Request("https://broodagent.com/install.sh", {
        headers: { "user-agent": "curl/8.7.1", "cf-ipcountry": "US" },
      }),
      env,
    );
    expect(r1.status).toBe(200);

    const r2 = await worker.fetch(
      new Request("https://broodagent.com/latest/VERSION", {
        headers: { "user-agent": "curl/8.7.1", "cf-ipcountry": "US" },
      }),
      env,
    );
    expect(r2.status).toBe(200);

    const r3 = await worker.fetch(
      new Request("https://broodagent.com/latest/brood-darwin-arm64", {
        headers: { "user-agent": "curl/8.7.1", "cf-ipcountry": "US" },
      }),
      env,
    );
    expect(r3.status).toBe(200);

    expect(points.map((p) => p.blobs)).toEqual([
      ["install_script", "/install.sh", "direct", "US", "cli", "", ""],
      ["release_manifest", "/latest/VERSION", "direct", "US", "cli", "", ""],
      ["binary_download", "/latest/brood-darwin-arm64", "direct", "US", "cli", "darwin-arm64", ""],
    ]);
    expect(points[2]?.doubles).toEqual([200, 42_000_000]);
  });

  test("ignores HEAD requests, 404s, and returns 400 on malformed percent-encoding", async () => {
    const { env, points } = makeEnv({
      r2Objects: { "install.sh": { body: "#!/bin/sh", size: 1200 } },
    });

    const headRes = await worker.fetch(
      new Request("https://broodagent.com/install.sh", { method: "HEAD" }),
      env,
    );
    expect(headRes.status).toBe(200);

    const missingRes = await worker.fetch(
      new Request("https://broodagent.com/latest/does-not-exist"),
      env,
    );
    expect(missingRes.status).toBe(404);

    const badUriRes = await worker.fetch(
      new Request("https://broodagent.com/releases/%E0%A4%A"),
      env,
    );
    expect(badUriRes.status).toBe(400);

    expect(points).toHaveLength(0);
  });

  test("never fails request if Analytics Engine throws", async () => {
    const { env } = makeEnv({ throwOnWrite: true });
    const res = await worker.fetch(new Request("https://broodagent.com/"), env);
    expect(res.status).toBe(200);
  });

  test("helper edge cases", () => {
    expect(extractRefererHost("https://www.broodagent.com/")).toBe("direct");
    expect(extractRefererHost("https://www.reddit.com/r/elixir")).toBe("reddit.com");
    expect(extractRefererHost("not a url")).toBe("direct");
    expect(classifyUserAgent("curl/8.5.0")).toBe("cli");
    expect(classifyUserAgent("GPTBot/1.2")).toBe("bot");
    expect(extractPlatform("/releases/v0.6.12/brood-linux-amd64")).toBe("linux-amd64");
    expect(classifyReleaseEvent("releases/v0.6.12/SHA256SUMS")).toBe("release_manifest");
  });
});
