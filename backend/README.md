# Imposter Party — Device Identity & Analytics Backend

Privacy-friendly, zero-dependency (Node.js 22+) backend API and analytics dashboard that counts **unique recognized physical Android devices** without requiring user accounts, logins, or restricted hardware identifiers.

## Quick Start (Local)

```bash
cd backend
npm test
npm start
# Dashboard: http://localhost:8080/dashboard (default dev key: dev-admin-key)
```

## Endpoints

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| `GET` | `/healthz` | Public | Health check |
| `POST` | `/v1/integrity/nonce` | `X-API-Key` | Issues short-lived nonce for Play Integrity API |
| `POST` | `/v1/devices/register` | `X-API-Key` | Registers/updates device & installation atomically |
| `GET` | `/v1/analytics/summary` | `Authorization: Bearer <ADMIN_DASHBOARD_KEY>` | Aggregated KPIs (DAD/WAD/MAD, versions, models, reinstalls) |
| `GET` | `/v1/analytics/devices` | `Authorization: Bearer <ADMIN_DASHBOARD_KEY>` | Anonymized cohort rows (never exposes raw IDs or hashes) |
| `GET` | `/dashboard` | Admin key entered in UI | Privacy-safe analytics web dashboard |

## Building Android APK With Analytics Enabled

```bash
flutter build apk --release \
  --dart-define=ANALYTICS_API_BASE_URL=https://your-analytics-host.example.com \
  --dart-define=ANALYTICS_API_KEY=your-client-api-key \
  --dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=1234567890
```

Without `--dart-define=ANALYTICS_API_BASE_URL`, the app runs cleanly in **local-only** mode with zero network errors.

## Google Play vs Direct APK Distribution

| Capability | Google Play Install | Direct APK (GitHub Releases) |
| --- | --- | --- |
| App Set ID | Usually `SCOPE_DEVELOPER` (shared across your Play apps) | Usually `SCOPE_APP` (still works on devices with Play services) |
| Reinstall dedup | Survives reinstall while any same-developer app remains | May reset on uninstall if no other same-developer app exists |
| Play Integrity API | Supported when `PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER` is set | Gracefully marked `unavailable_direct_apk` |
| Data clearing | App Set ID survives app data clearing | App Set ID survives app data clearing (with Play services) |
| No Play services | Falls back to `installation_uuid` (`installation_only`) | Falls back to `installation_uuid` (`installation_only`) |

## Known Limitations (Privacy-by-Design)

- **No permanent guarantee:** Android intentionally prevents permanent physical-device fingerprinting.
- **Factory reset:** Resets App Set ID and wipes DataStore; treated transparently as a new recognized device.
- **App Set ID resets:** Occur after 13 months of inactivity, clearing Google Play services data, or uninstalling the last app in the developer scope.
- **No silent merging:** Backend never merges devices by model, Android version, IP, or location.
- **Play Integrity server verification:** Tokens submitted as `token_acquired` remain `unverified` until you attach Google Play Integrity server-side decoding credentials.

## Environment Variables

See `.env.example`. In production (`NODE_ENV=production`), `DEVICE_ID_PEPPER`, `API_CLIENT_KEY`, and `ADMIN_DASHBOARD_KEY` must all be non-placeholder secrets of at least 16 characters (32+ bytes recommended for `DEVICE_ID_PEPPER`).

- `TRUST_PROXY`: set to `true` (or proxy hop count) **only** behind a trusted reverse proxy (e.g., Cloud Run, Fly.io, nginx) that appends client IP to `X-Forwarded-For`.
- `RATE_LIMIT_MAX` / `ADMIN_RATE_LIMIT_MAX` / `RATE_LIMIT_WINDOW_MS`: sliding-window limits (admin routes share a stricter bucket defaulting to `min(RATE_LIMIT_MAX, 20)`).

## Database Schemas

- SQLite (active runtime, Node.js `>=22.13.0` via `node:sqlite`): `migrations/001_init_sqlite.sql`
- PostgreSQL (reference DDL only — `src/db.mjs` currently targets SQLite): `migrations/001_init_postgres.sql`
