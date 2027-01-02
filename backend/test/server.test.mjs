import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { DASHBOARD_CSP, renderDashboardHtml } from '../src/dashboard.mjs';
import { DeviceAnalyticsStore } from '../src/db.mjs';
import {
  RateLimiter,
  hashIdentifier,
  parseClientIp,
  safeEqual,
  validateRegistrationPayload,
} from '../src/security.mjs';
import { createServer } from '../src/server.mjs';

const PEPPER = 'test-pepper-at-least-16-chars-long';
const CLIENT_KEY = 'test-client-key-16ch';
const ADMIN_KEY = 'test-admin-key-16ch!';

function makePayload(overrides = {}) {
  return {
    app_set_id: '11111111-2222-3333-4444-555555555555',
    app_set_id_scope: 'developer',
    installation_uuid: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
    platform: 'android',
    app_version: '1.0.7',
    device_model: 'Samsung SM-S918B',
    android_version: '15 (API 35)',
    distribution_channel: 'google_play',
    integrity_status: 'not_configured',
    app_set_id_reset_detected: false,
    ...overrides,
  };
}

test('deduplicates updates, reinstalls, and data clears while hashing App Set ID', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    // Day 1: initial launch
    const p1 = validateRegistrationPayload(makePayload()).data;
    const r1 = store.registerDevice(p1, { nowIso: '2026-12-20T10:00:00.000Z' });
    assert.equal(r1.is_new_device, true);
    assert.equal(r1.is_reinstall, false);

    // Verify raw App Set ID is NEVER stored in DB
    const rawRow = store.db
      .prepare('SELECT app_set_id_hash FROM devices WHERE device_record_id = ?')
      .get(r1.device_record_id);
    assert.notEqual(rawRow.app_set_id_hash, p1.appSetId);
    assert.equal(rawRow.app_set_id_hash, hashIdentifier(PEPPER, p1.appSetId));

    // Day 2: app update (same App Set ID, same installation UUID, new version)
    const p2 = validateRegistrationPayload(makePayload({ app_version: '1.0.8' })).data;
    const r2 = store.registerDevice(p2, { nowIso: '2026-12-21T10:00:00.000Z' });
    assert.equal(r2.device_record_id, r1.device_record_id);
    assert.equal(r2.is_new_device, false);
    assert.equal(r2.is_reinstall, false);

    // Day 3: reinstall (same App Set ID, new installation UUID)
    const p3 = validateRegistrationPayload(
      makePayload({
        app_version: '1.0.8',
        installation_uuid: '99999999-8888-4777-8666-555555555555',
      }),
    ).data;
    const r3 = store.registerDevice(p3, { nowIso: '2026-12-22T10:00:00.000Z' });
    assert.equal(r3.device_record_id, r1.device_record_id);
    assert.equal(r3.is_new_device, false);
    assert.equal(r3.is_reinstall, true);
    assert.equal(r3.total_installations_for_device, 2);

    // Day 4: app data cleared (new installation UUID, previous_device_record_id matches)
    const p4 = validateRegistrationPayload(
      makePayload({
        app_version: '1.0.8',
        installation_uuid: '77777777-6666-4555-8444-333333333333',
        previous_device_record_id: r1.device_record_id,
      }),
    ).data;
    const r4 = store.registerDevice(p4, { nowIso: '2026-12-23T10:00:00.000Z' });
    assert.equal(r4.device_record_id, r1.device_record_id);
    assert.equal(r4.is_reinstall, true);

    const summary = store.getAnalyticsSummary({ nowIso: '2026-12-23T12:00:00.000Z' });
    assert.equal(summary.totals.total_unique_devices, 1);
    assert.equal(summary.totals.total_installations, 3);
    assert.equal(summary.totals.reinstallations, 2);
    assert.equal(summary.totals.returning_devices, 1);
    assert.equal(summary.totals.data_clear_recoveries, 1);
    assert.equal(summary.totals.daily_active_devices, 1);
    assert.equal(summary.totals.weekly_active_devices, 1);
    assert.equal(summary.totals.monthly_active_devices, 1);

    // Ensure no raw IDs or hashes leak in analytics summary or anonymized list
    const serialized = JSON.stringify(summary);
    assert.equal(serialized.includes(p1.appSetId), false);
    assert.equal(serialized.includes(rawRow.app_set_id_hash), false);
    assert.equal(serialized.includes(p1.installationUuid), false);

    const devicesList = JSON.stringify(store.listAnonymizedDevices());
    assert.equal(devicesList.includes(p1.appSetId), false);
    assert.equal(devicesList.includes(rawRow.app_set_id_hash), false);
    assert.equal(devicesList.includes(p1.installationUuid), false);
  } finally {
    store.close();
  }
});

