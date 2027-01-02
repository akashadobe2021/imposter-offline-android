import { randomBytes, randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';
import { hashIdentifier } from './security.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
const SQLITE_SCHEMA_PATH = join(__dirname, '..', 'migrations', '001_init_sqlite.sql');

const ALLOWED_GROUP_COLUMNS = new Set([
  'app_version',
  'device_model',
  'android_version',
  'distribution_channel',
  'identity_source',
  'integrity_status',
]);

function utcDateKey(isoString) {
  return isoString.slice(0, 10);
}

function addDaysUtc(dateKey, deltaDays) {
  const dt = new Date(`${dateKey}T00:00:00.000Z`);
  dt.setUTCDate(dt.getUTCDate() + deltaDays);
  return dt.toISOString().slice(0, 10);
}

/**
 * SQLite-backed privacy-friendly device identity repository.
 *
 * Guarantees:
 * - Raw App Set IDs are NEVER stored or returned; only HMAC-SHA256 hashes.
 * - Strict UNIQUE constraint on `devices.app_set_id_hash`.
 * - Atomic transactions prevent duplicate device creation and nonce replay.
 * - Never merges devices probabilistically by model, Android version, or IP.
 */
export class DeviceAnalyticsStore {
  constructor({ dbPath = ':memory:', pepper }) {
    if (!pepper || typeof pepper !== 'string' || pepper.length < 16) {
      throw new Error('DEVICE_ID_PEPPER must be at least 16 characters.');
    }
    this.pepper = pepper;
    this.db = new DatabaseSync(dbPath);
    this.db.exec('PRAGMA foreign_keys = ON;');
    this.db.exec('PRAGMA busy_timeout = 5000;');
    const schema = readFileSync(SQLITE_SCHEMA_PATH, 'utf8');
    this.db.exec(schema);
    this._nonceIssueCount = 0;
  }

  close() {
    this.db.close();
  }

  pruneExpiredNonces(nowMs = Date.now()) {
    const cutoffIso = new Date(nowMs).toISOString();
    const res = this.db
      .prepare('DELETE FROM nonces WHERE used = 1 OR expires_at < ?')
      .run(cutoffIso);
    return Number(res.changes || 0);
  }

  issueNonce({ ttlMs = 5 * 60_000, nowMs = Date.now() } = {}) {
    this._nonceIssueCount += 1;
    if (this._nonceIssueCount % 64 === 0) {
      this.pruneExpiredNonces(nowMs);
    }
    const nonce = randomBytes(24).toString('base64url');
    const expiresAt = new Date(nowMs + ttlMs).toISOString();
    this.db
      .prepare('INSERT INTO nonces (nonce, expires_at, used) VALUES (?, ?, 0)')
      .run(nonce, expiresAt);
    return { nonce, expires_at: expiresAt };
  }

  consumeNonce(nonce, nowMs = Date.now()) {
    if (!nonce || typeof nonce !== 'string') return false;
    const nowIso = new Date(nowMs).toISOString();
    const res = this.db
      .prepare('UPDATE nonces SET used = 1 WHERE nonce = ? AND used = 0 AND expires_at >= ?')
      .run(nonce, nowIso);
    return Number(res.changes || 0) === 1;
  }

  /**
   * Registers or updates a device + installation atomically.
   * Accepts an optional `nowIso` override strictly for deterministic tests.
   */
  registerDevice(input, { nowIso = new Date().toISOString() } = {}) {
    const normalizedNowIso = new Date(Date.parse(nowIso)).toISOString();
    const today = utcDateKey(normalizedNowIso);
    const appSetIdHash = input.appSetId ? hashIdentifier(this.pepper, input.appSetId) : null;
    const firebaseHash = input.firebaseInstallationId
      ? hashIdentifier(this.pepper, input.firebaseInstallationId)
      : null;

    let inTx = false;
    this.db.exec('BEGIN IMMEDIATE');
    inTx = true;
    try {
      // Play Integrity tokens require server-side verification with Google Play Integrity API
      // credentials before promoting status to `verified_play`. Without server verifier
      // credentials configured, store `unverified` (never trust self-asserted `verified_play`).
      let integrityStatus = input.integrityStatus;
      if (integrityStatus === 'verified_play') {
        integrityStatus = 'unverified';
      } else if (integrityStatus === 'token_acquired') {
        if (input.integrityNonce) {
          const validNonce = this.consumeNonce(input.integrityNonce, Date.parse(normalizedNowIso));
          integrityStatus = validNonce ? 'unverified' : 'failed';
        } else {
          integrityStatus = 'unverified';
        }
      }

      const existingInstall = this.db
        .prepare('SELECT * FROM installations WHERE installation_uuid = ?')
        .get(input.installationUuid);

      const installDevice = existingInstall
        ? this.db
            .prepare('SELECT * FROM devices WHERE device_record_id = ?')
            .get(existingInstall.device_record_id)
        : null;

      let device = appSetIdHash
        ? this.db
            .prepare('SELECT * FROM devices WHERE app_set_id_hash = ?')
            .get(appSetIdHash)
        : null;

      let status = 'existing';
      let isNewDevice = false;
      let isReinstall = false;
      let identityResetRecorded = false;
      let upgradedFromInstallOnly = false;
      let inferredResetPreviousId = null;

      // Case 1: Existing installation previously ran without Play services (installation_only),
      // and now a valid App Set ID is available. Keep original row in `device` so event checks
      // (`app_update`, `returning`) compare against prior values before a single UPDATE.
      if (existingInstall && !device && appSetIdHash && installDevice) {
        if (installDevice.app_set_id_hash === null) {
          device = installDevice;
          upgradedFromInstallOnly = true;
        } else {
          // Same installation_uuid presented a brand-new App Set ID (unflagged reset).
          // Never silently merge; create a new device record and link previous id transparently.
          inferredResetPreviousId = installDevice.device_record_id;
        }
      }

      // Case 2: No App Set ID match, no upgrade — look up by existing installation_uuid
      // (used for installation_only devices and transient Play services unavailability).
      if (!device && existingInstall && !appSetIdHash) {
        device = installDevice;
      }

      if (device) {
        const versionChanged = device.app_version !== input.appVersion;
        const firstDay = utcDateKey(device.first_seen);
        const alreadySeenEarlierDay = firstDay < today && utcDateKey(device.last_seen) < today;
        const nextScope = appSetIdHash ? input.appSetIdScope : device.app_set_id_scope;
        const nextIdentitySource = upgradedFromInstallOnly ? 'app_set_id' : device.identity_source;

        if (upgradedFromInstallOnly) {
          this.db
            .prepare(
              `UPDATE devices
               SET app_set_id_hash = ?,
                   app_set_id_scope = ?,
                   identity_source = 'app_set_id',
                   last_seen = ?,
                   app_version = ?,
                   device_model = ?,
                   android_version = ?,
                   integrity_status = ?,
                   distribution_channel = ?,
                   firebase_installation_id_hash = COALESCE(?, firebase_installation_id_hash)
               WHERE device_record_id = ?`,
            )
            .run(
              appSetIdHash,
              input.appSetIdScope,
              normalizedNowIso,
              input.appVersion,
              input.deviceModel,
              input.androidVersion,
              integrityStatus,
              input.distributionChannel,
              firebaseHash,
              device.device_record_id,
            );
          this._recordEvent(device.device_record_id, 'upgraded_to_app_set_id', normalizedNowIso, input.appVersion);
        } else {
          this.db
            .prepare(
              `UPDATE devices
               SET last_seen = ?,
                   app_version = ?,
                   device_model = ?,
                   android_version = ?,
                   app_set_id_scope = ?,
                   integrity_status = ?,
                   distribution_channel = ?,
                   firebase_installation_id_hash = COALESCE(?, firebase_installation_id_hash)
               WHERE device_record_id = ?`,
            )
            .run(
              normalizedNowIso,
              input.appVersion,
              input.deviceModel,
              input.androidVersion,
              nextScope,
              integrityStatus,
              input.distributionChannel,
              firebaseHash,
              device.device_record_id,
            );
        }

        device = {
          ...device,
          identity_source: nextIdentitySource,
          integrity_status: integrityStatus,
          app_set_id_scope: nextScope,
        };

        if (versionChanged) {
          this._recordEvent(device.device_record_id, 'app_update', normalizedNowIso, input.appVersion);
        }
        if (alreadySeenEarlierDay) {
          this._recordEvent(device.device_record_id, 'returning', normalizedNowIso, input.appVersion);
        }
      } else {
        // Case 3: New unique device record (either brand-new device or transparent App Set ID reset).
        // We NEVER silently merge based on model, Android version, or IP address.
        isNewDevice = true;
        status = 'created';
        const newDeviceId = randomUUID();
        const previousDeviceRecordId = input.previousDeviceRecordId || inferredResetPreviousId;
        const isReset = Boolean(
          (input.appSetIdResetDetected && input.previousDeviceRecordId) ||
            inferredResetPreviousId,
        );
        if (isReset) {
          identityResetRecorded = true;
        }
        this.db
          .prepare(
            `INSERT INTO devices (
              device_record_id,
              app_set_id_hash,
              app_set_id_scope,
              identity_source,
              firebase_installation_id_hash,
              first_seen,
              last_seen,
              platform,
              app_version,
              device_model,
              android_version,
              integrity_status,
              distribution_channel,
              reset_count,
              previous_device_record_id
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          )
          .run(
            newDeviceId,
            appSetIdHash,
            appSetIdHash ? input.appSetIdScope : 'unavailable',
            appSetIdHash ? 'app_set_id' : 'installation_only',
            firebaseHash,
            normalizedNowIso,
            normalizedNowIso,
            input.platform,
            input.appVersion,
            input.deviceModel,
            input.androidVersion,
            integrityStatus,
            input.distributionChannel,
            isReset ? 1 : 0,
            previousDeviceRecordId,
          );
        device = this.db
          .prepare('SELECT * FROM devices WHERE device_record_id = ?')
          .get(newDeviceId);
        this._recordEvent(newDeviceId, 'new_device', normalizedNowIso, input.appVersion);
        if (isReset) {
          this._recordEvent(newDeviceId, 'app_set_id_reset', normalizedNowIso, input.appVersion);
        }
      }

      // Upsert installation record linked to device_record_id.
      if (existingInstall) {
        this.db
          .prepare(
            `UPDATE installations
             SET device_record_id = ?,
                 last_seen = ?,
                 app_version = ?,
                 distribution_channel = ?
             WHERE installation_uuid = ?`,
          )
          .run(
            device.device_record_id,
            normalizedNowIso,
            input.appVersion,
            input.distributionChannel,
            input.installationUuid,
          );
      } else {
        const priorInstalls = this.db
          .prepare('SELECT COUNT(*) AS cnt FROM installations WHERE device_record_id = ?')
          .get(device.device_record_id).cnt;
        isReinstall = !isNewDevice && priorInstalls > 0;
        this.db
          .prepare(
            `INSERT INTO installations (
              installation_uuid,
              device_record_id,
              first_seen,
              last_seen,
              app_version,
              distribution_channel,
              is_reinstall
            ) VALUES (?, ?, ?, ?, ?, ?, ?)`,
          )
          .run(
            input.installationUuid,
            device.device_record_id,
            normalizedNowIso,
            normalizedNowIso,
            input.appVersion,
            input.distributionChannel,
            isReinstall ? 1 : 0,
          );
        if (isReinstall) {
          const eventType =
            input.previousDeviceRecordId &&
            input.previousDeviceRecordId === device.device_record_id
              ? 'data_cleared_recovered'
              : 'reinstall';
          this._recordEvent(device.device_record_id, eventType, normalizedNowIso, input.appVersion);
        }
      }

      // Upsert daily active bucket (keyed by device_record_id, NOT installation_uuid).
      this.db
        .prepare(
          `INSERT INTO device_activity_daily (
            activity_date, device_record_id, app_version, first_event_at, last_event_at
          ) VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(activity_date, device_record_id)
          DO UPDATE SET last_event_at = excluded.last_event_at, app_version = excluded.app_version`,
        )
        .run(today, device.device_record_id, input.appVersion, normalizedNowIso, normalizedNowIso);

      const totalInstallationsForDevice = this.db
        .prepare('SELECT COUNT(*) AS cnt FROM installations WHERE device_record_id = ?')
        .get(device.device_record_id).cnt;

      this.db.exec('COMMIT');
      inTx = false;

      return {
        device_record_id: device.device_record_id,
        status,
        is_new_device: isNewDevice,
        is_reinstall: isReinstall,
        identity_source: device.identity_source,
        integrity_status: device.integrity_status,
        identity_reset_recorded: identityResetRecorded,
        total_installations_for_device: totalInstallationsForDevice,
      };
    } catch (err) {
      if (inTx) {
        try {
          this.db.exec('ROLLBACK');
        } catch {
          // Ignore rollback errors if SQLite already aborted the transaction.
        }
      }
      throw err;
    }
  }

  _recordEvent(deviceRecordId, eventType, createdAt, appVersion) {
    this.db
      .prepare(
        `INSERT INTO identity_events (event_id, device_record_id, event_type, created_at, app_version)
         VALUES (?, ?, ?, ?, ?)`,
      )
      .run(randomUUID(), deviceRecordId, eventType, createdAt, appVersion);
  }

  /**
   * Computes privacy-safe analytics strictly using `device_record_id` for unique
   * device counts. Uses indexed ISO range queries and bounds windows to `<= today`.
   * Never exposes raw App Set IDs, hashes, or installation UUIDs.
   */
  getAnalyticsSummary({ nowIso = new Date().toISOString() } = {}) {
    const normalizedNowIso = new Date(Date.parse(nowIso)).toISOString();
    const today = utcDateKey(normalizedNowIso);
    const tomorrow = addDaysUtc(today, 1);
    const d7 = addDaysUtc(today, -6);
    const d30 = addDaysUtc(today, -29);
    const d14 = addDaysUtc(today, -13);

    const todayStart = `${today}T00:00:00.000Z`;
    const tomorrowStart = `${tomorrow}T00:00:00.000Z`;
    const d7Start = `${d7}T00:00:00.000Z`;
    const d30Start = `${d30}T00:00:00.000Z`;
    const d14Start = `${d14}T00:00:00.000Z`;

    const totalUniqueDevices = this.db
      .prepare('SELECT COUNT(DISTINCT device_record_id) AS cnt FROM devices')
      .get().cnt;

    const newToday = this.db
      .prepare('SELECT COUNT(*) AS cnt FROM devices WHERE first_seen >= ? AND first_seen < ?')
      .get(todayStart, tomorrowStart).cnt;
    const new7d = this.db
      .prepare('SELECT COUNT(*) AS cnt FROM devices WHERE first_seen >= ? AND first_seen < ?')
      .get(d7Start, tomorrowStart).cnt;
    const new30d = this.db
      .prepare('SELECT COUNT(*) AS cnt FROM devices WHERE first_seen >= ? AND first_seen < ?')
      .get(d30Start, tomorrowStart).cnt;

    const dad = this.db
      .prepare('SELECT COUNT(DISTINCT device_record_id) AS cnt FROM device_activity_daily WHERE activity_date = ?')
      .get(today).cnt;
    const wad = this.db
      .prepare(
        'SELECT COUNT(DISTINCT device_record_id) AS cnt FROM device_activity_daily WHERE activity_date >= ? AND activity_date <= ?',
      )
      .get(d7, today).cnt;
    const mad = this.db
      .prepare(
        'SELECT COUNT(DISTINCT device_record_id) AS cnt FROM device_activity_daily WHERE activity_date >= ? AND activity_date <= ?',
      )
      .get(d30, today).cnt;

    const totalInstallations = this.db
      .prepare('SELECT COUNT(*) AS cnt FROM installations')
      .get().cnt;
    const reinstallations = this.db
      .prepare('SELECT COUNT(*) AS cnt FROM installations WHERE is_reinstall = 1')
      .get().cnt;

    const returningDevices = this.db
      .prepare(
        `SELECT COUNT(*) AS cnt FROM (
           SELECT device_record_id
           FROM device_activity_daily
           GROUP BY device_record_id
           HAVING COUNT(DISTINCT activity_date) >= 2
         )`,
      )
      .get().cnt;

    const identifierResets = this.db
      .prepare("SELECT COUNT(*) AS cnt FROM identity_events WHERE event_type = 'app_set_id_reset'")
      .get().cnt;

    const dataClearRecoveries = this.db
      .prepare("SELECT COUNT(*) AS cnt FROM identity_events WHERE event_type = 'data_cleared_recovered'")
      .get().cnt;

    const groupBy = (column) => {
      if (!ALLOWED_GROUP_COLUMNS.has(column)) {
        throw new Error(`Disallowed groupBy column: ${column}`);
      }
      return this.db
        .prepare(
          `SELECT ${column} AS label, COUNT(DISTINCT device_record_id) AS devices
           FROM devices
           GROUP BY ${column}
           ORDER BY devices DESC, label ASC
           LIMIT 25`,
        )
        .all();
    };

    // Build continuous 14-day series for chart rendering.
    const activeByDay = new Map(
      this.db
        .prepare(
          `SELECT activity_date AS date, COUNT(DISTINCT device_record_id) AS active_devices
           FROM device_activity_daily
           WHERE activity_date >= ? AND activity_date <= ?
           GROUP BY activity_date`,
        )
        .all(d14, today)
        .map((r) => [r.date, r.active_devices]),
    );
    const newByDay = new Map(
      this.db
        .prepare(
          `SELECT substr(first_seen, 1, 10) AS date, COUNT(*) AS new_devices
           FROM devices
           WHERE first_seen >= ? AND first_seen < ?
           GROUP BY substr(first_seen, 1, 10)`,
        )
        .all(d14Start, tomorrowStart)
        .map((r) => [r.date, r.new_devices]),
    );
    const dailySeries = [];
    for (let i = -13; i <= 0; i++) {
      const date = addDaysUtc(today, i);
      dailySeries.push({
        date,
        active_devices: activeByDay.get(date) || 0,
        new_devices: newByDay.get(date) || 0,
      });
    }

    return {
      generated_at: normalizedNowIso,
      totals: {
        total_unique_devices: totalUniqueDevices,
        new_unique_devices_today: newToday,
        new_unique_devices_7d: new7d,
        new_unique_devices_30d: new30d,
        daily_active_devices: dad,
        weekly_active_devices: wad,
        monthly_active_devices: mad,
        total_installations: totalInstallations,
        reinstallations,
        returning_devices: returningDevices,
        identifier_resets: identifierResets,
        data_clear_recoveries: dataClearRecoveries,
      },
      distributions: {
        app_versions: groupBy('app_version'),
        device_models: groupBy('device_model'),
        android_versions: groupBy('android_version'),
        distribution_channels: groupBy('distribution_channel'),
        identity_sources: groupBy('identity_source'),
        integrity_statuses: groupBy('integrity_status'),
      },
      daily_series: dailySeries,
      privacy_note:
        'Counts represent unique recognized devices via App Set ID (HMAC-hashed server-side). Raw identifiers and hashes are never exposed. App Set ID may reset after factory resets, 13 months of inactivity, Play services resets, or uninstalls with no same-developer apps remaining.',
    };
  }

  /**
   * Returns anonymized device cohort rows (NO raw App Set ID, NO hash, NO installation UUID).
   */
  listAnonymizedDevices({ limit = 50 } = {}) {
    const hasExplicitLimit = limit !== undefined && limit !== null && String(limit).trim() !== '';
    const parsed = Number(limit);
    const safeLimit = hasExplicitLimit && Number.isFinite(parsed)
      ? Math.min(Math.max(Math.trunc(parsed), 1), 200)
      : 50;
    return this.db
      .prepare(
        `SELECT
           d.device_record_id,
           d.platform,
           d.app_version,
           d.device_model,
           d.android_version,
           d.distribution_channel,
           d.identity_source,
           d.app_set_id_scope,
           d.integrity_status,
           d.first_seen,
           d.last_seen,
           d.reset_count,
           (SELECT COUNT(*) FROM installations i WHERE i.device_record_id = d.device_record_id) AS installation_count
         FROM devices d
         ORDER BY d.last_seen DESC
         LIMIT ?`,
      )
      .all(safeLimit);
  }
}
