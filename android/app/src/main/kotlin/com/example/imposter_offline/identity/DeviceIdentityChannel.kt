package com.example.imposter_offline.identity

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Exposes accountless device & installation identity primitives to Flutter via
 * MethodChannel("imposter/device_identity").
 */
class DeviceIdentityChannel(
    context: Context,
    messenger: BinaryMessenger,
) {
    private val channelName = "imposter/device_identity"
    private val store = InstallationIdentityStore(context.applicationContext)
    private val provider = DeviceIdentityProvider(context.applicationContext)
    private val integrity = IntegritySignalProvider(context.applicationContext)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val methodChannel = MethodChannel(messenger, channelName)

    init {
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getSnapshot" -> scope.launch {
                    try {
                        val stored = store.loadOrCreate()
                        val appSet = provider.fetchAppSetId()
                        val currentDigest = appSet.id?.let { provider.sha256Hex(it) }
                        val resetDetected = currentDigest != null &&
                            !stored.lastAppSetIdDigest.isNullOrBlank() &&
                            currentDigest != stored.lastAppSetIdDigest

                        val payload = mapOf(
                            "appSetId" to appSet.id,
                            "appSetIdScope" to appSet.scope,
                            "appSetIdDigest" to currentDigest,
                            "appSetError" to appSet.error,
                            "installationUuid" to stored.installationUuid,
                            "installationCreatedAtMs" to stored.installationCreatedAtMs,
                            "deviceRecordId" to stored.deviceRecordId,
                            "previousDeviceRecordId" to stored.previousDeviceRecordId,
                            "lastSyncedAppVersion" to stored.lastSyncedAppVersion,
                            "lastSyncEpochMs" to stored.lastSyncEpochMs,
                            "pendingSync" to stored.pendingSync,
                            "failedAttempts" to stored.failedAttempts,
                            "nextRetryEpochMs" to stored.nextRetryEpochMs,
                            "lastSyncStatus" to stored.lastSyncStatus,
                            "appSetIdResetDetected" to resetDetected,
                            "platform" to "android",
                            "appVersion" to provider.getAppVersion(),
                            "deviceModel" to provider.getDeviceModel(),
                            "androidVersion" to provider.getAndroidVersion(),
                            "distributionChannel" to provider.getDistributionChannel(),
                        )
                        withContext(Dispatchers.Main) { result.success(payload) }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        withContext(Dispatchers.Main) {
                            result.error("IDENTITY_SNAPSHOT_ERROR", e.message, null)
                        }
                    }
                }

                "saveSyncSuccess" -> scope.launch {
                    try {
                        val deviceRecordId = call.argument<String>("deviceRecordId").orEmpty()
                        val digest = call.argument<String>("appSetIdDigest")
                        val appVersion = call.argument<String>("appVersion").orEmpty()
                        val syncedAtMs = (call.argument<Number>("syncedAtMs")?.toLong())
                            ?: System.currentTimeMillis()
                        val status = call.argument<String>("status") ?: "synced"
                        store.saveSyncSuccess(deviceRecordId, digest, appVersion, syncedAtMs, status)
                        withContext(Dispatchers.Main) { result.success(true) }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        withContext(Dispatchers.Main) {
                            result.error("IDENTITY_SAVE_ERROR", e.message, null)
                        }
                    }
                }

                "markSyncPending" -> scope.launch {
                    try {
                        val digest = call.argument<String>("appSetIdDigest")
                        val failedAttempts = call.argument<Number>("failedAttempts")?.toInt() ?: 0
                        val nextRetryEpochMs = call.argument<Number>("nextRetryEpochMs")?.toLong() ?: 0L
                        val status = call.argument<String>("status") ?: "pending"
                        store.markSyncPending(digest, failedAttempts, nextRetryEpochMs, status)
                        withContext(Dispatchers.Main) { result.success(true) }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        withContext(Dispatchers.Main) {
                            result.error("IDENTITY_PENDING_ERROR", e.message, null)
                        }
                    }
                }

                "requestIntegrityToken" -> scope.launch {
                    try {
                        val nonce = call.argument<String>("nonce")
                        val projectNumber = call.argument<Number>("cloudProjectNumber")?.toLong() ?: 0L
                        val channel = provider.getDistributionChannel()
                        val res = integrity.requestIntegritySignal(nonce, projectNumber, channel)
                        withContext(Dispatchers.Main) {
                            result.success(
                                mapOf(
                                    "status" to res.status,
                                    "token" to res.token,
                                    "detail" to res.detail,
                                ),
                            )
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        withContext(Dispatchers.Main) {
                            result.success(
                                mapOf(
                                    "status" to "unavailable",
                                    "token" to null,
                                    "detail" to e.javaClass.simpleName,
                                ),
                            )
                        }
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        scope.cancel()
    }
}
