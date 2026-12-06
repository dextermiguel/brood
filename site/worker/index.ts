export interface AnalyticsEngineDataPoint {
  blobs?: string[];
  doubles?: number[];
  indexes?: string[];
}

export interface AnalyticsEngineDataset {
  writeDataPoint(event?: AnalyticsEngineDataPoint): void;
}

export interface Env {
  ASSETS: Fetcher;
  RELEASES: R2Bucket;
  ANALYTICS?: AnalyticsEngineDataset;
}

const RELEASE_PREFIXES = ["/install.sh", "/latest/", "/nightly/", "/releases/"];
const MANIFEST_RE = /(?:^|\/)(?:VERSION|COMMIT|SHA256SUMS(?:\.local)?|PUBLISHED_AT)$/;
const BOT_UA_RE =
  /bot|crawl|spider|slurp|facebookexternalhit|twitterbot|linkedinbot|discordbot|slackbot|telegrambot|whatsapp|preview|headless|lighthouse|pingdom|uptimerobot|monitoring|ahrefs|semrush|bytespider|gptbot|claudebot|anthropic-ai|ccbot|petalbot|yandex|baidu|bingpreview|applebot|duckduckbot|meta-externalagent|oai-searchbot/i;
const CLI_UA_RE = /^(?:curl|wget|fetch|httpie|libcurl|powershell|python-urllib|go-http-client)/i;
const BROWSER_UA_RE = /mozilla\/5\.0|chrome\/|safari\/|firefox\/|edg\//i;

export type FunnelEvent =
  | "pageview"
  | "install_script"
  | "release_manifest"
  | "binary_download";

function isReleasePath(pathname: string): boolean {
  return pathname === "/install.sh" || RELEASE_PREFIXES.slice(1).some((p) => pathname.startsWith(p));
}

function isPageviewPath(pathname: string): boolean {
  return pathname === "/" || pathname === "/index.html";
}

function contentTypeFor(key: string, fallback?: string): string {
  if (fallback) return fallback;
  if (key.endsWith(".zip")) return "application/zip";
  if (key.endsWith(".sh") || MANIFEST_RE.test(key)) {
    return "text/plain; charset=utf-8";
  }
  return "application/octet-stream";
}

function cacheControlFor(pathname: string): string {
  if (pathname.startsWith("/releases/")) {
    return "public, max-age=31536000, immutable";
  }
  return "public, no-cache";
}

export function classifyUserAgent(ua: string | null): "bot" | "cli" | "browser" | "other" {
  if (!ua || ua.trim() === "") return "other";
  if (BOT_UA_RE.test(ua)) return "bot";
  if (CLI_UA_RE.test(ua)) return "cli";
  if (BROWSER_UA_RE.test(ua)) return "browser";
  return "other";
}

export function extractRefererHost(referer: string | null): string {
  if (!referer) return "direct";
  try {
    const host = new URL(referer).hostname.toLowerCase().replace(/^www\./, "");
    if (!host || host === "broodagent.com") return "direct";
    return host.slice(0, 128);
  } catch {
    return "direct";
  }
}

export function extractPlatform(pathname: string): string {
  const match = pathname.match(/(darwin|linux|windows)-(arm64|amd64|x64)/i);
  if (match) return `${match[1].toLowerCase()}-${match[2].toLowerCase()}`;
  return "";
}

export function classifyReleaseEvent(key: string): FunnelEvent {
  if (key === "install.sh") return "install_script";
  if (MANIFEST_RE.test(key)) return "release_manifest";
  return "binary_download";
}

function recordEvent(
  env: Env,
  request: Request,
  url: URL,
  event: FunnelEvent,
  status: number,
  bytes: number,
  platform = "",
): void {
  if (request.method !== "GET") return;
  if (status < 200 || status >= 400) return;

  const cf = (request as Request & { cf?: { country?: string } }).cf;
  const country = cf?.country || request.headers.get("cf-ipcountry") || "XX";
  const refererHost = extractRefererHost(request.headers.get("referer"));
  const uaClass = classifyUserAgent(request.headers.get("user-agent"));
  const source = (url.searchParams.get("utm_source") || url.searchParams.get("ref") || "")
    .trim()
    .toLowerCase()
    .slice(0, 64);

  const path = url.pathname.slice(0, 128);

  // Structured log for Cloudflare Workers Observability (works immediately with zero dashboard setup).
  console.log(
    JSON.stringify({
      kind: "funnel",
      event,
      path,
      referer: refererHost,
      country,
      ua_class: uaClass,
      platform: platform || undefined,
      source: source || undefined,
      status,
      bytes,
    }),
  );

  if (!env.ANALYTICS) return;

  try {
    env.ANALYTICS.writeDataPoint({
      indexes: [event],
      blobs: [event, path, refererHost, country, uaClass, platform, source],
      doubles: [status, bytes],
    });
  } catch {
    // Telemetry must never fail a user or installer request.
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (url.hostname === "www.broodagent.com") {
      url.hostname = "broodagent.com";
      return Response.redirect(url.toString(), 301);
    }

    if (!isReleasePath(url.pathname)) {
      const response = await env.ASSETS.fetch(request);
      if (isPageviewPath(url.pathname)) {
        const size = Number(response.headers.get("content-length") || 0) || 0;
        recordEvent(env, request, url, "pageview", response.status, size);
      }
      return response;
    }

    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: { Allow: "GET, HEAD" },
      });
    }

    let key: string;
    try {
      key = decodeURIComponent(url.pathname.slice(1));
    } catch {
      return new Response("Bad Request", { status: 400 });
    }

    if (!key || key.includes("..") || key.startsWith("/")) {
      return new Response("Not Found", { status: 404 });
    }

    if (request.method === "HEAD") {
      const head = await env.RELEASES.head(key);
      if (!head) return new Response("Not Found", { status: 404 });
      const headers = new Headers();
      head.writeHttpMetadata(headers);
      headers.set("content-type", contentTypeFor(key, head.httpMetadata?.contentType));
      headers.set("etag", head.httpEtag);
      headers.set("content-length", String(head.size));
      headers.set("cache-control", cacheControlFor(url.pathname));
      return new Response(null, { status: 200, headers });
    }

    const obj = await env.RELEASES.get(key, { onlyIf: request.headers });
    if (!obj) return new Response("Not Found", { status: 404 });

    const headers = new Headers();
    obj.writeHttpMetadata(headers);
    headers.set("content-type", contentTypeFor(key, obj.httpMetadata?.contentType));
    headers.set("etag", obj.httpEtag);
    headers.set("cache-control", cacheControlFor(url.pathname));

    const event = classifyReleaseEvent(key);
    const platform = event === "binary_download" ? extractPlatform(url.pathname) : "";

    if (!("body" in obj) || obj.body === null) {
      recordEvent(env, request, url, event, 304, 0, platform);
      return new Response(null, { status: 304, headers });
    }

    headers.set("content-length", String(obj.size));
    recordEvent(env, request, url, event, 200, obj.size, platform);
    return new Response(obj.body, { status: 200, headers });
  },
};
