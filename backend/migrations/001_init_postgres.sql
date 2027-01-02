-- Imposter Party - Accountless Unique Device Identification & Analytics
-- Reference PostgreSQL schema (Cloud SQL / Supabase / Neon / self-hosted).
-- Note: src/db.mjs currently implements the SQLite runtime (node:sqlite).

CREATE TABLE IF NOT EXISTS devices (
  device_record_id UUID PRIMARY KEY,
  -- HMAC-SHA256(pepper, normalized_app_set_id) stored as lowercase hex.
  -- NULL only when Google Play services / App Set ID is unavailable.
  app_set_id_hash CHAR(64),
  app_set_id_scope TEXT NOT NULL DEFAULT 'unavailable'
    CHECK (app_set_id_scope IN ('developer', 'app', 'unavailable')),
  identity_source TEXT NOT NULL DEFAULT 'app_set_id'
    CHECK (identity_source IN ('app_set_id', 'installation_only')),
  firebase_installation_id_hash CHAR(64),
  first_seen TIMESTAMPTZ NOT NULL,
  last_seen TIMESTAMPTZ NOT NULL,
  platform TEXT NOT NULL CHECK (platform IN ('android')),
  app_version VARCHAR(64) NOT NULL,
  device_model VARCHAR(64) NOT NULL,
  android_version VARCHAR(64) NOT NULL,
  integrity_status TEXT NOT NULL DEFAULT 'not_configured'
    CHECK (integrity_status IN ('verified_play', 'token_acquired', 'unverified', 'unavailable_direct_apk', 'not_configured', 'unavailable', 'failed')),
  distribution_channel TEXT NOT NULL DEFAULT 'unknown'
    CHECK (distribution_channel IN ('google_play', 'direct_apk', 'other_store', 'unknown')),
  reset_count INTEGER NOT NULL DEFAULT 0,
  previous_device_record_id UUID
);

-- Enforce strict uniqueness on normalized, HMAC-hashed App Set IDs.
CREATE UNIQUE INDEX IF NOT EXISTS uq_devices_app_set_id_hash
  ON devices(app_set_id_hash)
  WHERE app_set_id_hash IS NOT NULL;

CREATE TABLE IF NOT EXISTS installations (
  installation_uuid UUID PRIMARY KEY,
  device_record_id UUID NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
  first_seen TIMESTAMPTZ NOT NULL,
  last_seen TIMESTAMPTZ NOT NULL,
  app_version VARCHAR(64) NOT NULL,
  distribution_channel TEXT NOT NULL DEFAULT 'unknown'
    CHECK (distribution_channel IN ('google_play', 'direct_apk', 'other_store', 'unknown')),
  is_reinstall BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS device_activity_daily (
  activity_date DATE NOT NULL,
  device_record_id UUID NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
  app_version VARCHAR(64) NOT NULL,
  first_event_at TIMESTAMPTZ NOT NULL,
  last_event_at TIMESTAMPTZ NOT NULL,
  PRIMARY KEY (activity_date, device_record_id)
);

CREATE TABLE IF NOT EXISTS identity_events (
  event_id UUID PRIMARY KEY,
  device_record_id UUID NOT NULL REFERENCES devices(device_record_id) ON DELETE CASCADE,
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
  created_at TIMESTAMPTZ NOT NULL,
  app_version VARCHAR(64) NOT NULL
);

CREATE TABLE IF NOT EXISTS nonces (
  nonce VARCHAR(128) PRIMARY KEY,
  expires_at TIMESTAMPTZ NOT NULL,
  used BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE INDEX IF NOT EXISTS idx_devices_last_seen ON devices(last_seen);
CREATE INDEX IF NOT EXISTS idx_devices_first_seen ON devices(first_seen);
CREATE INDEX IF NOT EXISTS idx_devices_app_version ON devices(app_version);
CREATE INDEX IF NOT EXISTS idx_installations_device_id ON installations(device_record_id);
CREATE INDEX IF NOT EXISTS idx_activity_daily_date ON device_activity_daily(activity_date);
CREATE INDEX IF NOT EXISTS idx_identity_events_type ON identity_events(event_type);
CREATE INDEX IF NOT EXISTS idx_identity_events_device_created ON identity_events(device_record_id, created_at);
CREATE INDEX IF NOT EXISTS idx_nonces_expires_at ON nonces(expires_at);
