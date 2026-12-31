import assert from 'node:assert/strict';
import test from 'node:test';
import { DeviceAnalyticsStore } from '../src/db.mjs';
import { createServer } from '../src/server.mjs';
import { hashIdentifier, validateRegistrationPayload } from '../src/security.mjs';

const PEPPER = 'test-pepper-at-least-16-chars-long';
const CLIENT_KEY = 'test-client-key';
const ADMIN_KEY = 'test-admin-key';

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
    const rawRow = store.db.prepare('SELECT app_set_id_hash FROM devices WHERE device_record_id = ?').get(r1.device_record_id);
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
    const summary = store.getAnalyticsSummary({ nowIso: '2026-12-21T01:00:00.000Z' });
    assert.equal(summary.totals.total_unique_devices, 2);
    assert.equal(summary.totals.identifier_resets, 1);
  } finally {
    store.close();
  }
});

test('supports installation_only fallback and upgrades when App Set ID appears later', () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  try {
    const noGms1 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: null,
          installation_uuid: '10000000-0000-4000-8000-000000000001',
          distribution_channel: 'direct_apk',
        }),
      ).data,
    );
    const noGms2 = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: null,
          installation_uuid: '10000000-0000-4000-8000-000000000002',
          distribution_channel: 'direct_apk',
        }),
      ).data,
    );
    assert.notEqual(noGms1.device_record_id, noGms2.device_record_id);
    assert.equal(noGms1.identity_source, 'installation_only');

    // Now Google Play services becomes available for first installation
    const upgraded = store.registerDevice(
      validateRegistrationPayload(
        makePayload({
          app_set_id: 'abcdefab-1234-5678-9012-abcdefabcdef',
          app_set_id_scope: 'app',
          installation_uuid: '10000000-0000-4000-8000-000000000001',
          distribution_channel: 'direct_apk',
        }),
      ).data,
    );
    assert.equal(upgraded.device_record_id, noGms1.device_record_id);
    assert.equal(upgraded.identity_source, 'app_set_id');
  } finally {
    store.close();
  }
});

test('rejects forbidden hardware identifiers', () => {
  for (const field of ['imei', 'imsi', 'mac_address', 'serial_number', 'android_id']) {
    const res = validateRegistrationPayload({ ...makePayload(), [field]: 'forbidden' });
    assert.equal(res.ok, false);
  }
});

test('HTTP API enforces auth, rate limits, nonce flow, concurrency dedup, and serves dashboard', async () => {
  const store = new DeviceAnalyticsStore({ dbPath: ':memory:', pepper: PEPPER });
  const server = createServer({
    store,
    apiClientKey: CLIENT_KEY,
    adminDashboardKey: ADMIN_KEY,
    rateLimitMax: 10,
    rateLimitWindowMs: 60_000,
    logger: { info() {}, error() {} },
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;

  try {
    // Health & dashboard
    const health = await fetch(`${baseUrl}/healthz`);
    assert.equal(health.status, 200);
    const dash = await fetch(`${baseUrl}/dashboard`);
    assert.equal(dash.status, 200);
    const dashHtml = await dash.text();
    assert.ok(dashHtml.includes('Imposter Party'));

    // Unauthenticated register rejected
    const unauth = await fetch(`${baseUrl}/v1/devices/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(makePayload()),
    });
    assert.equal(unauth.status, 401);

    // Concurrent duplicate registrations create strictly 1 device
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
    const jsonA = await resA.json();
    const jsonB = await resB.json();
    assert.equal(jsonA.device_record_id, jsonB.device_record_id);
    // Self-asserted verified_play must be downgraded to unverified server-side
    assert.equal(jsonA.integrity_status, 'unverified');

    // Nonce endpoint
    const nonceRes = await fetch(`${baseUrl}/v1/integrity/nonce`, {
      method: 'POST',
      headers: { 'X-API-Key': CLIENT_KEY },
    });
    assert.equal(nonceRes.status, 200);
    const nonceJson = await nonceRes.json();
    assert.ok(nonceJson.nonce.length >= 16);

    // Admin endpoint rejects missing key and succeeds with valid key
    const adminUnauth = await fetch(`${baseUrl}/v1/analytics/summary`);
    assert.equal(adminUnauth.status, 401);
    const adminOk = await fetch(`${baseUrl}/v1/analytics/summary`, {
      headers: { Authorization: `Bearer ${ADMIN_KEY}` },
    });
    assert.equal(adminOk.status, 200);
    const summary = await adminOk.json();
    assert.equal(summary.totals.total_unique_devices, 1);

    // Rate limiting triggers 429 after maxRequests
    let hit429 = false;
    for (let i = 0; i < 15; i++) {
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
  } finally {
    await new Promise((resolve) => server.close(resolve));
    store.close();
  }
});
