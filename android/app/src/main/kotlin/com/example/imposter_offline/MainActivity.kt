package com.example.imposter_offline

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val methodChannelName = "imposter/local_transport"
    private val eventChannelName = "imposter/local_transport/events"
    private val permissionRequestCode = 4092

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    private lateinit var wifiDirect: WifiDirectTransportManager
    private lateinit var bluetooth: BluetoothTransportManager

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        hideNavigationBar()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            hideNavigationBar()
        }
    }

    private fun hideNavigationBar() {
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.systemBarsBehavior =
            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller.hide(WindowInsetsCompat.Type.navigationBars())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val emit: (Map<String, Any?>) -> Unit = { payload ->
            mainHandler.post {
                eventSink?.success(payload)
            }
        }

        wifiDirect = WifiDirectTransportManager(applicationContext, emit)
        bluetooth = BluetoothTransportManager(applicationContext, emit)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventChannelName)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodChannelName)
            .setMethodCallHandler { call, result ->
                val transport = call.argument<String>("transport") ?: "wifi_direct"
                when (call.method) {
                    "capabilities" -> result.success(
                        mapOf(
                            "wifiDirectAvailable" to wifiDirect.isSupported(),
                            "bluetoothAvailable" to bluetooth.isAvailable(),
                            "bluetoothEnabled" to bluetooth.isEnabled(),
                            "sdkInt" to Build.VERSION.SDK_INT,
                        )
                    )

                    "wifiDirectSupported" -> result.success(wifiDirect.isSupported())
                    "bluetoothEnabled" -> result.success(bluetooth.isEnabled())

                    "requestPermissions" -> requestTransportPermissions(transport, result)
                    "hasCameraPermission" -> {
                        val granted = ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.CAMERA,
                        ) == PackageManager.PERMISSION_GRANTED
                        result.success(granted)
                    }
                    "requestCameraPermission" -> requestCameraPermission(result)
                    "openAppSettings" -> {
                        val intent = android.content.Intent(
                            android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            android.net.Uri.fromParts("package", packageName, null),
                        ).apply {
                            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    }

                    "host" -> {
                        val port = call.argument<Int>("port") ?: 45678
                        if (transport == "bluetooth") {
                            bluetooth.host { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("BT_HOST_ERROR", err, null)
                                }
                            }
                        } else {
                            wifiDirect.host(port) { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("WIFI_HOST_ERROR", err, null)
                                }
                            }
                        }
                    }

                    "startDiscovery" -> {
                        if (transport == "bluetooth") {
                            bluetooth.startDiscovery { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("BT_DISCOVERY_ERROR", err, null)
                                }
                            }
                        } else {
                            wifiDirect.startDiscovery { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("WIFI_DISCOVERY_ERROR", err, null)
                                }
                            }
                        }
                    }

                    "connect" -> {
                        val peerId = call.argument<String>("peerId") ?: ""
                        if (transport == "bluetooth") {
                            bluetooth.connect(peerId) { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("BT_CONNECT_ERROR", err, null)
                                }
                            }
                        } else {
                            wifiDirect.connect(peerId) { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("WIFI_CONNECT_ERROR", err, null)
                                }
                            }
                        }
                    }

                    "send" -> {
                        val peerId = call.argument<String>("peerId") ?: ""
                        val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                        if (transport == "bluetooth") bluetooth.sendTo(peerId, bytes)
                        else wifiDirect.sendTo(peerId, bytes)
                        result.success(true)
                    }

                    "broadcast" -> {
                        val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                        if (transport == "bluetooth") bluetooth.broadcast(bytes)
                        else wifiDirect.broadcast(bytes)
                        result.success(true)
                    }

                    "stop" -> {
                        wifiDirect.stop()
                        bluetooth.stop()
                        result.success(true)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private val cameraPermissionRequestCode = 4093

    private fun requestCameraPermission(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        pendingCameraPermissionResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.CAMERA),
            cameraPermissionRequestCode,
        )
    }

    private fun requestTransportPermissions(transport: String, result: MethodChannel.Result) {
        val required = mutableListOf<String>()
        if (transport == "bluetooth") {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                required.add(Manifest.permission.BLUETOOTH_SCAN)
                required.add(Manifest.permission.BLUETOOTH_CONNECT)
            } else {
                required.add(Manifest.permission.ACCESS_FINE_LOCATION)
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                required.add(Manifest.permission.NEARBY_WIFI_DEVICES)
            } else {
                required.add(Manifest.permission.ACCESS_FINE_LOCATION)
            }
        }

        val missing = required.filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(this, missing.toTypedArray(), permissionRequestCode)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == permissionRequestCode) {
            val allGranted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            pendingPermissionResult?.success(allGranted)
            pendingPermissionResult = null
        } else if (requestCode == cameraPermissionRequestCode) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingCameraPermissionResult?.success(granted)
            pendingCameraPermissionResult = null
        }
    }

    override fun onDestroy() {
        wifiDirect.stop()
        bluetooth.stop()
        super.onDestroy()
    }
}
