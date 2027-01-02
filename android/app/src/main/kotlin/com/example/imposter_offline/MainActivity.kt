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
    private var localTransportMethodChannel: MethodChannel? = null
    private var localTransportEventChannel: EventChannel? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private var pendingAllPermissionsResult: MethodChannel.Result? = null
    private var pendingBtEnableCallback: ((Boolean) -> Unit)? = null

    private var wifiDirect: WifiDirectTransportManager? = null
    private var bluetooth: BluetoothTransportManager? = null
    private var deviceIdentityChannel: DeviceIdentityChannel? = null
    private var hapticManager: HapticFeedbackManager? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        hideNavigationBar()
    }

    override fun onResume() {
        super.onResume()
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

    private fun cleanupChannelsAndManagers() {
        mainHandler.removeCallbacksAndMessages(null)
        localTransportMethodChannel?.setMethodCallHandler(null)
        localTransportMethodChannel = null
        localTransportEventChannel?.setStreamHandler(null)
        localTransportEventChannel = null
        eventSink = null

        pendingPermissionResult?.let { runCatching { it.success(false) } }
        pendingPermissionResult = null
        pendingCameraPermissionResult?.let { runCatching { it.success(false) } }
        pendingCameraPermissionResult = null
        pendingAllPermissionsResult?.let { runCatching { it.success(false) } }
        pendingAllPermissionsResult = null

        val btCallback = pendingBtEnableCallback
        pendingBtEnableCallback = null
        if (btCallback != null) {
            runCatching { btCallback.invoke(false) }
        }

        wifiDirect?.dispose()
        wifiDirect = null
        bluetooth?.dispose()
        bluetooth = null
        deviceIdentityChannel?.dispose()
        deviceIdentityChannel = null
        hapticManager?.dispose()
        hapticManager = null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        cleanupChannelsAndManagers()

        val emit: (Map<String, Any?>) -> Unit = { payload ->
            mainHandler.post {
                eventSink?.success(payload)
            }
        }

        val wifi = WifiDirectTransportManager(applicationContext, emit)
        val bt = BluetoothTransportManager(applicationContext, emit)
        wifiDirect = wifi
        bluetooth = bt
        deviceIdentityChannel = DeviceIdentityChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        hapticManager = HapticFeedbackManager(applicationContext, flutterEngine.dartExecutor.binaryMessenger)

        val eventChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventChannelName)
        localTransportEventChannel = eventChannel
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })

        val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodChannelName)
        localTransportMethodChannel = methodChannel
        methodChannel.setMethodCallHandler { call, result ->
            val transport = call.argument<String>("transport") ?: "wifi_direct"
            when (call.method) {
                "capabilities" -> result.success(buildCapabilitiesMap(wifi, bt))
                "wifiDirectSupported" -> result.success(wifi.isSupported())
                "bluetoothEnabled" -> result.success(bt.isEnabled())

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
                    promptEnableBluetooth(
                        bt = bt,
                        discoverable = call.argument<Boolean>("discoverable") == true,
                    )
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
                    val opened = runCatching {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", packageName, null),
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        true
                    }.getOrDefault(false)
                    result.success(opened)
                }

                "host" -> {
                    val port = call.argument<Int>("port") ?: 45678
                    val roomCode = call.argument<String>("roomCode") ?: ""
                    val hostName = call.argument<String>("hostName") ?: "Host"
                    if (transport == "bluetooth") {
                        startBluetoothHostWithPrompt(bt, emit, result)
                    } else {
                        wifi.host(port, roomCode, hostName) { ok, err ->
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
                    var wifiOk = false
                    var wifiErr: String? = null
                    var btOk = false
                    var btErr: String? = null
                    var remaining = 2
                    val maybeReply: () -> Unit = {
                        remaining--
                        if (remaining <= 0) {
                            result.success(mapOf(
                                "wifiDirect" to wifiOk,
                                "bluetooth" to btOk,
                                "wifiError" to wifiErr,
                                "btError" to btErr,
                                "btName" to if (btOk) bt.getDeviceName() else "",
                            ))
                        }
                    }
                    if (wifi.isSupported()) {
                        wifi.host(port, roomCode, hostName) { ok, err ->
                            mainHandler.post {
                                wifiOk = ok
                                wifiErr = err
                                maybeReply()
                            }
                        }
                    } else {
                        wifiErr = "Wi-Fi hotspot / Wi-Fi Direct not supported"
                        mainHandler.post { maybeReply() }
                    }
                    if (bt.isAvailable() && bt.isEnabled()) {
                        bt.host { ok, err ->
                            mainHandler.post {
                                btOk = ok
                                btErr = err
                                if (ok) {
                                    val btName = bt.getDeviceName()
                                    if (btName.isNotEmpty()) {
                                        emit(mapOf(
                                            "type" to "host_info",
                                            "transport" to "bluetooth",
                                            "btName" to btName,
                                        ))
                                    }
                                }
                                maybeReply()
                            }
                        }
                    } else {
                        btErr = if (!bt.isAvailable()) {
                            "Bluetooth not available"
                        } else {
                            "Bluetooth is turned off"
                        }
                        mainHandler.post { maybeReply() }
                    }
                }

                "startDiscovery" -> {
                    if (transport == "bluetooth") {
                        startBluetoothDiscoveryWithPrompt(bt, result)
                    } else {
                        wifi.startDiscovery { ok, err ->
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
                        bt.connect(peerId) { ok, err ->
                            mainHandler.post {
                                if (ok) result.success(true)
                                else result.error("BT_CONNECT_ERROR", err, null)
                            }
                        }
                    } else {
                        wifi.connect(peerId) { ok, err ->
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
                    wifi.connectByCredentials(ssid, psk, hostIp, port) { ok, err ->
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
                        transport == "bluetooth" -> bt.sendTo(peerId, bytes)
                        transport == "auto" -> {
                            if (bt.hasPeer(peerId)) bt.sendTo(peerId, bytes)
                            else wifi.sendTo(peerId, bytes)
                        }
                        else -> wifi.sendTo(peerId, bytes)
                    }
                    result.success(true)
                }

                "broadcast" -> {
                    val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                    when (transport) {
                        "bluetooth" -> bt.broadcast(bytes)
                        "auto" -> {
                            wifi.broadcast(bytes)
                            bt.broadcast(bytes)
                        }
                        else -> wifi.broadcast(bytes)
                    }
                    result.success(true)
                }

                "stop" -> {
                    wifi.stop()
                    bt.stop()
                    result.success(true)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun startBluetoothHostWithPrompt(
        bt: BluetoothTransportManager,
        emit: (Map<String, Any?>) -> Unit,
        result: MethodChannel.Result,
    ) {
        val runHost: () -> Unit = {
            bt.host { ok, err ->
                mainHandler.post {
                    if (ok) {
                        emit(mapOf(
                            "type" to "host_info",
                            "transport" to "bluetooth",
                            "btName" to bt.getDeviceName(),
                        ))
                        result.success(true)
                    } else {
                        result.error("BT_HOST_ERROR", err, null)
                    }
                }
            }
        }

        if (!bt.isAvailable()) {
            result.error("BT_HOST_ERROR", "Bluetooth is not available on this device.", null)
            return
        }
        if (!bt.isEnabled()) {
            if (pendingBtEnableCallback != null) {
                result.error("BT_PROMPT_IN_PROGRESS", "Bluetooth prompt is already open.", null)
                return
            }
            val launched = promptEnableBluetooth(bt = bt, discoverable = true)
            if (!launched) {
                result.error("BT_HOST_ERROR", "Bluetooth is off. Please enable Bluetooth to host nearby.", null)
                return
            }
            pendingBtEnableCallback = { enabled ->
                if (enabled) {
                    runHost()
                } else {
                    result.error("BT_HOST_ERROR", "Bluetooth was not enabled.", null)
                }
            }
            return
        }

        // BT is already ON: request discoverability asynchronously while starting the server immediately.
        promptEnableBluetooth(bt = bt, discoverable = true)
        runHost()
    }

    private fun startBluetoothDiscoveryWithPrompt(
        bt: BluetoothTransportManager,
        result: MethodChannel.Result,
    ) {
        val runDiscovery: () -> Unit = {
            bt.startDiscovery { ok, err ->
                mainHandler.post {
                    if (ok) result.success(true)
                    else result.error("BT_DISCOVERY_ERROR", err, null)
                }
            }
        }

        if (!bt.isAvailable()) {
            result.error("BT_DISCOVERY_ERROR", "Bluetooth is not available on this device.", null)
            return
        }
        if (!bt.isEnabled()) {
            if (pendingBtEnableCallback != null) {
                result.error("BT_PROMPT_IN_PROGRESS", "Bluetooth prompt is already open.", null)
                return
            }
            val launched = promptEnableBluetooth(bt = bt, discoverable = false)
            if (!launched) {
                result.error("BT_DISCOVERY_ERROR", "Bluetooth is off. Please enable Bluetooth to find hosts.", null)
                return
            }
            pendingBtEnableCallback = { enabled ->
                if (enabled) {
                    runDiscovery()
                } else {
                    result.error("BT_DISCOVERY_ERROR", "Bluetooth was not enabled.", null)
                }
            }
            return
        }

        runDiscovery()
    }

    private fun buildCapabilitiesMap(
        wifi: WifiDirectTransportManager,
        bt: BluetoothTransportManager,
    ): Map<String, Any> {
        val locationMgr = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        val locationEnabled = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            locationMgr?.isLocationEnabled == true
        } else {
            @Suppress("DEPRECATION")
            locationMgr?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
                locationMgr?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
        }
        return mapOf(
            "wifiDirectAvailable" to wifi.isSupported(),
            "wifiEnabled" to wifi.isWifiEnabled(),
            "bluetoothAvailable" to bt.isAvailable(),
            "bluetoothEnabled" to bt.isEnabled(),
            "locationEnabled" to locationEnabled,
            "sdkInt" to Build.VERSION.SDK_INT,
            "btName" to bt.getDeviceName(),
        )
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun promptEnableBluetooth(bt: BluetoothTransportManager, discoverable: Boolean): Boolean {
        if (!bt.isAvailable() || !bt.hasConnectPermission()) return false
        return try {
            if (discoverable) {
                val intent = Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE).apply {
                    putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 300)
                }
                startActivityForResult(intent, discoverableBtRequestCode)
                true
            } else if (!bt.isEnabled()) {
                val intent = Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE)
                startActivityForResult(intent, enableBtRequestCode)
                true
            } else {
                false
            }
        } catch (_: Exception) {
            // Permission may not yet be granted; Dart shows a manual chip.
            false
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == enableBtRequestCode || requestCode == discoverableBtRequestCode) {
            val callback = pendingBtEnableCallback
            pendingBtEnableCallback = null
            callback?.invoke(bluetooth?.isEnabled() == true)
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
        if (pendingAllPermissionsResult != null) {
            result.error("PERMISSION_IN_PROGRESS", "Permission request already in progress.", null)
            return
        }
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
        if (pendingCameraPermissionResult != null) {
            result.error("PERMISSION_IN_PROGRESS", "Camera permission request already in progress.", null)
            return
        }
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
        if (pendingPermissionResult != null) {
            result.error("PERMISSION_IN_PROGRESS", "Transport permission request already in progress.", null)
            return
        }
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
                val pending = pendingPermissionResult
                pendingPermissionResult = null
                val allGranted = grantResults.isNotEmpty() &&
                    grantResults.all { it == PackageManager.PERMISSION_GRANTED }
                pending?.success(allGranted)
            }
            cameraPermissionRequestCode -> {
                val pending = pendingCameraPermissionResult
                pendingCameraPermissionResult = null
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                pending?.success(granted)
            }
            allPermissionsRequestCode -> {
                val pending = pendingAllPermissionsResult
                pendingAllPermissionsResult = null
                val allGranted = grantResults.isNotEmpty() &&
                    grantResults.all { it == PackageManager.PERMISSION_GRANTED }
                pending?.success(allGranted)
            }
        }
    }

    override fun onDestroy() {
        cleanupChannelsAndManagers()
        super.onDestroy()
    }
}
