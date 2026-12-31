import { mkdirSync } from 'node:fs';
import http from 'node:http';
import { dirname } from 'node:path';
import { pathToFileURL } from 'node:url';
import { renderDashboardHtml } from './dashboard.mjs';
import { DeviceAnalyticsStore } from './db.mjs';
import {
  RateLimiter,
  readJsonBody,
  safeEqual,
  validateRegistrationPayload,
} from './security.mjs';

function sendJson(res, statusCode, payload, extraHeaders = {}) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    ...extraHeaders,
  });
  res.end(body);
}

function extractAdminKey(req) {
  const auth = req.headers.authorization;
  if (typeof auth === 'string' && auth.startsWith('Bearer ')) {
    return auth.slice(7).trim();
  }
  return typeof req.headers['x-admin-key'] === 'string' ? req.headers['x-admin-key'].trim() : '';
}

export function createServer({
  store,
  apiClientKey,
  adminDashboardKey,
  rateLimitMax = 60,
  rateLimitWindowMs = 60_000,
  logger = console,
}) {
  const limiter = new RateLimiter({ maxRequests: rateLimitMax, windowMs: rateLimitWindowMs });
  const dashboardHtml = renderDashboardHtml();

  const server = http.createServer(async (req, res) => {
    const method = req.method || 'GET';
    const url = new URL(req.url || '/', 'http://localhost');
    const path = url.pathname;

    if (method === 'GET' && path === '/healthz') {
      return sendJson(res, 200, { status: 'ok' });
    }

    if (method === 'GET' && (path === '/' || path === '/dashboard')) {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'X-Content-Type-Options': 'nosniff',
        'X-Frame-Options': 'DENY',
        'Cache-Control': 'no-store',
      });
      res.end(dashboardHtml);
      return;
    }

    const clientIp = req.socket?.remoteAddress || 'unknown';
    const rateKey = `${path}:${clientIp}`;
    const rate = limiter.check(rateKey);
    if (!rate.allowed) {
      return sendJson(
        res,
        429,
        { error: 'Too many requests.' },
        { 'Retry-After': String(rate.retryAfterSeconds) },
      );
    }

    try {
      if (method === 'POST' && path === '/v1/integrity/nonce') {
        const provided = typeof req.headers['x-api-key'] === 'string' ? req.headers['x-api-key'].trim() : '';
        if (!safeEqual(provided, apiClientKey)) {
          return sendJson(res, 401, { error: 'Unauthorized client key.' });
        }
        return sendJson(res, 200, store.issueNonce());
      }

      if (method === 'POST' && path === '/v1/devices/register') {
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
        const limit = Number(url.searchParams.get('limit') || 50);
        return sendJson(res, 200, { devices: store.listAnonymizedDevices({ limit }) });
      }

      return sendJson(res, 404, { error: 'Not found.' });
    } catch (err) {
      const code = err?.statusCode || 500;
      if (code >= 500) {
        logger.error?.(JSON.stringify({ event: 'server_error', path, message: err?.message }));
      }
      return sendJson(res, code, { error: code >= 500 ? 'Internal server error.' : err.message });
    }
  });

  return server;
}

function startFromEnv() {
  const isProd = process.env.NODE_ENV === 'production';
  const pepper = process.env.DEVICE_ID_PEPPER || (isProd ? '' : 'dev-only-pepper-change-me-123456');
  const apiClientKey = process.env.API_CLIENT_KEY || (isProd ? '' : 'dev-client-key');
  const adminDashboardKey = process.env.ADMIN_DASHBOARD_KEY || (isProd ? '' : 'dev-admin-key');
  const port = Number(process.env.PORT || 8080);
  const dbPath = process.env.DB_PATH || './data/analytics.sqlite';

  if (isProd && (!pepper || !apiClientKey || !adminDashboardKey)) {
    throw new Error(
      'In production, DEVICE_ID_PEPPER, API_CLIENT_KEY, and ADMIN_DASHBOARD_KEY must be set.',
    );
  }

  if (dbPath !== ':memory:') {
    mkdirSync(dirname(dbPath), { recursive: true });
  }
  const store = new DeviceAnalyticsStore({ dbPath, pepper });
  const server = createServer({
    store,
    apiClientKey,
    adminDashboardKey,
    rateLimitMax: Number(process.env.RATE_LIMIT_MAX || 60),
    rateLimitWindowMs: Number(process.env.RATE_LIMIT_WINDOW_MS || 60_000),
  });

  server.listen(port, () => {
    console.log(`Imposter Party Analytics API listening on port ${port} (dashboard at /dashboard)`);
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  startFromEnv();
}
