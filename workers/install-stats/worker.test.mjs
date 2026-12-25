import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import worker from './worker.mjs';

const tokenA = 'a'.repeat(64);
const tokenB = 'b'.repeat(64);
function environment() {
  const sql = new DatabaseSync(':memory:');
  sql.exec(readFileSync(new URL('./migrations/0001_installations.sql', import.meta.url), 'utf8'));
  return {
    sql,
    DB: { prepare(query) { return { bind(...args) { return {
      async first() { return sql.prepare(query).get(...args); },
      async run() { sql.prepare(query).run(...args); return { success: true }; },
    }; }, async first() { return sql.prepare(query).get(); } }; } },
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
    assert.deepEqual(Object.keys(rows[0]).sort(), ['first_seen', 'id_hash', 'last_seen']);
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
    env.DB.prepare = () => { throw new Error('storage failed'); };
    assert.equal((await worker.fetch(event(), env)).status, 503);
  } finally { env.sql.close(); }
});
