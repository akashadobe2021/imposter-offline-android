import { createHash, createHmac, timingSafeEqual } from 'node:crypto';

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const APP_SET_ID_REGEX = /^[a-zA-Z0-9_-]{8,128}$/;
const FIREBASE_ID_REGEX = /^[a-zA-Z0-9_.:-]{8,128}$/;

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

const FORBIDDEN_HARDWARE_KEYS = new Set([
  'imei',
  'imsi',
  'meid',
  'macaddress',
  'mac',
  'serialnumber',
  'serial',
  'androidid',
  'advertisingid',
  'gaid',
  'adid',
  'bssid',
  'iccid',
  'phonenumber',
  'simserial',
  'oaid',
  'hardwareid',
]);

/**
 * Constant-time string equality check that hashes both inputs to fixed-length
 * digests so secret length mismatches do not short-circuit.
 */
export function safeEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || !a || !b) {
    return false;
  }
  const digestA = createHash('sha256').update(a, 'utf8').digest();
  const digestB = createHash('sha256').update(b, 'utf8').digest();
  return timingSafeEqual(digestA, digestB);
}

export function hashIdentifier(pepper, rawId) {
  const normalized = String(rawId).trim().toLowerCase();
  return createHmac('sha256', pepper).update(normalized).digest('hex');
}

function cleanText(value, fallback, maxLen = 64) {
  if (typeof value !== 'string') return fallback;
  // Strip ASCII/C1 control chars and BiDi override characters.
  const trimmed = value
    .replace(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/g, '')
    .trim();
  return trimmed ? trimmed.slice(0, maxLen) : fallback;
}

function normalizeFieldName(key) {
  return key.toLowerCase().replace(/[-_\s]/g, '');
}

/**
 * Parses the client IP from a request. Only consults `X-Forwarded-For` when
 * `trustProxy` is explicitly enabled (`true` for 1 proxy hop, or a positive
 * integer hop count).
 */
export function parseClientIp(req, trustProxy = false) {
  const socketIp = req.socket?.remoteAddress || 'unknown';
  if (!trustProxy) return socketIp;

  const xff = req.headers?.['x-forwarded-for'];
  if (typeof xff !== 'string' || !xff.trim()) return socketIp;

  const parts = xff
    .split(',')
    .map((p) => p.trim())
    .filter(Boolean);
  if (parts.length === 0) return socketIp;

  const hops = typeof trustProxy === 'number' && Number.isInteger(trustProxy) && trustProxy > 0
    ? trustProxy
    : 1;
  const idx = Math.max(0, parts.length - hops);
  return parts[idx] || socketIp;
}

/**
 * Validates and minimizes incoming registration payload.
 * Rejects restricted hardware identifier fields (including case/separator variants).
 */
export function validateRegistrationPayload(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { ok: false, error: 'Payload must be a JSON object.' };
  }

  for (const key of Object.keys(raw)) {
    if (FORBIDDEN_HARDWARE_KEYS.has(normalizeFieldName(key))) {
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

  const rawScope =
    typeof raw.app_set_id_scope === 'string' ? raw.app_set_id_scope.trim().toLowerCase() : 'unavailable';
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
    raw.firebase_installation_id !== undefined &&
    raw.firebase_installation_id !== null &&
    raw.firebase_installation_id !== ''
  ) {
    if (
      typeof raw.firebase_installation_id !== 'string' ||
      !FIREBASE_ID_REGEX.test(raw.firebase_installation_id.trim())
    ) {
      return { ok: false, error: 'firebase_installation_id has invalid format.' };
    }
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
 * Bounded in-memory sliding-window rate limiter with periodic expiry sweeping
 * and LRU key eviction to prevent unbounded memory growth.
 */
export class RateLimiter {
  constructor({
    maxRequests = 60,
    windowMs = 60_000,
    maxKeys = 10_000,
    sweepInterval = 256,
  } = {}) {
    if (!Number.isFinite(maxRequests) || maxRequests <= 0) {
      throw new RangeError('RateLimiter maxRequests must be a positive finite number.');
    }
    if (!Number.isFinite(windowMs) || windowMs <= 0) {
      throw new RangeError('RateLimiter windowMs must be a positive finite number.');
    }
    if (!Number.isInteger(maxKeys) || maxKeys <= 0) {
      throw new RangeError('RateLimiter maxKeys must be a positive integer.');
    }
    this.maxRequests = Math.floor(maxRequests);
    this.windowMs = windowMs;
    this.maxKeys = maxKeys;
    this.sweepInterval = Math.max(1, Math.floor(sweepInterval));
    this.hits = new Map();
    this._ops = 0;
  }

  get size() {
    return this.hits.size;
  }

  sweep(nowMs = Date.now()) {
    const cutoff = nowMs - this.windowMs;
    for (const [key, timestamps] of this.hits) {
      const active = timestamps.filter((ts) => ts > cutoff);
      if (active.length === 0) {
        this.hits.delete(key);
      } else if (active.length !== timestamps.length) {
        this.hits.set(key, active);
      }
    }
  }

  check(key, nowMs = Date.now()) {
    this._ops += 1;
    if (this._ops % this.sweepInterval === 0 || (!this.hits.has(key) && this.hits.size >= this.maxKeys)) {
      this.sweep(nowMs);
    }

    if (!this.hits.has(key) && this.hits.size >= this.maxKeys) {
      const oldestKey = this.hits.keys().next().value;
      if (oldestKey !== undefined) {
        this.hits.delete(oldestKey);
      }
    }

    const cutoff = nowMs - this.windowMs;
    const prev = this.hits.get(key);
    const list = prev ? prev.filter((ts) => ts > cutoff) : [];

    // Refresh key position for LRU eviction ordering.
    if (prev) {
      this.hits.delete(key);
    }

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
      err.closeConnection = true;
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