test('never silently merges devices on App Set ID reset and records reset transparently', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    const first = store.registerDevice(
      validateRegistrationPayload(makePayload()).data,
      { nowIso: '2026-12-20T00:00:00.000Z' },
    );
    const afterReset = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: '22222222-3333-4444-5555-666666666666',
          installation_uuid: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff',
          app_set_id_reset_detected: true,
          previous_device_record_id: first.device_record_id,
        }),
      ).data,
      { nowIso: '2026-12-21T00:00:00.000Z' },
    );

    assert.notEqual(afterReset.device_record_id, first.device_record_id);
    assert.equal(afterReset.identity_reset_recorded, true);

    // Unflagged App Set ID change on the same installation_uuid also records reset transparently
    const unflaggedReset = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: '33333333-4444-5555-6666-777777777777',
          installation_uuid: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff',
          app_set_id_reset_detected: false,
        }),
      ).data,
      { nowIso: '2026-12-22T00:00:00.000Z' },
    );
    assert.notEqual(unflaggedReset.device_record_id, afterReset.device_record_id);
    assert.equal(unflaggedReset.identity_reset_recorded, true);

    const summary = store.getAnalyticsSummary({ nowIso: '2026-12-22T01:00:00.000Z' });
    assert.equal(summary.totals.total_unique_devices, 3);
    assert.equal(summary.totals.identifier_resets, 2);
  } finally {
    store.close();
  }
});

test('supports installation_only fallback, preserves events on upgrade, and retains hash on transient loss', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    const noGms1 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: '',
          installation_uuid: '10000000-0000-4000-8000-000000000001',
          distribution_channel: 'direct_apk',
          app_version: '1.1.0',
        }),
      ).data,
      { nowIso: '2026-12-20T09:00:00.000Z' },
    );
    const noGms2 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: null,
          installation_uuid: '10000000-0000-4000-8000-000000000002',
          distribution_channel: 'direct_apk',
        }),
      ).data,
      { nowIso: '2026-12-20T10:00:00.000Z' },
    );
    assert.notEqual(noGms1.device_record_id, noGms2.device_record_id);
    assert.equal(noGms1.identity_source, 'installation_only');

    // Day 2: Play services becomes available AND app version updated
    const upgraded = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: 'abcdefab-1234-5678-9012-abcdefabcdef',
          app_set_id_scope: 'app',
          installation_uuid: '10000000-0000-4000-8000-000000000001',
          distribution_channel: 'direct_apk',
          app_version: '1.1.2',
          firebase_installation_id: 'firebase-inst-id-123456',
        }),
      ).data,
      { nowIso: '2026-12-21T09:00:00.000Z' },
    );
    assert.equal(upgraded.device_record_id, noGms1.device_record_id);
    assert.equal(upgraded.identity_source, 'app_set_id');

    const events = store.db
      .prepare('SELECT event_type FROM identity_events WHERE device_record_id = ? ORDER BY rowid ASC')
      .all(noGms1.device_record_id)
      .map((r) => r.event_type);
    assert.deepEqual(events, ['new_device', 'upgraded_to_app_set_id', 'app_update', 'returning']);

    const devRow = store.db
      .prepare('SELECT app_set_id_hash, app_set_id_scope, firebase_installation_id_hash FROM devices WHERE device_record_id = ?')
      .get(noGms1.device_record_id);
    assert.equal(devRow.firebase_installation_id_hash, hashIdentifier(PEPPER, 'firebase-inst-id-123456'));

    // Day 3: transient Play services loss (app_set_id missing) preserves hash & scope
    const transient = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: null,
          installation_uuid: '10000000-0000-4000-8000-000000000001',
          distribution_channel: 'direct_apk',
          app_version: '1.1.2',
        }),
      ).data,
      { nowIso: '2026-12-22T09:00:00.000Z' },
    );
    assert.equal(transient.device_record_id, noGms1.device_record_id);
    assert.equal(transient.identity_source, 'app_set_id');
    const afterTransient = store.db
      .prepare('SELECT app_set_id_hash, app_set_id_scope FROM devices WHERE device_record_id = ?')
      .get(noGms1.device_record_id);
    assert.equal(afterTransient.app_set_id_hash, devRow.app_set_id_hash);
    assert.equal(afterTransient.app_set_id_scope, 'app');
  } finally {
    store.close();
  }
});

