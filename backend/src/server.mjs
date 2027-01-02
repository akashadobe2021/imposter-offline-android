import { mkdirSync } from 'node:fs';
import http from 'node:http';
import { dirname } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DASHBOARD_CSP, renderDashboardHtml } from './dashboard.mjs';
import { DeviceAnalyticsStore } from './db.mjs';
import {
  RateLimiter,
  parseClientIp,
  readJsonBody,
  safeEqual,
  validateRegistrationPayload,
} from './security.mjs';

const KNOWN_PLACEHOLDER_SECRETS = new Set([
  'replace-with-strong-random-pepper',
  'replace-with-client-api-key',
  'replace-with-strong-admin-key',
  'dev-only-pepper-change-me-123456',
  'dev-client-key',
  'dev-admin-key',
]);

function sendJson(res, statusCode, payload, extraHeaders = {}) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Referrer-Policy': 'no-referrer',
    ...extraHeaders,
  });
  res.end(body);
}

function extractAdminKey(req) {
  const auth = req.headers.authorization;
  if (typeof auth === 'string') {
    const match = auth.match(/^Bearer\s+(.+)$/i);
    if (match) return match[1].trim();
  }
  return typeof req.headers['x-admin-key'] === 'string' ? req.headers['x-admin-key'].trim() : '';
}

function parseTrustProxy(value) {
  if (typeof value === 'boolean' || (typeof value === 'number' && Number.isInteger(value) && value >= 0)) {
    return value;
  }
  if (typeof value !== 'string') return false;
  const trimmed = value.trim().toLowerCase();
  if (!trimmed || trimmed === 'false' || trimmed === '0' || trimmed === 'no') return false;
  if (trimmed === 'true' || trimmed === 'yes') return true;
  const hops = Number(trimmed);
  return Number.isInteger(hops) && hops > 0 ? hops : false;
}

function parsePositiveInt(raw, fallback, name, max = Number.MAX_SAFE_INTEGER) {
  if (raw === undefined || raw === null || String(raw).trim() === '') return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n <= 0 || n > max) {
    throw new Error(`${name} must be a positive integer${max < Number.MAX_SAFE_INTEGER ? ` <= ${max}` : ''}.`);
  }
  return n;
}

export function createServer({
  store,
  apiClientKey,
  adminDashboardKey,
  rateLimitMax = 60,
  adminRateLimitMax,
  rateLimitWindowMs = 60_000,
  trustProxy = false,
  logger = console,
}) {
  const resolvedAdminLimit =
    adminRateLimitMax !== undefined ? adminRateLimitMax : Math.min(rateLimitMax, 20);
  const limiter = new RateLimiter({ maxRequests: rateLimitMax, windowMs: rateLimitWindowMs });
  const adminLimiter = new RateLimiter({
    maxRequests: resolvedAdminLimit,
    windowMs: rateLimitWindowMs,
  });
  const dashboardHtml = renderDashboardHtml();

  const server = http.createServer(async (req, res) => {
    const method = req.method || 'GET';
    let url;
    try {
      url = new URL(req.url || '/', 'http://localhost');
    } catch {
      return sendJson(res, 400, { error: 'Malformed request URL.' });
    }
    const path = url.pathname;

    if (method === 'GET' && path === '/healthz') {
      return sendJson(res, 200, { status: 'ok' });
    }

    if (method === 'GET' && (path === '/' || path === '/dashboard')) {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Security-Policy': DASHBOARD_CSP,
        'X-Content-Type-Options': 'nosniff',
        'X-Frame-Options': 'DENY',
        'Referrer-Policy': 'no-referrer',
        'Permissions-Policy': 'camera=(), microphone=(), geolocation=()',
        'Cache-Control': 'no-store',
      });
      res.end(dashboardHtml);
      return;
    }

    const clientIp = parseClientIp(req, trustProxy);
    const isAdminRoute = path === '/v1/analytics/summary' || path === '/v1/analytics/devices';
    const isNonceRoute = path === '/v1/integrity/nonce';
    const isRegisterRoute = path === '/v1/devices/register';

    let rate;
    if (isAdminRoute) {
      rate = adminLimiter.check(`admin:${clientIp}`);
    } else if (isNonceRoute) {
      rate = limiter.check(`nonce:${clientIp}`);
    } else if (isRegisterRoute) {
      rate = limiter.check(`register:${clientIp}`);
    } else {
      // Bucket all unknown paths together so random 404 scans cannot grow memory.
      rate = limiter.check(`__404__:${clientIp}`);
    }

    if (!rate.allowed) {
      return sendJson(
        res,
        429,
        { error: 'Too many requests.' },
        { 'Retry-After': String(rate.retryAfterSeconds) },
      );
    }

    try {
      if (method === 'POST' && isNonceRoute) {
        const provided = typeof req.headers['x-api-key'] === 'string' ? req.headers['x-api-key'].trim() : '';
        if (!safeEqual(provided, apiClientKey)) {
          return sendJson(res, 401, { error: 'Unauthorized client key.' });
        }
        return sendJson(res, 200, store.issueNonce());
      }

      if (method === 'POST' && isRegisterRoute) {
        const provided = typeof req.headers['x-api-key'] === 'string' ? req.headers['x-api-key'].trim() : '';
        if (!safeEqual(provided, apiClientKey)) {
          return sendJson(res, 401, { error: 'Unauthorized client key.' });
        }
        const raw = await readJsonBody(req);
        const validation = validateRegistrationPayload(raw);
        if (!validation.ok) {
          return sendJson(res, 400, { error: validation.error });
        }
        const result = store.registerDevice(validation.data);
        // Privacy rule: NEVER log raw app_set_id or installation_uuid.
        logger.info?.(
          JSON.stringify({
            event: 'device_register',
            status: result.status,
            is_reinstall: result.is_reinstall,
            identity_source: result.identity_source,
            integrity_status: result.integrity_status,
            app_version: validation.data.appVersion,
          }),
        );
        return sendJson(res, result.is_new_device ? 201 : 200, result);
      }

      if (method === 'GET' && path === '/v1/analytics/summary') {
        if (!safeEqual(extractAdminKey(req), adminDashboardKey)) {
          return sendJson(res, 401, { error: 'Unauthorized admin key.' });
        }
        return sendJson(res, 200, store.getAnalyticsSummary());
      }

      if (method === 'GET' && path === '/v1/analytics/devices') {
        if (!safeEqual(extractAdminKey(req), adminDashboardKey)) {
          return sendJson(res, 401, { error: 'Unauthorized admin key.' });
        }
        const rawLimit = url.searchParams.get('limit');
        return sendJson(res, 200, { devices: store.listAnonymizedDevices({ limit: rawLimit }) });
      }

      return sendJson(res, 404, { error: 'Not found.' });
    } catch (err) {
      const code = err?.statusCode || 500;
      if (code >= 500) {
        logger.error?.(JSON.stringify({ event: 'server_error', path, message: err?.message }));
      }
      const extraHeaders = err?.closeConnection ? { Connection: 'close' } : {};
      return sendJson(
        res,
        code,
        { error: code >= 500 ? 'Internal server error.' : err.message },
        extraHeaders,
      );
    }
  });

  server.headersTimeout = 10_000;
  server.requestTimeout = 15_000;
  server.keepAliveTimeout = 5_000;

  return server;
}

