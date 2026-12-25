var __defProp = Object.defineProperty;
var __name = (target, value) => __defProp(target, "name", { value, configurable: true });

// worker.mjs
var DAY = 86400;
var allowedOrigin = "https://vybe.top";
var headers = {
  "Access-Control-Allow-Origin": allowedOrigin,
  "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
  "Access-Control-Allow-Headers": "Authorization, Content-Type",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff"
};
var json = /* @__PURE__ */ __name((body, status = 200) => Response.json(body, { status, headers }), "json");
var worker_default = {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (!["/v1/installations", "/v1/stats"].includes(path)) return json({ error: "Not found" }, 404);
    const origin = request.headers.get("Origin");
    if (origin && origin !== allowedOrigin) return json({ error: "Origin not allowed" }, 403);
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
    if (!env.DB) return json({ error: "Statistics are not configured" }, 503);
    try {
      const now = Math.floor(Date.now() / 1e3);
      if (path === "/v1/stats") {
        if (request.method !== "GET") return json({ error: "Method not allowed" }, 405);
        const stats = await env.DB.prepare(`SELECT COUNT(*) AS trackedInstallations,
          COALESCE(SUM(CASE WHEN last_seen >= ? THEN 1 ELSE 0 END), 0) AS activeInstallations
          FROM installations`).bind(now - 30 * DAY).first();
        return json({ ...stats, activeWindowDays: 30, consentVersion: 1, asOf: new Date(now * 1e3).toISOString() });
      }
      if (!["POST", "DELETE"].includes(request.method)) return json({ error: "Method not allowed" }, 405);
      const match = request.headers.get("Authorization")?.match(/^Bearer ([a-f0-9]{64})$/);
      if (!match) return json({ error: "Invalid installation token" }, 400);
      if (request.method === "POST") {
        if (!request.headers.get("Content-Type")?.startsWith("application/json")) return json({ error: "JSON required" }, 415);
        const reader = request.body?.getReader();
        let bytes = 0;
        const chunks = [];
        if (!reader) return json({ error: "Consent required" }, 400);
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          bytes += value.byteLength;
          if (bytes > 256) {
            await reader.cancel();
            return json({ error: "Body too large" }, 413);
          }
          chunks.push(value);
        }
        const body = new Uint8Array(bytes);
        let offset = 0;
        for (const chunk of chunks) {
          body.set(chunk, offset);
          offset += chunk.length;
        }
        let data;
        try {
          data = JSON.parse(new TextDecoder().decode(body));
        } catch {
          return json({ error: "Invalid JSON" }, 400);
        }
        if (data?.consentVersion !== 1 || Object.keys(data).some((key) => key !== "consentVersion")) {
          return json({ error: "Only consentVersion: 1 is accepted" }, 400);
        }
        if (env.EVENT_LIMIT) {
          const key = request.headers.get("CF-Connecting-IP") || "unknown";
          if (!(await env.EVENT_LIMIT.limit({ key })).success) return json({ error: "Please retry later" }, 429);
        }
      }
      const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`vybe-install-v1:${match[1]}`));
      const id = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
      if (request.method === "DELETE") {
        await env.DB.prepare("DELETE FROM installations WHERE id_hash = ?").bind(id).run();
        return json({ deleted: true });
      }
      await env.DB.prepare(`INSERT INTO installations (id_hash, first_seen, last_seen)
        VALUES (?, ?, ?) ON CONFLICT(id_hash) DO UPDATE SET last_seen = MAX(last_seen, excluded.last_seen)`).bind(id, now, now).run();
      return json({ recorded: true });
    } catch {
      return json({ error: "Statistics temporarily unavailable" }, 503);
    }
  }
};
export {
  worker_default as default
};
//# sourceMappingURL=worker.js.map