test('rejects forbidden hardware identifiers including case and separator variants', () => {
  for (const field of [
    'imei',
    'IMEI',
    'imsi',
    'mac_address',
    'macAddress',
    'mac-address',
    'serial_number',
    'serial',
    'android_id',
    'androidId',
    'gaid',
    'advertising_id',
    'bssid',
  ]) {
    const res = validateRegistrationPayload({ ...makePayload(), [field]: 'forbidden' });
    assert.equal(res.ok, false, `Expected ${field} to be rejected`);
  }
});

test('validates payload edge cases, sanitizes control/BiDi chars, and rejects bad pepper', () => {
  assert.throws(() => new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: 'short' }));
  assert.equal(validateRegistrationPayload(null).ok, false);
  assert.equal(validateRegistrationPayload([]).ok, false);
  assert.equal(validateRegistrationPayload(makePayload({ installation_uuid: 'not-a-uuid' })).ok, false);
  assert.equal(validateRegistrationPayload(makePayload({ app_set_id: 'bad$id' })).ok, false);
  assert.equal(validateRegistrationPayload(makePayload({ platform: 'ios' })).ok, false);
  assert.equal(validateRegistrationPayload(makePayload({ firebase_installation_id: 'bad\nvalue!' })).ok, false);

  const sanitized = validateRegistrationPayload(
    makePayload({
      device_model: 'Pixel\u0000\u202e 9\u0085',
      distribution_channel: 'unknown_store',
      integrity_status: 'bogus_status',
    }),
  );
  assert.equal(sanitized.ok, true);
  assert.equal(sanitized.data.deviceModel, 'Pixel 9');
  assert.equal(sanitized.data.distributionChannel, 'unknown');
  assert.equal(sanitized.data.integrityStatus, 'unverified');
});

test('consumes nonces atomically, rejects replay/expiry, downgrades nonce-less token_acquired, and prunes', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    const t0 = Date.parse('2026-12-20T10:00:00.000Z');
    const issued = store.issueNonce({ ttlMs: 60_000, nowMs: t0 });

    // Valid nonce -> unverified and consumed
    const r1 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({ integrity_status: 'token_acquired', integrity_nonce: issued.nonce }),
      ).data,
      { nowIso: new Date(t0 + 10_000).toISOString() },
    );
    assert.equal(r1.integrity_status, 'unverified');

    // Replay same nonce -> failed
    const r2 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({ integrity_status: 'token_acquired', integrity_nonce: issued.nonce }),
      ).data,
      { nowIso: new Date(t0 + 11_000).toISOString() },
    );
    assert.equal(r2.integrity_status, 'failed');

    // Expired nonce -> failed
    const expiring = store.issueNonce({ ttlMs: 5_000, nowMs: t0 });
    const r3 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({ integrity_status: 'token_acquired', integrity_nonce: expiring.nonce }),
      ).data,
      { nowIso: new Date(t0 + 10_000).toISOString() },
    );
    assert.equal(r3.integrity_status, 'failed');

    // Missing nonce with token_acquired -> downgraded to unverified
    const r4 = store.registerDevice(
      validateRegistrationPayload(makePayload({ integrity_status: 'token_acquired' })).data,
      { nowIso: new Date(t0 + 12_000).toISOString() },
    );
    assert.equal(r4.integrity_status, 'unverified');

    // Pruning deletes used and expired nonces
    const pruned = store.pruneExpiredNonces(t0 + 10_000);
    assert.equal(pruned, 2);
  } finally {
    store.close();
  }
});