function validateProductionSecret(name, value, minLen = 16) {
  if (!value || value.length < minLen || KNOWN_PLACEHOLDER_SECRETS.has(value)) {
    throw new Error(
      `In production, ${name} must be set to a strong non-placeholder value (at least ${minLen} characters).`,
    );
  }
}

function startFromEnv() {
  const isProd = process.env.NODE_ENV === 'production';
  const pepper = process.env.DEVICE_ID_PEPPER || (isProd ? '' : 'dev-only-pepper-change-me-123456');
  const apiClientKey = process.env.API_CLIENT_KEY || (isProd ? '' : 'dev-client-key');
  const adminDashboardKey = process.env.ADMIN_DASHBOARD_KEY || (isProd ? '' : 'dev-admin-key');
  const port = parsePositiveInt(process.env.PORT, 8080, 'PORT', 65535);
  const rateLimitMax = parsePositiveInt(process.env.RATE_LIMIT_MAX, 60, 'RATE_LIMIT_MAX');
  const adminRateLimitMax = parsePositiveInt(
    process.env.ADMIN_RATE_LIMIT_MAX,
    Math.min(rateLimitMax, 20),
    'ADMIN_RATE_LIMIT_MAX',
  );
  const rateLimitWindowMs = parsePositiveInt(
    process.env.RATE_LIMIT_WINDOW_MS,
    60_000,
    'RATE_LIMIT_WINDOW_MS',
  );
  const trustProxy = parseTrustProxy(process.env.TRUST_PROXY);
  const dbPath = process.env.DB_PATH || './data/analytics.sqlite';

  if (isProd) {
    validateProductionSecret('DEVICE_ID_PEPPER', pepper, 16);
    validateProductionSecret('API_CLIENT_KEY', apiClientKey, 16);
    validateProductionSecret('ADMIN_DASHBOARD_KEY', adminDashboardKey, 16);
  }

  if (dbPath !== ':memory:') {
    mkdirSync(dirname(dbPath), { recursive: true });
  }
  const store = new DeviceAnalyticsStore({ dbPath, pepper });
  const server = createServer({
    store,
    apiClientKey,
    adminDashboardKey,
    rateLimitMax,
    adminRateLimitMax,
    rateLimitWindowMs,
    trustProxy,
  });

  let shuttingDown = false;
  const shutdown = (signal) => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(`Received ${signal}; shutting down gracefully...`);
    const forceTimer = setTimeout(() => {
      console.error('Forced shutdown after timeout.');
      try {
        store.close();
      } catch {
        // Ignore close errors during forced exit.
      }
      process.exit(1);
    }, 10_000);
    forceTimer.unref?.();

    server.close(() => {
      clearTimeout(forceTimer);
      try {
        store.close();
      } catch {
        // Ignore close errors.
      }
      process.exit(0);
    });
    server.closeAllConnections?.();
  };

  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));

  server.listen(port, () => {
    console.log(`Imposter Party Analytics API listening on port ${port} (dashboard at /dashboard)`);
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  startFromEnv();
}
