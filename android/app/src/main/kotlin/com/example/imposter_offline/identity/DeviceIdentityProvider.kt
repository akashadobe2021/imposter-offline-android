package com.example.imposter_offline.identity

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import com.google.android.gms.appset.AppSet
import com.google.android.gms.appset.AppSetIdInfo
import kotlinx.coroutines.suspendCancellableCoroutine
import java.security.MessageDigest
import kotlin.coroutines.resume

data class AppSetResult(
    val id: String?,
    val scope: String,
    val error: String? = null,
)

/**
 * Privacy-friendly Android device identity provider.
 *
 * Uses Google's App Set ID API (never IMEI, IMSI, serial number, MAC address,
 * or ANDROID_ID). Gracefully handles devices without Google Play services.
 */
class DeviceIdentityProvider(private val context: Context) {

    suspend fun fetchAppSetId(): AppSetResult = suspendCancellableCoroutine { cont ->
        try {
            val client = AppSet.getClient(context)
            client.appSetIdInfo
                .addOnSuccessListener { info: AppSetIdInfo ->
                    val scope = when (info.scope) {
                        AppSetIdInfo.SCOPE_DEVELOPER -> "developer"
                        AppSetIdInfo.SCOPE_APP -> "app"
                        else -> "unavailable"
                    }
                    val cleaned = info.id?.trim()?.takeIf { it.isNotEmpty() }
                    if (cont.isActive) {
                        cont.resume(AppSetResult(id = cleaned, scope = if (cleaned != null) scope else "unavailable"))
                    }
                }
                .addOnFailureListener { exc ->
                    if (cont.isActive) {
                        cont.resume(
                            AppSetResult(
                                id = null,
                                scope = "unavailable",
                                error = exc.javaClass.simpleName,
                            ),
                        )
                    }
                }
        } catch (e: Exception) {
            if (cont.isActive) {
                cont.resume(
                    AppSetResult(
                        id = null,
                        scope = "unavailable",
                        error = e.javaClass.simpleName,
                    ),
                )
            }
        }
    }

    fun sha256Hex(value: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(value.trim().lowercase().toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }

    fun getAppVersion(): String {
        return try {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.packageManager.getPackageInfo(
                    context.packageName,
                    PackageManager.PackageInfoFlags.of(0),
                )
            } else {
                @Suppress("DEPRECATION")
                context.packageManager.getPackageInfo(context.packageName, 0)
            }
            info.versionName ?: "unknown"
        } catch (_: Exception) {
            "unknown"
        }
    }

    fun getDistributionChannel(): String {
        return try {
            val installer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                context.packageManager.getInstallSourceInfo(context.packageName).installingPackageName
            } else {
                @Suppress("DEPRECATION")
                context.packageManager.getInstallerPackageName(context.packageName)
            }
            when (installer) {
                "com.android.vending" -> "google_play"
                null, "", "com.google.android.packageinstaller", "com.android.packageinstaller",
                "com.samsung.android.packageinstaller" -> "direct_apk"
                else -> "other_store"
            }
        } catch (_: Exception) {
            "unknown"
        }
    }

    fun getDeviceModel(): String {
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            manufacturer.isEmpty() -> model.ifEmpty { "Android Device" }
            model.startsWith(manufacturer, ignoreCase = true) -> model
            else -> "$manufacturer $model".trim()
        }.take(64)
    }

    fun getAndroidVersion(): String {
        val release = Build.VERSION.RELEASE?.trim().orEmpty()
        return if (release.isNotEmpty()) "$release (API ${Build.VERSION.SDK_INT})" else "API ${Build.VERSION.SDK_INT}"
    }
}