test('computes DAD/WAD/MAD window boundaries accurately and excludes future timestamps', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    const entries = [
      { id: '11111111-1111-4111-8111-000000000001', iso: '2026-12-31T12:00:00.000Z' }, // today (day 0)
      { id: '11111111-1111-4111-8111-000000000002', iso: '2026-12-25T00:00:00.000Z' }, // day -6 (in WAD)
      { id: '11111111-1111-4111-8111-000000000003', iso: '2026-12-24T23:59:59.000Z' }, // day -7 (MAD only)
      { id: '11111111-1111-4111-8111-000000000004', iso: '2026-12-02T00:00:00.000Z' }, // day -29 (in MAD)
      { id: '11111111-1111-4111-8111-000000000005', iso: '2026-12-01T23:59:59.000Z' }, // day -30 (out)
      { id: '11111111-1111-4111-8111-000000000006', iso: '2027-01-02T12:00:00.000Z' }, // future (excluded)
    ];

    for (const e of entries) {
      store.registerDevice(
        validateRegistrationPayload(
          makePayload({ app_set_id: e.id, installation_uuid: e.id }),
        ).data,
        { nowIso: e.iso },
      );
    }

    const summary = store.getAnalyticsSummary({ nowIso: '2026-12-31T23:00:00.000Z' });
    assert.equal(summary.totals.total_unique_devices, 6);
    assert.equal(summary.totals.new_unique_devices_today, 1);
    assert.equal(summary.totals.new_unique_devices_7d, 2);
    assert.equal(summary.totals.new_unique_devices_30d, 4);
    assert.equal(summary.totals.daily_active_devices, 1);
    assert.equal(summary.totals.weekly_active_devices, 2);
    assert.equal(summary.totals.monthly_active_devices, 4);
    assert.equal(summary.daily_series.length, 14);
    assert.equal(summary.daily_series[0].date, '2026-12-18');
    assert.equal(summary.daily_series[13].date, '2026-12-31');
    assert.equal(summary.daily_series[13].active_devices, 1);

    // Limit clamping checks
    assert.equal(store.listAnonymizedDevices({ limit: 0 }).length, 1);
    assert.equal(store.listAnonymizedDevices({ limit: -5 }).length, 1);
    assert.equal(store.listAnonymizedDevices({ limit: 1.9 }).length, 1);
    assert.equal(store.listAnonymizedDevices({ limit: 'abc' }).length, 6);
  } finally {
    store.close();
  }
});

test('RateLimiter enforces sliding window, evicts expired/oldest entries, and validates options', () => {
  assert.throws(() => new RateLimiter({ maxRequests: 0 }));
  assert.throws(() => new RateLimiter({ maxRequests: Number.NaN }));
  assert.throws(() => new RateLimiter({ windowMs: -1 }));

  const limiter = new RateLimiter({ maxRequests: 2, windowMs: 1_000, maxKeys: 3, sweepInterval: 10 });
  assert.equal(limiter.check('a', 0).allowed, true);
  assert.equal(limiter.check('a', 100).allowed, true);
  assert.equal(limiter.check('a', 200).allowed, false);
  // After window elapses, allowed again
  assert.equal(limiter.check('a', 1_100).allowed, true);

  // Bounded maxKeys eviction
  limiter.check('b', 1_100);
  limiter.check('c', 1_100);
  limiter.check('d', 1_100);
  assert.ok(limiter.size <= 3);

  // Sweep removes expired entries
  limiter.sweep(5_000);
  assert.equal(limiter.size, 0);
});

test('safeEqual and parseClientIp handle edge cases safely', () => {
  assert.equal(safeEqual('secret-a', 'secret-a'), true);
  assert.equal(safeEqual('secret-a', 'secret-longer'), false);
  assert.equal(safeEqual('', ''), false);
  assert.equal(safeEqual(null, 'a'), false);

  const req = {
    socket: { remoteAddress: '10.0.0.1' },
    headers: { 'x-forwarded-for': '198.51.100.1, 203.0.113.5' },
  };
  assert.equal(parseClientIp(req, false), '10.0.0.1');
  assert.equal(parseClientIp(req, true), '203.0.113.5');
  assert.equal(parseClientIp(req, 2), '198.51.100.1');
});

