package com.example.imposter_offline.identity

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.emptyPreferences
import androidx.datastore.preferences.core.intPreferencesKey
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.first
import java.util.UUID

// Excluded from Android backup/restore so reinstalls generate a fresh installation_uuid.
private val Context.installationDataStore: DataStore<Preferences> by preferencesDataStore(
    name = "installation_identity",
    corruptionHandler = ReplaceFileCorruptionHandler { emptyPreferences() },
)

// Backup-eligible store containing only opaque metadata (no raw App Set ID) to
// transparently report reinstall recovery or identifier resets.
private val Context.deviceHintDataStore: DataStore<Preferences> by preferencesDataStore(
    name = "device_identity_hint",
    corruptionHandler = ReplaceFileCorruptionHandler { emptyPreferences() },
)

data class StoredIdentityState(
    val installationUuid: String,
    val installationCreatedAtMs: Long,
    val deviceRecordId: String?,
    val previousDeviceRecordId: String?,
    val lastAppSetIdDigest: String?,
    val lastSyncedAppVersion: String?,
    val lastSyncEpochMs: Long,
    val pendingSync: Boolean,
    val failedAttempts: Int,
    val nextRetryEpochMs: Long,
    val lastSyncStatus: String,
)

/**
 * Manages installation-level identity and sync state using Jetpack DataStore.
 * Never persists raw App Set IDs in plaintext (only a client-side SHA-256 digest
 * strictly for local reset detection).
 */
class InstallationIdentityStore(private val context: Context) {
    private object InstallKeys {
        val INSTALLATION_UUID = stringPreferencesKey("installation_uuid")
        val CREATED_AT_MS = longPreferencesKey("installation_created_at_ms")
        val DEVICE_RECORD_ID = stringPreferencesKey("device_record_id")
        val LAST_APP_SET_DIGEST = stringPreferencesKey("last_app_set_id_digest")
        val LAST_SYNCED_VERSION = stringPreferencesKey("last_synced_app_version")
        val LAST_SYNC_EPOCH_MS = longPreferencesKey("last_sync_epoch_ms")
        val PENDING_SYNC = booleanPreferencesKey("pending_sync")
        val FAILED_ATTEMPTS = intPreferencesKey("failed_attempts")
        val NEXT_RETRY_EPOCH_MS = longPreferencesKey("next_retry_epoch_ms")
        val LAST_SYNC_STATUS = stringPreferencesKey("last_sync_status")
    }

    private object HintKeys {
        val HINT_DEVICE_RECORD_ID = stringPreferencesKey("hint_device_record_id")
        val HINT_APP_SET_DIGEST = stringPreferencesKey("hint_app_set_id_digest")
    }

    suspend fun loadOrCreate(): StoredIdentityState {
        var generated = false
        val now = System.currentTimeMillis()
        var installPrefs = context.installationDataStore.data.first()
        if (installPrefs[InstallKeys.INSTALLATION_UUID].isNullOrBlank()) {
            installPrefs = context.installationDataStore.edit { prefs ->
                if (prefs[InstallKeys.INSTALLATION_UUID].isNullOrBlank()) {
                    prefs[InstallKeys.INSTALLATION_UUID] = UUID.randomUUID().toString()
                    prefs[InstallKeys.CREATED_AT_MS] = now
                    prefs[InstallKeys.PENDING_SYNC] = true
                    prefs[InstallKeys.LAST_SYNC_STATUS] = "pending"
                    generated = true
                }
            }
        }
        val hintPrefs = context.deviceHintDataStore.data.first()
        val localRecordId = installPrefs[InstallKeys.DEVICE_RECORD_ID]
        val hintRecordId = hintPrefs[HintKeys.HINT_DEVICE_RECORD_ID]

        // Prefer the local digest; fall back to backup hint digest when data was cleared.
        val lastDigest = installPrefs[InstallKeys.LAST_APP_SET_DIGEST]
            ?: hintPrefs[HintKeys.HINT_APP_SET_DIGEST]

        return StoredIdentityState(
            installationUuid = installPrefs[InstallKeys.INSTALLATION_UUID]
                ?.takeIf { it.isNotBlank() }
                ?: UUID.randomUUID().toString(),
            installationCreatedAtMs = installPrefs[InstallKeys.CREATED_AT_MS] ?: now,
            deviceRecordId = localRecordId,
            previousDeviceRecordId = if (generated && !hintRecordId.isNullOrBlank()) {
                hintRecordId
            } else {
                localRecordId ?: hintRecordId
            },
            lastAppSetIdDigest = lastDigest,
            lastSyncedAppVersion = installPrefs[InstallKeys.LAST_SYNCED_VERSION],
            lastSyncEpochMs = installPrefs[InstallKeys.LAST_SYNC_EPOCH_MS] ?: 0L,
            pendingSync = installPrefs[InstallKeys.PENDING_SYNC] ?: true,
            failedAttempts = installPrefs[InstallKeys.FAILED_ATTEMPTS] ?: 0,
            nextRetryEpochMs = installPrefs[InstallKeys.NEXT_RETRY_EPOCH_MS] ?: 0L,
            lastSyncStatus = installPrefs[InstallKeys.LAST_SYNC_STATUS] ?: "pending",
        )
    }

    suspend fun saveSyncSuccess(
        deviceRecordId: String,
        appSetIdDigest: String?,
        appVersion: String,
        syncedAtMs: Long,
        status: String,
    ) {
        val cleanRecordId = deviceRecordId.trim()
        context.installationDataStore.edit { prefs ->
            if (cleanRecordId.isNotEmpty()) {
                prefs[InstallKeys.DEVICE_RECORD_ID] = cleanRecordId
            }
            if (!appSetIdDigest.isNullOrBlank()) {
                prefs[InstallKeys.LAST_APP_SET_DIGEST] = appSetIdDigest
            }
            prefs[InstallKeys.LAST_SYNCED_VERSION] = appVersion
            prefs[InstallKeys.LAST_SYNC_EPOCH_MS] = syncedAtMs
            prefs[InstallKeys.PENDING_SYNC] = false
            prefs[InstallKeys.FAILED_ATTEMPTS] = 0
            prefs[InstallKeys.NEXT_RETRY_EPOCH_MS] = 0L
            prefs[InstallKeys.LAST_SYNC_STATUS] = status
        }
        if (cleanRecordId.isNotEmpty() || !appSetIdDigest.isNullOrBlank()) {
            context.deviceHintDataStore.edit { prefs ->
                if (cleanRecordId.isNotEmpty()) {
                    prefs[HintKeys.HINT_DEVICE_RECORD_ID] = cleanRecordId
                }
                if (!appSetIdDigest.isNullOrBlank()) {
                    prefs[HintKeys.HINT_APP_SET_DIGEST] = appSetIdDigest
                }
            }
        }
    }

    suspend fun markSyncPending(
        @Suppress("UNUSED_PARAMETER") appSetIdDigest: String?,
        failedAttempts: Int,
        nextRetryEpochMs: Long,
        status: String,
    ) {
        // Do not overwrite LAST_APP_SET_DIGEST here so appSetIdResetDetected stays true
        // across offline launches until saveSyncSuccess() confirms the server saw the reset.
        context.installationDataStore.edit { prefs ->
            prefs[InstallKeys.PENDING_SYNC] = true
            prefs[InstallKeys.FAILED_ATTEMPTS] = failedAttempts
            prefs[InstallKeys.NEXT_RETRY_EPOCH_MS] = nextRetryEpochMs
            prefs[InstallKeys.LAST_SYNC_STATUS] = status
        }
    }
}
