import { createHmac, timingSafeEqual } from 'node:crypto';

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const APP_SET_ID_REGEX = /^[a-zA-Z0-9_-]{8,128}$/;

const ALLOWED_SCOPES = new Set(['developer', 'app', 'unavailable']);
const ALLOWED_CHANNELS = new Set(['google_play', 'direct_apk', 'other_store', 'unknown']);
const ALLOWED_INTEGRITY = new Set([
  'verified_play',
  'token_acquired',
  'unverified',
  'unavailable_direct_apk',
  'not_configured',
  'unavailable',
  'failed',
]);

export function safeEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || !a || !b) {
    return false;
  }
  const bufA = Buffer.from(a);
  const bufB = Buffer.from(b);
  if (bufA.length !== bufB.length) return false;
  return timingSafeEqual(bufA, bufB);
}

export function hashIdentifier(pepper, rawId) {
  const normalized = String(rawId).trim().toLowerCase();
  return createHmac('sha256', pepper).update(normalized).digest('hex');
}

function cleanText(value, fallback, maxLen = 64) {
  if (typeof value !== 'string') return fallback;
  const trimmed = value.replace(/[\u0000-\u001f\u007f]/g, '').trim();
  return trimmed ? trimmed.slice(0, maxLen) : fallback;
}

/**
 * Validates and minimizes incoming registration payload.
 * Rejects restricted hardware identifier fields if sent unexpectedly.
 */
export function validateRegistrationPayload(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { ok: false, error: 'Payload must be a JSON object.' };
  }

  const forbidden = ['imei', 'imsi', 'mac_address', 'macAddress', 'serial_number', 'serial', 'android_id'];
  for (const key of forbidden) {
    if (key in raw) {
      return { ok: false, error: `Forbidden hardware identifier field: ${key}` };
    }
  }

  const installationUuid =
    typeof raw.installation_uuid === 'string' ? raw.installation_uuid.trim().toLowerCase() : '';
  if (!UUID_REGEX.test(installationUuid)) {
    return { ok: false, error: 'installation_uuid must be a valid UUID.' };
  }

  let appSetId = null;
  if (raw.app_set_id !== undefined && raw.app_set_id !== null && raw.app_set_id !== '') {
    if (typeof raw.app_set_id !== 'string' || !APP_SET_ID_REGEX.test(raw.app_set_id.trim())) {
      return { ok: false, error: 'app_set_id has invalid format.' };
    }
    appSetId = raw.app_set_id.trim().toLowerCase();
  }

  const rawScope = typeof raw.app_set_id_scope === 'string' ? raw.app_set_id_scope.trim().toLowerCase() : 'unavailable';
  const appSetIdScope = appSetId && ALLOWED_SCOPES.has(rawScope) ? rawScope : 'unavailable';

  const platform =
    typeof raw.platform === 'string' ? raw.platform.trim().toLowerCase() : 'android';
  if (platform !== 'android') {
    return { ok: false, error: 'Only android platform is supported.' };
  }

  const rawChannel =
    typeof raw.distribution_channel === 'string' ? raw.distribution_channel.trim().toLowerCase() : 'unknown';
  const distributionChannel = ALLOWED_CHANNELS.has(rawChannel) ? rawChannel : 'unknown';

  const rawIntegrity =
    typeof raw.integrity_status === 'string' ? raw.integrity_status.trim().toLowerCase() : 'not_configured';
  const integrityStatus = ALLOWED_INTEGRITY.has(rawIntegrity) ? rawIntegrity : 'unverified';

  let firebaseInstallationId = null;
  if (
    typeof raw.firebase_installation_id === 'string' &&
    raw.firebase_installation_id.trim().length >= 8 &&
    raw.firebase_installation_id.trim().length <= 128
  ) {
    firebaseInstallationId = raw.firebase_installation_id.trim();
  }

  let previousDeviceRecordId = null;
  if (
    typeof raw.previous_device_record_id === 'string' &&
    UUID_REGEX.test(raw.previous_device_record_id.trim())
  ) {
    previousDeviceRecordId = raw.previous_device_record_id.trim().toLowerCase();
  }

  return {
    ok: true,
    data: {
      appSetId,
      appSetIdScope,
      installationUuid,
      firebaseInstallationId,
      platform,
      appVersion: cleanText(raw.app_version, 'unknown', 32),
      deviceModel: cleanText(raw.device_model, 'Android Device', 64),
      androidVersion: cleanText(raw.android_version, 'unknown', 32),
      distributionChannel,
      integrityStatus,
      integrityToken:
        typeof raw.integrity_token === 'string' ? raw.integrity_token.trim().slice(0, 4096) : null,
      integrityNonce:
        typeof raw.integrity_nonce === 'string' ? raw.integrity_nonce.trim().slice(0, 128) : null,
      appSetIdResetDetected: raw.app_set_id_reset_detected === true,
      previousDeviceRecordId,
    },
  };
}

/**
 * In-memory sliding-window rate limiter keyed by client API key or remote address.
 */
export class RateLimiter {
  constructor({ maxRequests = 60, windowMs = 60_000 } = {}) {
    this.maxRequests = maxRequests;
    this.windowMs = windowMs;
    this.hits = new Map();
  }

  check(key, nowMs = Date.now()) {
    const cutoff = nowMs - this.windowMs;
    const list = (this.hits.get(key) || []).filter((ts) => ts > cutoff);
    if (list.length >= this.maxRequests) {
      const oldest = list[0];
      const retryAfterSeconds = Math.max(1, Math.ceil((oldest + this.windowMs - nowMs) / 1000));
      this.hits.set(key, list);
      return { allowed: false, retryAfterSeconds };
    }
    list.push(nowMs);
    this.hits.set(key, list);
    return { allowed: true, retryAfterSeconds: 0 };
  }
}

export async function readJsonBody(req, maxBytes = 32 * 1024) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > maxBytes) {
      const err = new Error('Request body too large.');
      err.statusCode = 413;
      throw err;
    }
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString('utf8');
  if (!text.trim()) return {};
  try {
    return JSON.parse(text);
  } catch {
    const err = new Error('Invalid JSON payload.');
    err.statusCode = 400;
    throw err;
  }
}
