-- Imposter Party - Accountless Unique Device Identification & Analytics
-- SQLite schema (local/single-node runtime via Node 22 node:sqlite)

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS devices (
  device_record_id TEXT PRIMARY KEY,
  -- HMAC-SHA256(pepper, normalized_app_set_id). NULL only for installation_only fallback.
  -- SQLite UNIQUE allows multiple NULLs so unrelated devices without App Set ID never collide.
  app_set_id_hash TEXT UNIQUE,
  app_set_id_scope TEXT NOT NULL DEFAULT 'unavailable'
    CHECK (app_set_id_scope IN ('developer', 'app', 'unavailable')),
  identity_source TEXT NOT NULL DEFAULT 'app_set_id'
    CHECK (identity_source IN ('app_set_id', 'installation_only')),
  firebase_installation_id_hash TEXT,
  first_seen TEXT NOT NULL,
  last_seen TEXT NOT NULL,
  platform TEXT NOT NULL CHECK (platform IN ('android')),
  app_version TEXT NOT NULL,
  device_model TEXT NOT NULL,
  android_version TEXT NOT NULL,
  integrity_status TEXT NOT NULL DEFAULT 'not_configured'
    CHECK (integrity_status IN ('verified_play', 'token_acquired', 'unverified', 'unavailable_direct_apk', 'not_configured', 'unavailable', 'failed')),
  distribution_channel TEXT NOT NULL DEFAULT 'unknown'
    CHECK (distribution_channel IN ('google_play', 'direct_apk', 'other_store', 'unknown')),
  reset_count INTEGER NOT NULL DEFAULT 0,
  previous_device_record_id TEXT
);

CREATE TABLE IF NOT EXISTS installations (
  installation_uuid TEXT PRIMARY KEY,
  device_record_id TEXT NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
  first_seen TEXT NOT NULL,
  last_seen TEXT NOT NULL,
  app_version TEXT NOT NULL,
  distribution_channel TEXT NOT NULL DEFAULT 'unknown'
    CHECK (distribution_channel IN ('google_play', 'direct_apk', 'other_store', 'unknown')),
  is_reinstall INTEGER NOT NULL DEFAULT 0 CHECK (is_reinstall IN (0, 1))
);

CREATE TABLE IF NOT EXISTS device_activity_daily (
  activity_date TEXT NOT NULL, -- YYYY-MM-DD UTC
  device_record_id TEXT NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
  app_version TEXT NOT NULL,
  first_event_at TEXT NOT NULL,
  last_event_at TEXT NOT NULL,
  PRIMARY KEY (activity_date, device_record_id)
);

CREATE TABLE IF NOT EXISTS identity_events (
  event_id TEXT PRIMARY KEY,
  device_record_id TEXT NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
  event_type TEXT NOT NULL CHECK (
    event_type IN (
      'new_device',
      'app_update',
      'reinstall',
      'returning',
      'app_set_id_reset',
      'data_cleared_recovered',
      'upgraded_to_app_set_id'
    )
  ),
  created_at TEXT NOT NULL,
  app_version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS nonces (
  nonce TEXT PRIMARY KEY,
  expires_at TEXT NOT NULL,
  used INTEGER NOT NULL DEFAULT 0 CHECK (used IN (0, 1))
);

CREATE INDEX IF NOT EXISTS idx_devices_last_seen ON devices(last_seen);
CREATE INDEX IF NOT EXISTS idx_devices_first_seen ON devices(first_seen);
CREATE INDEX IF NOT EXISTS idx_devices_app_version ON devices(app_version);
CREATE INDEX IF NOT EXISTS idx_installations_device_id ON installations(device_record_id);
CREATE INDEX IF NOT EXISTS idx_activity_daily_date ON device_activity_daily(activity_date);
CREATE INDEX IF NOT EXISTS idx_identity_events_type ON identity_events(event_type);
CREATE INDEX IF NOT EXISTS idx_identity_events_device_created ON identity_events(device_record_id, created_at);
CREATE INDEX IF NOT EXISTS idx_nonces_expires_at ON nonces(expires_at);
