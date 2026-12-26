import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import worker, { InstallationStore } from '../update-policy/worker.mjs';

const tokenA = 'a'.repeat(64);
const tokenB = 'b'.repeat(64);
function environment() {
  const sql = new DatabaseSync(':memory:');
  const store = new InstallationStore({ storage: {
    sql: { exec(query, ...args) {
      const rows = sql.prepare(query).all(...args);
      return { toArray: () => rows };
    } },
    transactionSync(fn) {
      sql.exec('BEGIN');
      try { fn(); sql.exec('COMMIT'); } catch (e) { sql.exec('ROLLBACK'); throw e; }
    },
  } });
  return {
    sql,
    INSTALL_STATS: { idFromName: name => name, get: () => ({
      fetch: (url, options) => store.fetch(new Request(url, options)),
    }) },
    EVENT_LIMIT: { async limit() { return { success: true }; } },
  };
}
const event = (token = tokenA, body = { consentVersion: 1 }) => new Request('https://stats.test/v1/installations', {
  method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: JSON.stringify(body),
});
const stats = async (env) => (await worker.fetch(new Request('https://stats.test/v1/stats'), env)).json();
const remove = (token) => new Request('https://stats.test/v1/installations', { method: 'DELETE', headers: { Authorization: `Bearer ${token}` } });

test('repeated heartbeats count once, separate installations count separately, and raw tokens are not stored', async () => {
  const env = environment();
  try {
    assert.equal((await worker.fetch(event(), env)).status, 200);
    assert.equal((await worker.fetch(event(), env)).status, 200);
    await worker.fetch(event(tokenB), env);
    const counts = await stats(env);
    assert.equal(counts.trackedInstallations, 2);
    assert.equal(counts.activeInstallations, 2);
    const rows = env.sql.prepare('SELECT * FROM installations').all();
    assert.ok(rows.every((row) => row.id_hash !== tokenA && row.id_hash !== tokenB));
    assert.deepEqual(Object.keys(rows[0]).sort(), ['first_seen', 'id_hash', 'last_seen', 'version']);
  } finally { env.sql.close(); }
});

test('inactive records remain tracked but leave the rolling 30-day active count', async () => {
  const env = environment();
  try {
    await worker.fetch(event(), env);
    const old = Math.floor(Date.now() / 1000) - 31 * 86400;
    env.sql.prepare('UPDATE installations SET first_seen = ?, last_seen = ?').run(old, old);
    let counts = await stats(env);
    assert.equal(counts.trackedInstallations, 1);
    assert.equal(counts.activeInstallations, 0);
    await worker.fetch(event(), env);
    counts = await stats(env);
    assert.equal(counts.trackedInstallations, 1);
    assert.equal(counts.activeInstallations, 1);
    assert.equal(env.sql.prepare('SELECT first_seen FROM installations').get().first_seen, old);
  } finally { env.sql.close(); }
});

test('opt-out deletes only the matching record and is idempotent', async () => {
  const env = environment();
  try {
    await worker.fetch(event(), env);
    await worker.fetch(event(tokenB), env);
    // A throttled heartbeat must not block the deletion endpoint.
    env.EVENT_LIMIT.limit = async () => ({ success: false });
    assert.equal((await worker.fetch(event(), env)).status, 429);
    assert.equal((await worker.fetch(remove(tokenA), env)).status, 200);
    assert.equal((await worker.fetch(remove(tokenA), env)).status, 200);
    assert.equal((await stats(env)).trackedInstallations, 1);
    await worker.fetch(remove(tokenB), env);
    assert.equal((await stats(env)).trackedInstallations, 0);
  } finally { env.sql.close(); }
});

test('rejects identifiers in invalid formats, unconsented events, extra personal fields, and oversized bodies', async () => {
  const env = environment();
  try {
    assert.equal((await worker.fetch(event('device-id'), env)).status, 400);
    assert.equal((await worker.fetch(event(tokenA, {}), env)).status, 400);
    assert.equal((await worker.fetch(event(tokenA, { consentVersion: 1, email: 'not-accepted@example.com' }), env)).status, 400);
    assert.equal((await worker.fetch(event(tokenA, { consentVersion: 1, padding: 'x'.repeat(300) }), env)).status, 413);
    assert.equal((await stats(env)).trackedInstallations, 0);
  } finally { env.sql.close(); }
});

test('does not expose individual records, accepts only the website origin, and fails closed if storage fails', async () => {
  const env = environment();
  try {
    const crossOrigin = new Request('https://stats.test/v1/stats', { headers: { Origin: 'https://other.test' } });
    assert.equal((await worker.fetch(crossOrigin, env)).status, 403);
    assert.equal((await worker.fetch(new Request('https://stats.test/v1/installations'), env)).status, 405);
    assert.equal((await worker.fetch(new Request('https://stats.test/v1/stats'), {})).status, 503);
    env.INSTALL_STATS.get = () => { throw new Error('storage failed'); };
    assert.equal((await worker.fetch(event(), env)).status, 503);
  } finally { env.sql.close(); }
});

const report = (version, installType) => ({ consentVersion: 2, version, installType });

test('upgrades move activity once and preserve distinct arrivals, opt-out erases both', async () => {
  const env = environment();
  try {
    const send = (token, ...args) => worker.fetch(event(token, report(...args)), env);
    await send(tokenA, '10.6.9', 'fresh');
    await send(tokenA, '10.6.10', 'update');
    await send(tokenA, '10.6.10', 'update');
    await send(tokenA, '10.6.9', 'fresh');
    await worker.fetch(event(tokenA), env);
    await send(tokenB, '10.6.10', 'fresh');
    assert.deepEqual((await stats(env)).versions, [
      { version: '10.6.10', freshInstalls: 1, upgrades: 1, activeInstallations: 2, unknown: 0 },
      { version: '10.6.9', freshInstalls: 1, upgrades: 0, activeInstallations: 0, unknown: 0 },
    ]);
    await worker.fetch(remove(tokenA), env);
    assert.deepEqual((await stats(env)).versions, [
      { version: '10.6.10', freshInstalls: 1, upgrades: 0, activeInstallations: 1, unknown: 0 },
    ]);
  } finally { env.sql.close(); }
});

test('legacy clients stay unversioned until an upgrade. Invalid reports never count', async () => {
  const env = environment();
  try {
    for (const payload of [report('10.6', 'fresh'), report('10.6.9', 'other'),
      { ...report('10.6.9', 'fresh'), email: 'private' }]) {
      assert.equal((await worker.fetch(event(tokenA, payload), env)).status, 400);
    }
    await worker.fetch(event(), env);
    assert.equal((await stats(env)).versions[0].version, null);
    await worker.fetch(event(tokenA, report('10.6.10', 'unknown')), env);
    await worker.fetch(event(tokenB, report('10.6.10', 'unknown')), env);
    assert.deepEqual((await stats(env)).versions, [
      { version: '10.6.10', freshInstalls: 0, upgrades: 1, activeInstallations: 2, unknown: 1 },
    ]);
  } finally { env.sql.close(); }
});
