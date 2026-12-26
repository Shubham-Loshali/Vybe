const DAY = 86400;
const allowedOrigin = 'https://vybe.top';
const headers = {
  'Access-Control-Allow-Origin': allowedOrigin,
  'Access-Control-Allow-Methods': 'GET, POST, DELETE, OPTIONS',
  'Access-Control-Allow-Headers': 'Authorization, Content-Type',
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
};
const json = (body, status = 200) => Response.json(body, { status, headers });

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (!['/v1/installations', '/v1/stats'].includes(path)) return json({ error: 'Not found' }, 404);
    const origin = request.headers.get('Origin');
    if (origin && origin !== allowedOrigin) return json({ error: 'Origin not allowed' }, 403);
    if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers });
    if (!env.INSTALL_STATS) return json({ error: 'Statistics are not configured' }, 503);
    try {
      const store = () => env.INSTALL_STATS.get(env.INSTALL_STATS.idFromName('installations'));
      let data;
      if (path === '/v1/stats') {
        if (request.method !== 'GET') return json({ error: 'Method not allowed' }, 405);
        return await store().fetch('https://internal/stats');
      }
      if (!['POST', 'DELETE'].includes(request.method)) return json({ error: 'Method not allowed' }, 405);
      const match = request.headers.get('Authorization')?.match(/^Bearer ([a-f0-9]{64})$/);
      if (!match) return json({ error: 'Invalid installation token' }, 400);
      if (request.method === 'POST') {
        if (!request.headers.get('Content-Type')?.startsWith('application/json')) return json({ error: 'JSON required' }, 415);
        // Limit streaming bodies as well as declared Content-Length.
        const reader = request.body?.getReader();
        let bytes = 0;
        const chunks = [];
        if (!reader) return json({ error: 'Consent required' }, 400);
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          bytes += value.byteLength;
          if (bytes > 256) { await reader.cancel(); return json({ error: 'Body too large' }, 413); }
          chunks.push(value);
        }
        const body = new Uint8Array(bytes);
        let offset = 0;
        for (const chunk of chunks) { body.set(chunk, offset); offset += chunk.length; }
        try { data = JSON.parse(new TextDecoder().decode(body)); } catch { return json({ error: 'Invalid JSON' }, 400); }
        const legacy = data?.consentVersion === 1 && Object.keys(data).length === 1;
        const current = data?.consentVersion === 2 && Object.keys(data).length === 3 &&
          typeof data.version === 'string' && /^(?:0|[1-9]\d{0,4})(?:\.(?:0|[1-9]\d{0,4})){2}$/.test(data.version) &&
          ['fresh', 'update', 'unknown'].includes(data.installType);
        if (!legacy && !current) return json({ error: 'Invalid installation report' }, 400);
        // Allow a burst from shared website proxy egress. Never persist addresses.
        if (env.EVENT_LIMIT) {
          const key = request.headers.get('CF-Connecting-IP') || 'unknown';
          if (!(await env.EVENT_LIMIT.limit({ key })).success) return json({ error: 'Please retry later' }, 429);
        }
      }
      const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(`vybe-install-v1:${match[1]}`));
      const id = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
      return await store().fetch('https://internal/event', {
        method: request.method, body: JSON.stringify({ id, version: data?.version ?? null, kind: data?.installType }),
      });
    } catch {
      // Never log request headers, installation tokens, or request bodies.
      return json({ error: 'Statistics temporarily unavailable' }, 503);
    }
  },
};

// One SQLite object serializes writes. Only validated, pseudonymous events reach it.
export class InstallationStore {
  constructor(ctx) {
    this.storage = ctx.storage;
    this.sql = ctx.storage.sql;
    this.sql.exec(`CREATE TABLE IF NOT EXISTS installations (
      id_hash TEXT PRIMARY KEY, first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL,
      version TEXT
    )`);
    this.sql.exec(`CREATE TABLE IF NOT EXISTS arrivals (
      id_hash TEXT NOT NULL, version TEXT NOT NULL, kind TEXT NOT NULL,
      PRIMARY KEY(id_hash, version)
    )`);
  }

  async fetch(request) {
    const now = Math.floor(Date.now() / 1000);
    if (request.method === 'GET') {
      const cutoff = now - 30 * DAY;
      const [totals] = this.sql.exec(`SELECT COUNT(*) AS trackedInstallations,
        COUNT(CASE WHEN last_seen >= ? THEN 1 END) AS activeInstallations
        FROM installations`, cutoff).toArray();
      const versions = this.sql.exec(`SELECT version, SUM(active) AS activeInstallations,
        SUM(fresh) AS freshInstalls, SUM(updated) AS upgrades, SUM(unknown) AS unknown
        FROM (
          SELECT version, COUNT(CASE WHEN last_seen >= ? THEN 1 END) AS active,
            0 AS fresh, 0 AS updated, COUNT(CASE WHEN version IS NULL THEN 1 END) AS unknown
            FROM installations GROUP BY version
          UNION ALL
          SELECT version, 0, SUM(kind='fresh'), SUM(kind='update'), SUM(kind='unknown')
            FROM arrivals GROUP BY version
        ) GROUP BY version ORDER BY version`, cutoff).toArray();
      return json({ ...totals, versions, activeWindowDays: 30, asOf: new Date(now * 1000).toISOString() });
    }
    const { id, version, kind } = await request.json();
    if (request.method === 'DELETE') {
      this.storage.transactionSync(() => {
        this.sql.exec('DELETE FROM arrivals WHERE id_hash = ?', id);
        this.sql.exec('DELETE FROM installations WHERE id_hash = ?', id);
      });
      return json({ deleted: true });
    }
    this.storage.transactionSync(() => {
      const [prior] = this.sql.exec('SELECT version FROM installations WHERE id_hash = ?', id).toArray();
      // A delayed heartbeat from an older APK must not roll back a known version.
      if (prior?.version && (!version || compareVersion(version, prior.version) < 0)) return;
      if (version) {
        const arrival = prior && prior.version !== version ? 'update' : kind;
        this.sql.exec('INSERT OR IGNORE INTO arrivals (id_hash, version, kind) VALUES (?, ?, ?)', id, version, arrival);
      }
      this.sql.exec(`INSERT INTO installations (id_hash, first_seen, last_seen, version)
        VALUES (?, ?, ?, ?) ON CONFLICT(id_hash) DO UPDATE SET
        last_seen = MAX(last_seen, excluded.last_seen), version = excluded.version`, id, now, now, version);
    });
    return json({ recorded: true });
  }
}

function compareVersion(a, b) {
  const left = a.split('.').map(Number);
  const right = b.split('.').map(Number);
  return left[0] - right[0] || left[1] - right[1] || left[2] - right[2];
}