test('persists data across file-backed SQLite reopen with WAL enabled', () => {
  const dir = mkdtempSync(join(tmpdir(), 'imposter-analytics-'));
  const dbPath = join(dir, 'analytics.sqlite');
  let store1;
  let store2;
  try {
    store1 = new DeviceAnalyticsStore({ dbPath, pepper: PEPPER });
    const r1 = store1.registerDevice(validateRegistrationPayload(makePayload()).data);
    store1.close();
    store1 = null;

    store2 = new DeviceAnalyticsStore({ dbPath, pepper: PEPPER });
    assert.equal(store2.getAnalyticsSummary().totals.total_unique_devices, 1);
    assert.equal(store2.listAnonymizedDevices()[0].device_record_id, r1.device_record_id);
  } finally {
    store1?.close();
    store2?.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('HTTP API enforces auth, CSP headers, payload limits, 404/admin rate limits, concurrency dedup, and dashboard', async () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  const server = createServer({
    store,
    apiClientKey: CLIENT_KEY,
    adminDashboardKey: ADMIN_KEY,
    rateLimitMax: 10,
    adminRateLimitMax: 6,
    rateLimitWindowMs: 60_000,
    logger: { info() {}, error() {} },
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;

  try {
    // Health & dashboard with strict CSP and headers
    const health = await fetch(`${baseUrl}/healthz`);
    assert.equal(health.status, 200);
    assert.equal(health.headers.get('referrer-policy'), 'no-referrer');

    const dash = await fetch(`${baseUrl}/dashboard`);
    assert.equal(dash.status, 200);
    assert.equal(dash.headers.get('content-security-policy'), DASHBOARD_CSP);
    assert.ok(DASHBOARD_CSP.includes("script-src 'sha256-"));
    assert.equal(dash.headers.get('x-frame-options'), 'DENY');
    assert.equal(dash.headers.get('x-content-type-options'), 'nosniff');
    const dashHtml = await dash.text();
    assert.equal(dashHtml, renderDashboardHtml());
    assert.ok(dashHtml.includes('Imposter Party'));
    assert.ok(dashHtml.includes('Recent Anonymized Devices'));

    // Unauthenticated register rejected
    const unauth = await fetch(`${baseUrl}/v1/devices/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(makePayload()),
    });
    assert.equal(unauth.status, 401);

    // Invalid JSON -> 400; oversized body (>32 KB) -> 413
    const badJson = await fetch(`${baseUrl}/v1/devices/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-API-Key': CLIENT_KEY },
      body: '{not-json',
    });
    assert.equal(badJson.status, 400);

    const tooLarge = await fetch(`${baseUrl}/v1/devices/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-API-Key': CLIENT_KEY },
      body: JSON.stringify({ pad: 'x'.repeat(40_000) }),
    });
    assert.equal(tooLarge.status, 413);

    // Concurrent duplicate registrations create strictly 1 device (one 201, one 200)
    const body = JSON.stringify(makePayload({ integrity_status: 'verified_play' }));
    const [resA, resB] = await Promise.all([
      fetch(`${baseUrl}/v1/devices/register`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-API-Key': CLIENT_KEY },
        body,
      }),
      fetch(`${baseUrl}/v1/devices/register`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-API-Key': CLIENT_KEY },
        body,
      }),
    ]);
    assert.deepEqual([resA.status, resB.status].sort(), [200, 201]);
    const jsonA = await resA.json();
    const jsonB = await resB.json();
    assert.equal(jsonA.device_record_id, jsonB.device_record_id);
    assert.equal(jsonA.integrity_status, 'unverified');

    // Nonce endpoint
    const nonceRes = await fetch(`${baseUrl}/v1/integrity/nonce`, {
      method: 'POST',
      headers: { 'X-API-Key': CLIENT_KEY },
    });
    assert.equal(nonceRes.status, 200);
    const nonceJson = await nonceRes.json();
    assert.ok(nonceJson.nonce.length >= 16);

    // Admin endpoints accept Bearer (case-insensitive) and X-Admin-Key, reject unauthenticated
    const adminUnauth = await fetch(`${baseUrl}/v1/analytics/summary`);
    assert.equal(adminUnauth.status, 401);

    const adminOk = await fetch(`${baseUrl}/v1/analytics/summary`, {
      headers: { Authorization: `bearer ${ADMIN_KEY}` },
    });
    assert.equal(adminOk.status, 200);
    const summary = await adminOk.json();
    assert.equal(summary.totals.total_unique_devices, 1);

    const devicesRes = await fetch(`${baseUrl}/v1/analytics/devices?limit=5`, {
      headers: { 'X-Admin-Key': ADMIN_KEY },
    });
    assert.equal(devicesRes.status, 200);
    const devicesJson = await devicesRes.json();
    assert.equal(devicesJson.devices.length, 1);
    assert.equal(devicesJson.devices[0].app_set_id_hash, undefined);

    // Stricter shared admin rate limit triggers 429
    let hit429 = false;
    for (let i = 0; i < 10; i++) {
      const r = await fetch(`${baseUrl}/v1/analytics/summary`, {
        headers: { Authorization: `Bearer ${ADMIN_KEY}` },
      });
      if (r.status === 429) {
        hit429 = true;
        assert.ok(r.headers.get('retry-after'));
        break;
      }
    }
    assert.equal(hit429, true);

    // Distinct unknown 404 paths share one rate-limit bucket
    let hit404Rate = false;
    for (let i = 0; i < 12; i++) {
      const r = await fetch(`${baseUrl}/nonexistent-scan-${i}`);
      if (r.status === 429) {
        hit404Rate = true;
        break;
      }
    }
    assert.equal(hit404Rate, true);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    store.close();
  }
});
