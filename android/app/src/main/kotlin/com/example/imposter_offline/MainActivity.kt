package com.example.imposter_offline

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.example.imposter_offline.identity.DeviceIdentityChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val methodChannelName = "imposter/local_transport"
    private val eventChannelName = "imposter/local_transport/events"
    private val permissionRequestCode = 4092
    private val cameraPermissionRequestCode = 4093
    private val allPermissionsRequestCode = 4094
    private val enableBtRequestCode = 4095
    private val discoverableBtRequestCode = 4096

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private var pendingAllPermissionsResult: MethodChannel.Result? = null

    private lateinit var wifiDirect: WifiDirectTransportManager
    private lateinit var bluetooth: BluetoothTransportManager
    private var deviceIdentityChannel: DeviceIdentityChannel? = null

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
        deviceIdentityChannel = DeviceIdentityChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger)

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
                    "capabilities" -> result.success(buildCapabilitiesMap())
                    "wifiDirectSupported" -> result.success(wifiDirect.isSupported())
                    "bluetoothEnabled" -> result.success(bluetooth.isEnabled())

                    "requestAllPermissions" -> requestAllRequiredPermissions(result)
                    "requestPermissions" -> requestTransportPermissions(transport, result)
                    "hasCameraPermission" -> {
                        val granted = ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.CAMERA,
                        ) == PackageManager.PERMISSION_GRANTED
                        result.success(granted)
                    }
                    "requestCameraPermission" -> requestCameraPermission(result)

                    "ensureBluetoothEnabled" -> {
                        promptEnableBluetooth(discoverable = call.argument<Boolean>("discoverable") == true)
                        result.success(true)
                    }
                    "openWifiPanel" -> {
                        openWifiSettingsPanel()
                        result.success(true)
                    }
                    "openLocationSettings" -> {
                        openLocationSettings()
                        result.success(true)
                    }
                    "openAppSettings" -> {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", packageName, null),
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    }

                    "host" -> {
                        val port = call.argument<Int>("port") ?: 45678
                        val roomCode = call.argument<String>("roomCode") ?: ""
                        val hostName = call.argument<String>("hostName") ?: "Host"
                        if (transport == "bluetooth") {
                            promptEnableBluetooth(discoverable = true)
                            bluetooth.host { ok, err ->
                                mainHandler.post {
                                    if (ok) {
                                        emit(mapOf(
                                            "type" to "host_info",
                                            "transport" to "bluetooth",
                                            "btName" to bluetooth.getDeviceName(),
                                        ))
                                        result.success(true)
                                    } else {
                                        result.error("BT_HOST_ERROR", err, null)
                                    }
                                }
                            }
                        } else {
                            wifiDirect.host(port, roomCode, hostName) { ok, err ->
                                mainHandler.post {
                                    if (ok) result.success(true)
                                    else result.error("WIFI_HOST_ERROR", err, null)
                                }
                            }
                        }
                    }

                    "hostDual" -> {
                        val port = call.argument<Int>("port") ?: 45678
                        val roomCode = call.argument<String>("roomCode") ?: ""
                        val hostName = call.argument<String>("hostName") ?: "Host"
                        val btName = bluetooth.getDeviceName()
                        if (btName.isNotEmpty()) {
                            emit(mapOf(
                                "type" to "host_info",
                                "transport" to "bluetooth",
                                "btName" to btName,
                            ))
                        }
                        var wifiOk = false
                        var wifiErr: String? = null
                        var btOk = false
                        var btErr: String? = null
                        var remaining = 2
                        val finishOne: () -> Unit = {
                            mainHandler.post {
                                remaining--
                                if (remaining <= 0) {
                                    result.success(mapOf(
                                        "wifiDirect" to wifiOk,
                                        "bluetooth" to btOk,
                                        "wifiError" to wifiErr,
                                        "btError" to btErr,
                                        "btName" to bluetooth.getDeviceName(),
                                    ))
                                }
                            }
                        }
                        if (wifiDirect.isSupported() && wifiDirect.isWifiEnabled()) {
                            wifiDirect.host(port, roomCode, hostName) { ok, err ->
                                wifiOk = ok
                                wifiErr = err
                                finishOne()
                            }
                        } else {
                            wifiErr = if (!wifiDirect.isSupported()) {
                                "Wi-Fi Direct not supported"
                            } else {
                                "Wi-Fi is turned off"
                            }
                            finishOne()
                        }
                        if (bluetooth.isAvailable() && bluetooth.isEnabled()) {
                            promptEnableBluetooth(discoverable = true)
                            bluetooth.host { ok, err ->
                                btOk = ok
                                btErr = err
                                finishOne()
                            }
                        } else {
                            btErr = if (!bluetooth.isAvailable()) {
                                "Bluetooth not available"
                            } else {
                                "Bluetooth is turned off"
                            }
                            finishOne()
                        }
                    }

                    "startDiscovery" -> {
                        if (transport == "bluetooth") {
                            if (!bluetooth.isEnabled()) {
                                promptEnableBluetooth(discoverable = false)
                            }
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

                    "connectDirect" -> {
                        val ssid = call.argument<String>("ssid") ?: ""
                        val psk = call.argument<String>("psk") ?: ""
                        val hostIp = call.argument<String>("hostIp") ?: "192.168.49.1"
                        val port = call.argument<Int>("port") ?: 45678
                        wifiDirect.connectByCredentials(ssid, psk, hostIp, port) { ok, err ->
                            mainHandler.post {
                                if (ok) result.success(true)
                                else result.error("WIFI_DIRECT_CONNECT_ERROR", err, null)
                            }
                        }
                    }

                    "send" -> {
                        val peerId = call.argument<String>("peerId") ?: ""
                        val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                        when {
                            transport == "bluetooth" -> bluetooth.sendTo(peerId, bytes)
                            transport == "auto" -> {
                                if (bluetooth.hasPeer(peerId)) bluetooth.sendTo(peerId, bytes)
                                else wifiDirect.sendTo(peerId, bytes)
                            }
                            else -> wifiDirect.sendTo(peerId, bytes)
                        }
                        result.success(true)
                    }

                    "broadcast" -> {
                        val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                        when (transport) {
                            "bluetooth" -> bluetooth.broadcast(bytes)
                            "auto" -> {
                                wifiDirect.broadcast(bytes)
                                bluetooth.broadcast(bytes)
                            }
                            else -> wifiDirect.broadcast(bytes)
                        }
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

    private fun buildCapabilitiesMap(): Map<String, Any> {
        val locationMgr = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        val locationEnabled = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            locationMgr?.isLocationEnabled == true
        } else {
            @Suppress("DEPRECATION")
            locationMgr?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
                locationMgr?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
        }
        return mapOf(
            "wifiDirectAvailable" to wifiDirect.isSupported(),
            "wifiEnabled" to wifiDirect.isWifiEnabled(),
            "bluetoothAvailable" to bluetooth.isAvailable(),
            "bluetoothEnabled" to bluetooth.isEnabled(),
            "locationEnabled" to locationEnabled,
            "sdkInt" to Build.VERSION.SDK_INT,
            "btName" to bluetooth.getDeviceName(),
        )
    }

    @SuppressLint("MissingPermission")
    private fun promptEnableBluetooth(discoverable: Boolean) {
        if (!bluetooth.isAvailable()) return
        try {
            if (discoverable) {
                val intent = Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE).apply {
                    putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 300)
                }
                startActivityForResult(intent, discoverableBtRequestCode)
            } else if (!bluetooth.isEnabled()) {
                val intent = Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE)
                startActivityForResult(intent, enableBtRequestCode)
            }
        } catch (_: Exception) {
            // Permission may not yet be granted; Dart shows a manual chip.
        }
    }

    private fun openWifiSettingsPanel() {
        try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                Intent(Settings.Panel.ACTION_WIFI)
            } else {
                Intent(Settings.ACTION_WIFI_SETTINGS)
            }
            startActivity(intent)
        } catch (_: Exception) {
            runCatching { startActivity(Intent(Settings.ACTION_WIFI_SETTINGS)) }
        }
    }

    private fun openLocationSettings() {
        runCatching { startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)) }
    }

    private fun allRequiredPermissions(): List<String> {
        val list = mutableListOf(Manifest.permission.CAMERA)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            list.add(Manifest.permission.NEARBY_WIFI_DEVICES)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            list.add(Manifest.permission.BLUETOOTH_SCAN)
            list.add(Manifest.permission.BLUETOOTH_CONNECT)
            list.add(Manifest.permission.BLUETOOTH_ADVERTISE)
        }
        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2) {
            list.add(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return list.distinct()
    }

    private fun requestAllRequiredPermissions(result: MethodChannel.Result) {
        val missing = allRequiredPermissions().filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        pendingAllPermissionsResult = result
        ActivityCompat.requestPermissions(this, missing.toTypedArray(), allPermissionsRequestCode)
    }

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
                required.add(Manifest.permission.BLUETOOTH_ADVERTISE)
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
        when (requestCode) {
            permissionRequestCode -> {
                val allGranted = grantResults.isNotEmpty() &&
                    grantResults.all { it == PackageManager.PERMISSION_GRANTED }
                pendingPermissionResult?.success(allGranted)
                pendingPermissionResult = null
            }
            cameraPermissionRequestCode -> {
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                pendingCameraPermissionResult?.success(granted)
                pendingCameraPermissionResult = null
            }
            allPermissionsRequestCode -> {
                val allGranted = grantResults.isNotEmpty() &&
                    grantResults.all { it == PackageManager.PERMISSION_GRANTED }
                pendingAllPermissionsResult?.success(allGranted)
                pendingAllPermissionsResult = null
            }
        }
    }

    override fun onDestroy() {
        wifiDirect.stop()
        bluetooth.stop()
        deviceIdentityChannel?.dispose()
        super.onDestroy()
    }
}
