package com.example.imposter_offline

import android.content.Context
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Reliable native Android haptic feedback engine.
 *
 * Many OEM skins (including Samsung One UI) dampen or silence Flutter's
 * default view haptics when touch-interaction vibration is low. Using
 * `VibrationEffect` directly with `android.permission.VIBRATE` guarantees
 * crisp, distinct tactile feedback across sliders, toggles, buttons, QR scans,
 * and lobby join events.
 */
class HapticFeedbackManager(
    context: Context,
    messenger: BinaryMessenger,
) {
    private val channelName = "imposter/haptics"
    private val methodChannel = MethodChannel(messenger, channelName)
    private val vibrator: Vibrator? = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }.getOrNull()

    init {
        methodChannel.setMethodCallHandler { call, result ->
            if (call.method == "vibrate") {
                val pattern = call.argument<String>("type") ?: "click"
                result.success(play(pattern))
            } else {
                result.notImplemented()
            }
        }
    }

    private fun play(type: String): Boolean {
        return try {
            val vib = vibrator ?: return false
            if (!vib.hasVibrator()) return false
            when (type) {
                "tick" -> triggerPredefinedOrOneShot(vib, VibrationEffect.EFFECT_TICK, 14L, 110)
                "click" -> triggerPredefinedOrOneShot(vib, VibrationEffect.EFFECT_CLICK, 24L, 165)
                "heavy" -> triggerPredefinedOrOneShot(vib, VibrationEffect.EFFECT_HEAVY_CLICK, 42L, 235)
                "scan" -> triggerWaveform(vib, longArrayOf(0, 38, 42, 68), intArrayOf(0, 190, 0, 255))
                "join" -> triggerWaveform(vib, longArrayOf(0, 32, 52, 48), intArrayOf(0, 165, 0, 225))
                "error" -> triggerWaveform(vib, longArrayOf(0, 55, 38, 55, 38, 85), intArrayOf(0, 200, 0, 200, 0, 255))
                else -> triggerPredefinedOrOneShot(vib, VibrationEffect.EFFECT_CLICK, 24L, 165)
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun emitEffect(vib: Vibrator, effect: VibrationEffect) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val attrs = VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH)
            vib.vibrate(effect, attrs)
        } else {
            vib.vibrate(effect)
        }
    }

    private fun triggerPredefinedOrOneShot(
        vib: Vibrator,
        effectId: Int,
        fallbackMs: Long,
        amplitude: Int,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            emitEffect(vib, VibrationEffect.createPredefined(effectId))
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val amp = if (vib.hasAmplitudeControl()) amplitude else VibrationEffect.DEFAULT_AMPLITUDE
            vib.vibrate(VibrationEffect.createOneShot(fallbackMs, amp))
        } else {
            @Suppress("DEPRECATION")
            vib.vibrate(fallbackMs)
        }
    }

    private fun triggerWaveform(
        vib: Vibrator,
        timings: LongArray,
        amplitudes: IntArray,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val effect = if (vib.hasAmplitudeControl()) {
                VibrationEffect.createWaveform(timings, amplitudes, -1)
            } else {
                VibrationEffect.createWaveform(timings, -1)
            }
            emitEffect(vib, effect)
        } else {
            @Suppress("DEPRECATION")
            vib.vibrate(timings, -1)
        }
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
    }
}
