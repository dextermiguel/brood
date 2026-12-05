interface Env {
  ASSETS: Fetcher;
  RELEASES: R2Bucket;
}

const RELEASE_PREFIXES = ["/install.sh", "/latest/", "/nightly/", "/releases/"];

function isReleasePath(pathname: string): boolean {
  return pathname === "/install.sh" || RELEASE_PREFIXES.slice(1).some((p) => pathname.startsWith(p));
}

function contentTypeFor(key: string, fallback?: string): string {
  if (fallback) return fallback;
  if (key.endsWith(".zip")) return "application/zip";
  if (key.endsWith(".sh") || /(?:^|\/)(?:VERSION|COMMIT|SHA256SUMS|PUBLISHED_AT)$/.test(key)) {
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

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (url.hostname === "www.broodagent.com") {
      url.hostname = "broodagent.com";
      return Response.redirect(url.toString(), 301);
    }

    if (!isReleasePath(url.pathname)) {
      return env.ASSETS.fetch(request);
    }

    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: { Allow: "GET, HEAD" },
      });
    }

    const key = decodeURIComponent(url.pathname.slice(1));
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

    if (!("body" in obj) || obj.body === null) {
      return new Response(null, { status: 304, headers });
    }

    headers.set("content-length", String(obj.size));
    return new Response(obj.body, { status: 200, headers });
  },
};
