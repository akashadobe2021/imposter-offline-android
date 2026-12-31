package com.example.imposter_offline.identity

import android.content.Context
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.IntegrityTokenRequest
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

data class IntegrityResult(
    val status: String,
    val token: String? = null,
    val detail: String? = null,
)

/**
 * Optional Google Play Integrity API signal provider.
 *
 * Non-blocking: on direct APK installs or when no Cloud project number is
 * configured, returns an explicit status without blocking app usage.
 */
class IntegritySignalProvider(private val context: Context) {

    suspend fun requestIntegritySignal(
        nonce: String?,
        cloudProjectNumber: Long,
        distributionChannel: String,
    ): IntegrityResult {
        if (distributionChannel != "google_play") {
            return IntegrityResult(status = "unavailable_direct_apk")
        }
        if (cloudProjectNumber <= 0L || nonce.isNullOrBlank()) {
            return IntegrityResult(status = "not_configured")
        }
        return suspendCancellableCoroutine { cont ->
            try {
                val manager = IntegrityManagerFactory.create(context)
                val request = IntegrityTokenRequest.builder()
                    .setCloudProjectNumber(cloudProjectNumber)
                    .setNonce(nonce)
                    .build()
                manager.requestIntegrityToken(request)
                    .addOnSuccessListener { response ->
                        if (cont.isActive) {
                            cont.resume(
                                IntegrityResult(
                                    status = "token_acquired",
                                    token = response.token(),
                                ),
                            )
                        }
                    }
                    .addOnFailureListener { exc ->
                        if (cont.isActive) {
                            cont.resume(
                                IntegrityResult(
                                    status = "unavailable",
                                    detail = exc.javaClass.simpleName,
                                ),
                            )
                        }
                    }
            } catch (e: Exception) {
                if (cont.isActive) {
                    cont.resume(
                        IntegrityResult(
                            status = "unavailable",
                            detail = e.javaClass.simpleName,
                        ),
                    )
                }
            }
        }
    }
}
