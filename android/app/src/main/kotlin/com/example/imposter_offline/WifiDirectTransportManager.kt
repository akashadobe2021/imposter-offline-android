package com.example.imposter_offline

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pInfo
import android.net.wifi.p2p.WifiP2pManager
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceInfo
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native Android instant-join Wi-Fi transport manager.
 *
 * Host mode (automatic priority order for zero-hassle QR joining):
 *   1. Local-Only Hotspot (`WifiManager.startLocalOnlyHotspot`, Android 8+)
 *      Creates a real portable Wi-Fi AP (supports 6-15+ phones, works with
 *      zero router and zero Wi-Fi Direct quirks) and emits SSID, passphrase,
 *      and detected AP IP into the live Lobby QR code.
 *   2. Wi-Fi Direct Group Owner (`WifiP2pManager.createGroup`) fallback
 *      if LocalOnlyHotspot is unavailable or busy (e.g. personal hotspot on).
 *   In both cases, a single TCP ServerSocket listens on 0.0.0.0:<port>.
 *
 * Client mode:
 *   - Scans QR → Android 10+ `WifiNetworkSpecifier` joins host's Wi-Fi AP with
 *     a single native "Connect" popup.
 *   - Reads `LinkProperties.dhcpServerAddress` / default gateway directly from
 *     the joined `Network` so Samsung/Pixel dynamic subnets always resolve.
 *   - Binds TCP socket strictly to that `Network` (`network.socketFactory`) so
 *     5G mobile data never intercepts local game traffic.
 */
class WifiDirectTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val SERVICE_INSTANCE = "ImposterParty"
        private const val SERVICE_REG_TYPE = "_imposter._tcp"
        private const val DEFAULT_GO_IP = "192.168.49.1"
        private const val DEFAULT_HOTSPOT_IP = "192.168.43.1"
    }

    private val manager: WifiP2pManager? =
        context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    private val wifiManager: WifiManager? =
        context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val connectivityManager: ConnectivityManager? =
        context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private val mainHandler = Handler(Looper.getMainLooper())

    private var channel: WifiP2pManager.Channel? = null
    private var receiverRegistered = false
    private val executor = Executors.newCachedThreadPool()

    @Volatile
    private var isHost = false
    @Volatile
    private var port = 45678
    @Volatile
    private var lastGroupIp: String = DEFAULT_HOTSPOT_IP
    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    @Volatile
    private var hotspotActive = false
    private var serverSocket: ServerSocket? = null
    @Volatile
    private var clientSocket: Socket? = null
    @Volatile
    private var activeNetwork: Network? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val hostPeerSockets = ConcurrentHashMap<String, Socket>()
    private val discoveredDevices = ConcurrentHashMap<String, WifiP2pDevice>()
    private val serviceLabels = ConcurrentHashMap<String, String>()
    private val serviceRooms = ConcurrentHashMap<String, String>()
    private val pendingClientBytes = ConcurrentLinkedQueue<ByteArray>()
    private var activeServiceInfo: WifiP2pDnsSdServiceInfo? = null
    private var activeServiceRequest: WifiP2pDnsSdServiceRequest? = null

    private val receiver = object : BroadcastReceiver() {
        @SuppressLint("MissingPermission")
        override fun onReceive(ctx: Context?, intent: Intent?) {
            when (intent?.action) {
                WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION -> {
                    val state = intent.getIntExtra(WifiP2pManager.EXTRA_WIFI_STATE, -1)
                    val enabled = state == WifiP2pManager.WIFI_P2P_STATE_ENABLED
                    emitState(if (enabled) "wifi_p2p_enabled" else "wifi_p2p_disabled")
                }

                WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION -> {
                    val mgr = manager ?: return
                    val ch = channel ?: return
                    mgr.requestPeers(ch) { peerList ->
                        discoveredDevices.clear()
                        peerList.deviceList.forEach { device ->
                            discoveredDevices[device.deviceAddress] = device
                        }
                        emitPeerList()
                    }
                }

                WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> {
                    val mgr = manager ?: return
                    val ch = channel ?: return
                    mgr.requestConnectionInfo(ch) { info: WifiP2pInfo? ->
                        if (info == null || !info.groupFormed) return@requestConnectionInfo
                        val groupIp = info.groupOwnerAddress?.hostAddress
                        if (!groupIp.isNullOrBlank()) {
                            lastGroupIp = groupIp
                        }
                        if (info.isGroupOwner || isHost) {
                            startHostSocketServer()
                            if (!hotspotActive) {
                                emitHostGroupInfo(mgr, ch, attempt = 0)
                            }
                        } else if (activeNetwork == null) {
                            val hostAddress = info.groupOwnerAddress?.hostAddress ?: DEFAULT_GO_IP
                            connectClientSocketWithRetry(listOf(hostAddress, DEFAULT_GO_IP), "host", network = null)
                        }
                    }
                }
            }
        }
    }

    fun isSupported(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O ||
            (manager != null && context.packageManager.hasSystemFeature("android.hardware.wifi.direct"))

    fun isWifiEnabled(): Boolean = wifiManager?.isWifiEnabled == true

    fun hasPeer(peerId: String): Boolean = hostPeerSockets.containsKey(peerId)

    private fun ensureInitialized(): Boolean {
        val mgr = manager ?: return false
        if (channel == null) {
            channel = mgr.initialize(context, Looper.getMainLooper(), null)
        }
        if (!receiverRegistered) {
            val filter = IntentFilter().apply {
                addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
                addAction(WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION)
                addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
                addAction(WifiP2pManager.WIFI_P2P_THIS_DEVICE_CHANGED_ACTION)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                context.registerReceiver(receiver, filter)
            }
            receiverRegistered = true
        }
        return channel != null
    }

    @SuppressLint("MissingPermission")
    fun host(
        targetPort: Int,
        roomCode: String,
        hostName: String,
        onResult: (Boolean, String?) -> Unit,
    ) {
        port = targetPort
        isHost = true
        pendingClientBytes.clear()
        startHostSocketServer()

        val completed = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (completed.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }

        // Preferred path on Android 8+: Local-Only Hotspot (true SoftAP for instant QR join).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && wifiManager != null) {
            stopHotspotOnly()
            try {
                wifiManager.startLocalOnlyHotspot(
                    object : WifiManager.LocalOnlyHotspotCallback() {
                        override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                            hotspotReservation = reservation
                            hotspotActive = true
                            val (ssid, psk) = extractHotspotCredentials(reservation)
                            if (ssid.isNotEmpty() && psk.isNotEmpty()) {
                                lastGroupIp = findBestHotspotIp() ?: DEFAULT_HOTSPOT_IP
                                emitState("hosting", "Hotspot ready — friends scan the QR to auto-join!")
                                emitHotspotHostInfo(ssid, psk, attempt = 0)
                                finish(true, null)
                            } else {
                                stopHotspotOnly()
                                fallbackHostWifiDirect(roomCode, hostName, finish)
                            }
                        }

                        override fun onStopped() {
                            hotspotActive = false
                            hotspotReservation = null
                        }

                        override fun onFailed(reason: Int) {
                            hotspotActive = false
                            hotspotReservation = null
                            // Fall back cleanly to Wi-Fi Direct group (e.g. if personal hotspot is already ON).
                            fallbackHostWifiDirect(roomCode, hostName, finish)
                        }
                    },
                    mainHandler,
                )
                return
            } catch (_: Exception) {
                // Permission missing or OEM quirk -> fall back to Wi-Fi Direct below.
            }
        }

        fallbackHostWifiDirect(roomCode, hostName, finish)
    }

    private fun extractHotspotCredentials(
        reservation: WifiManager.LocalOnlyHotspotReservation,
    ): Pair<String, String> {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val cfg = reservation.softApConfiguration
                val ssid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    cfg.wifiSsid?.bytes?.toString(Charsets.UTF_8).orEmpty()
                        .ifBlank {
                            @Suppress("DEPRECATION")
                            cfg.ssid.orEmpty()
                        }
                } else {
                    @Suppress("DEPRECATION")
                    cfg.ssid.orEmpty()
                }
                val psk = cfg.passphrase.orEmpty()
                ssid to psk
            } else {
                @Suppress("DEPRECATION")
                val wc = reservation.wifiConfiguration
                @Suppress("DEPRECATION")
                val ssid = wc?.SSID?.removeSurrounding("\"").orEmpty()
                @Suppress("DEPRECATION")
                val psk = wc?.preSharedKey?.removeSurrounding("\"").orEmpty()
                ssid to psk
            }
        } catch (_: Exception) {
            "" to ""
        }
    }

    private fun emitHotspotHostInfo(ssid: String, psk: String, attempt: Int) {
        val detected = findBestHotspotIp()
        val ipToEmit = detected ?: lastGroupIp.ifBlank { DEFAULT_HOTSPOT_IP }
        lastGroupIp = ipToEmit
        emitEvent(
            mapOf(
                "type" to "host_info",
                "transport" to "wifi_direct",
                "ssid" to ssid,
                "psk" to psk,
                "ip" to ipToEmit,
                "port" to port,
                "hotspot" to true,
            )
        )
        // SoftAP interface IP sometimes appears 300-1500ms after onStarted().
        if (detected == null && attempt < 6 && hotspotActive && isHost) {
            mainHandler.postDelayed({
                emitHotspotHostInfo(ssid, psk, attempt + 1)
            }, 400)
        }
    }

    private fun findBestHotspotIp(): String? {
        return try {
            val interfaces = Collections.list(NetworkInterface.getNetworkInterfaces())
            var fallbackSiteLocal: String? = null
            for (nif in interfaces) {
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name.lowercase()
                val isApInterface = name.startsWith("ap") ||
                    name.startsWith("swlan") ||
                    name.startsWith("softap") ||
                    name.startsWith("p2p") ||
                    name == "wlan1" ||
                    name == "wlan2"
                for (addr in Collections.list(nif.inetAddresses)) {
                    if (addr !is Inet4Address || addr.isLoopbackAddress) continue
                    val host = addr.hostAddress ?: continue
                    if (isApInterface && addr.isSiteLocalAddress) {
                        return host
                    }
                    if (host.startsWith("192.168.43.") || host.startsWith("192.168.49.")) {
                        return host
                    }
                    if (fallbackSiteLocal == null && addr.isSiteLocalAddress) {
                        fallbackSiteLocal = host
                    }
                }
            }
            fallbackSiteLocal
        } catch (_: Exception) {
            null
        }
    }

    @SuppressLint("MissingPermission")
    private fun fallbackHostWifiDirect(
        roomCode: String,
        hostName: String,
        onResult: (Boolean, String?) -> Unit,
    ) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi hotspot / Wi-Fi Direct is not supported on this device.")
            return
        }
        if (!isWifiEnabled()) {
            // If user already has personal hotspot / shared LAN, TCP server still listens.
            val lanIp = findBestHotspotIp()
            if (lanIp != null) {
                emitState("hosting", "Lobby listening on $lanIp:$port")
                onResult(true, null)
            } else {
                onResult(false, "Wi-Fi is turned off. Turn on Wi-Fi to start instant QR hotspot.")
            }
            return
        }
        val mgr = manager ?: run {
            onResult(false, "Wi-Fi Direct manager unavailable.")
            return
        }
        val ch = channel ?: run {
            onResult(false, "Wi-Fi Direct channel unavailable.")
            return
        }

        lastGroupIp = DEFAULT_GO_IP
        mgr.clearLocalServices(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, onResult)
            }

            override fun onFailure(reason: Int) {
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, onResult)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun registerHostServiceAndGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        roomCode: String,
        hostName: String,
        onResult: (Boolean, String?) -> Unit,
    ) {
        val record = mapOf(
            "app" to "imposter-party",
            "room" to roomCode,
            "host" to hostName.take(24),
            "port" to port.toString(),
        )
        val serviceInfo = WifiP2pDnsSdServiceInfo.newInstance(
            SERVICE_INSTANCE,
            SERVICE_REG_TYPE,
            record,
        )
        activeServiceInfo = serviceInfo
        mgr.addLocalService(ch, serviceInfo, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("service_advertised", "Advertising room $roomCode")
            }

            override fun onFailure(reason: Int) {
                emitState("service_warning", "Local service code=$reason")
            }
        })

        mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                createHostGroup(mgr, ch, retried = false, onResult = onResult)
            }

            override fun onFailure(reason: Int) {
                createHostGroup(mgr, ch, retried = false, onResult = onResult)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun createHostGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        retried: Boolean,
        onResult: (Boolean, String?) -> Unit,
    ) {
        mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("hosting", "Wi-Fi Direct ready — friends scan the QR to auto-join!")
                emitHostGroupInfo(mgr, ch, attempt = 0)
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                if (reason == WifiP2pManager.BUSY && !retried) {
                    mainHandler.postDelayed({
                        if (isHost) {
                            createHostGroup(mgr, ch, retried = true, onResult = onResult)
                        }
                    }, 700)
                    return
                }
                val hint = when (reason) {
                    WifiP2pManager.P2P_UNSUPPORTED -> "Wi-Fi Direct not supported"
                    WifiP2pManager.BUSY -> "Wi-Fi Direct radio is busy"
                    else -> "Group error code=$reason"
                }
                emitState("hosting_warning", "$hint (TCP server listening)")
                emitHostGroupInfo(mgr, ch, attempt = 0)
                onResult(true, null)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun emitHostGroupInfo(mgr: WifiP2pManager, ch: WifiP2pManager.Channel, attempt: Int) {
        mgr.requestGroupInfo(ch) { group: WifiP2pGroup? ->
            val ssid = group?.networkName.orEmpty()
            val psk = group?.passphrase.orEmpty()
            if (ssid.isNotEmpty() && psk.isNotEmpty()) {
                emitEvent(
                    mapOf(
                        "type" to "host_info",
                        "transport" to "wifi_direct",
                        "ssid" to ssid,
                        "psk" to psk,
                        "ip" to lastGroupIp,
                        "port" to port,
                        "hotspot" to false,
                    )
                )
            } else if (attempt < 5 && isHost && !hotspotActive) {
                mainHandler.postDelayed({
                    emitHostGroupInfo(mgr, ch, attempt + 1)
                }, 600)
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun startDiscovery(onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not supported on this device.")
            return
        }
        if (!isWifiEnabled()) {
            onResult(false, "Wi-Fi is turned off. Turn on Wi-Fi to scan nearby hosts.")
            return
        }
        val mgr = manager ?: run {
            onResult(false, "Wi-Fi Direct manager unavailable.")
            return
        }
        val ch = channel ?: run {
            onResult(false, "Wi-Fi Direct channel unavailable.")
            return
        }

        isHost = false
        serviceLabels.clear()
        serviceRooms.clear()

        mgr.setDnsSdResponseListeners(
            ch,
            { instanceName, _, srcDevice ->
                if (instanceName.contains("Imposter", ignoreCase = true)) {
                    discoveredDevices[srcDevice.deviceAddress] = srcDevice
                    emitPeerList()
                }
            },
            { _, record, srcDevice ->
                if (record["app"] == "imposter-party") {
                    val room = record["room"].orEmpty().uppercase()
                    val host = record["host"].orEmpty()
                    val label = if (room.isNotEmpty() && host.isNotEmpty()) {
                        "Imposter: $host ($room)"
                    } else if (room.isNotEmpty()) {
                        "Imposter Room $room"
                    } else {
                        "Imposter Party Host"
                    }
                    serviceLabels[srcDevice.deviceAddress] = label
                    if (room.isNotEmpty()) {
                        serviceRooms[srcDevice.deviceAddress] = room
                    }
                    discoveredDevices[srcDevice.deviceAddress] = srcDevice
                    emitPeerList()
                }
            },
        )

        val request = WifiP2pDnsSdServiceRequest.newInstance()
        activeServiceRequest = request
        mgr.clearServiceRequests(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                mgr.addServiceRequest(ch, request, null)
                mgr.discoverServices(ch, null)
            }

            override fun onFailure(reason: Int) {
                mgr.addServiceRequest(ch, request, null)
                mgr.discoverServices(ch, null)
            }
        })

        mgr.discoverPeers(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("discovering", "Scanning Wi-Fi Direct hosts...")
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                val hint = when (reason) {
                    WifiP2pManager.P2P_UNSUPPORTED -> "Wi-Fi Direct not supported"
                    WifiP2pManager.BUSY -> "Wi-Fi radio busy, retrying shortly"
                    else -> "Wi-Fi Direct error code=$reason (ensure Wi-Fi & Location are ON)"
                }
                onResult(false, hint)
            }
        })
    }

    /**
     * Direct QR join for Android 10+ (API 29+): connects straight to the host's
     * Local-Only Hotspot or Wi-Fi Direct group using `WifiNetworkSpecifier`,
     * discovers the exact gateway/DHCP server IP from `LinkProperties`, and
     * binds the TCP socket to that `Network` so 5G cellular never intercepts it.
     */
    @SuppressLint("MissingPermission")
    fun connectByCredentials(
        ssid: String,
        psk: String,
        hostIp: String,
        targetPort: Int,
        onResult: (Boolean, String?) -> Unit,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            onResult(false, "Instant QR Wi-Fi join requires Android 10 or newer.")
            return
        }
        val cm = connectivityManager
        if (cm == null) {
            onResult(false, "Connectivity service unavailable.")
            return
        }
        if (!isWifiEnabled()) {
            onResult(false, "Wi-Fi is turned off. Turn on Wi-Fi and tap Retry.")
            return
        }

        ensureInitialized()
        isHost = false
        port = targetPort
        releaseNetworkCallback()

        val completed = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (completed.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }

        val specifier = WifiNetworkSpecifier.Builder()
            .setSsid(ssid)
            .setWpa2Passphrase(psk)
            .build()

        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier)
            .build()

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                activeNetwork = network
                val candidates = resolveCandidateHostIps(cm, network, hostIp)
                emitState("connecting", "Wi-Fi connected! Entering lobby...", "host")
                connectClientSocketWithRetry(candidates, "host", network = network)
                finish(true, null)
            }

            override fun onUnavailable() {
                emitState(
                    "direct_connect_failed",
                    "Wi-Fi popup was cancelled or timed out. Tap Retry to connect again.",
                    "host",
                )
                finish(false, "Wi-Fi connection cancelled or timed out.")
            }

            override fun onLost(network: Network) {
                if (activeNetwork == network) {
                    activeNetwork = null
                    handleSocketClosed("host")
                }
            }
        }

        networkCallback = callback
        emitState("connecting", "Tap 'Connect' on the Android Wi-Fi popup...", "host")
        try {
            cm.requestNetwork(request, callback, 30000)
        } catch (e: Exception) {
            releaseNetworkCallback()
            val msg = e.message ?: "Could not request host Wi-Fi network."
            emitState("direct_connect_failed", msg, "host")
            finish(false, msg)
        }
    }

    private fun resolveCandidateHostIps(
        cm: ConnectivityManager,
        network: Network,
        qrHostIp: String,
    ): List<String> {
        val list = mutableListOf<String>()
        val lp: LinkProperties? = runCatching { cm.getLinkProperties(network) }.getOrNull()
        if (lp != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                lp.dhcpServerAddress?.hostAddress?.takeIf { it.isNotBlank() }?.let { list.add(it) }
            }
            for (route in lp.routes) {
                if (route.isDefaultRoute) {
                    val gw = route.gateway?.hostAddress
                    if (!gw.isNullOrBlank() && gw != "0.0.0.0") {
                        list.add(gw)
                    }
                }
            }
        }
        if (qrHostIp.isNotBlank()) list.add(qrHostIp)
        list.add(DEFAULT_HOTSPOT_IP)
        list.add(DEFAULT_GO_IP)
        return list.distinct()
    }

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not initialized.")
            return
        }
        val mgr = manager ?: run {
            onResult(false, "Wi-Fi Direct manager unavailable.")
            return
        }
        val ch = channel ?: run {
            onResult(false, "Wi-Fi Direct channel unavailable.")
            return
        }

        isHost = false
        pendingClientBytes.clear()

        mgr.requestConnectionInfo(ch) { info: WifiP2pInfo? ->
            if (info != null && info.groupFormed && !info.isGroupOwner) {
                val hostIp = info.groupOwnerAddress?.hostAddress
                if (!hostIp.isNullOrBlank()) {
                    connectClientSocketWithRetry(listOf(hostIp, DEFAULT_GO_IP), peerId, network = activeNetwork)
                    onResult(true, null)
                    return@requestConnectionInfo
                }
            }
            val config = WifiP2pConfig().apply {
                deviceAddress = peerId
                groupOwnerIntent = 0
            }
            mgr.connect(ch, config, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    emitState("connecting", "Connecting via Wi-Fi Direct...", peerId)
                    onResult(true, null)
                }

                override fun onFailure(reason: Int) {
                    onResult(false, "Wi-Fi Direct connect failed (code=$reason)")
                }
            })
        }
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        executor.execute {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || socket.isClosed || !socket.isConnected) {
                    pendingClientBytes.add(bytes)
                    return@execute
                }
                try {
                    val out = BufferedOutputStream(socket.getOutputStream())
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed(peerId)
                }
                return@execute
            }

            val socket = hostPeerSockets[peerId]
            if (socket == null || socket.isClosed) return@execute
            try {
                val out = BufferedOutputStream(socket.getOutputStream())
                out.write(bytes)
                out.flush()
            } catch (_: Exception) {
                handleSocketClosed(peerId)
            }
        }
    }

    fun broadcast(bytes: ByteArray) {
        executor.execute {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || socket.isClosed || !socket.isConnected) {
                    pendingClientBytes.add(bytes)
                    return@execute
                }
                try {
                    val out = BufferedOutputStream(socket.getOutputStream())
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed("host")
                }
                return@execute
            }
            for ((peerId, socket) in hostPeerSockets.entries) {
                if (socket.isClosed) continue
                try {
                    val out = BufferedOutputStream(socket.getOutputStream())
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed(peerId)
                }
            }
        }
    }

    private fun startHostSocketServer() {
        if (serverSocket != null && serverSocket?.isClosed == false) return
        executor.execute {
            try {
                val server = ServerSocket(port)
                server.reuseAddress = true
                serverSocket = server
                emitState("server_ready", "Game lobby open — waiting for players")
                while (!server.isClosed) {
                    val socket = server.accept()
                    runCatching { socket.tcpNoDelay = true }
                    val peerId = socket.inetAddress.hostAddress ?: "peer-${socket.port}"
                    hostPeerSockets[peerId] = socket
                    emitState("peer_connected", "Player joined!", peerId)
                    readLoop(peerId, socket)
                }
            } catch (e: Exception) {
                if (serverSocket?.isClosed == false) {
                    emitState("error", e.message ?: "TCP server error")
                }
            }
        }
    }

    private fun connectClientSocketWithRetry(
        candidateIps: List<String>,
        peerId: String,
        network: Network?,
    ) {
        executor.execute {
            if (clientSocket != null && clientSocket?.isClosed == false && clientSocket?.isConnected == true) {
                return@execute
            }
            var lastError: Exception? = null
            for (round in 1..6) {
                for (hostIp in candidateIps) {
                    try {
                        val socket = network?.socketFactory?.createSocket() ?: Socket()
                        socket.connect(InetSocketAddress(hostIp, port), 1800)
                        runCatching { socket.tcpNoDelay = true }
                        clientSocket = socket
                        flushPendingClientBytes(socket)
                        emitState("connected", "Connected to host!", peerId)
                        readLoop(peerId, socket)
                        return@execute
                    } catch (e: Exception) {
                        lastError = e
                    }
                }
                emitState("connecting", "Joining host lobby (attempt $round/6)...", peerId)
                runCatching { Thread.sleep(450) }
            }
            emitState("error", lastError?.message ?: "Could not reach host lobby socket.", peerId)
        }
    }

    private fun flushPendingClientBytes(socket: Socket) {
        try {
            val out = BufferedOutputStream(socket.getOutputStream())
            while (true) {
                val next = pendingClientBytes.poll() ?: break
                out.write(next)
            }
            out.flush()
        } catch (_: Exception) {
            // Read loop handles disconnect cleanup.
        }
    }

    private fun readLoop(peerId: String, socket: Socket) {
        executor.execute {
            val buffer = ByteArray(8192)
            try {
                val input = BufferedInputStream(socket.getInputStream())
                while (!socket.isClosed) {
                    val count = input.read(buffer)
                    if (count <= 0) break
                    val chunk = buffer.copyOf(count)
                    emitEvent(
                        mapOf(
                            "type" to "data",
                            "transport" to "wifi_direct",
                            "peerId" to peerId,
                            "bytes" to chunk,
                        )
                    )
                }
            } catch (_: Exception) {
                // Socket closed / disconnected.
            } finally {
                handleSocketClosed(peerId)
            }
        }
    }

    private fun handleSocketClosed(peerId: String) {
        hostPeerSockets.remove(peerId)?.close()
        if (!isHost) {
            clientSocket?.close()
            clientSocket = null
            emitState("disconnected", "Disconnected from host", peerId)
        } else {
            emitState("peer_disconnected", "Peer disconnected", peerId)
        }
    }

    @SuppressLint("MissingPermission")
    private fun emitPeerList() {
        val list = discoveredDevices.values.map { device ->
            val isImposter = serviceLabels.containsKey(device.deviceAddress)
            val friendlyName = serviceLabels[device.deviceAddress]
                ?: device.deviceName?.takeIf { it.isNotBlank() }
                ?: device.deviceAddress
            mapOf(
                "id" to device.deviceAddress,
                "name" to friendlyName,
                "transport" to "wifi_direct",
                "connected" to (device.status == WifiP2pDevice.CONNECTED),
                "isImposterHost" to isImposter,
                "roomCode" to serviceRooms[device.deviceAddress].orEmpty(),
            )
        }.sortedByDescending { (it["isImposterHost"] as Boolean) }

        emitEvent(
            mapOf(
                "type" to "peers",
                "transport" to "wifi_direct",
                "peers" to list,
            )
        )
    }

    private fun stopHotspotOnly() {
        hotspotActive = false
        runCatching { hotspotReservation?.close() }
        hotspotReservation = null
    }

    private fun releaseNetworkCallback() {
        val cb = networkCallback
        if (cb != null) {
            runCatching { connectivityManager?.unregisterNetworkCallback(cb) }
            networkCallback = null
        }
        activeNetwork = null
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        try {
            isHost = false
            pendingClientBytes.clear()
            serverSocket?.close()
            serverSocket = null
            clientSocket?.close()
            clientSocket = null
            hostPeerSockets.values.forEach { runCatching { it.close() } }
            hostPeerSockets.clear()
            releaseNetworkCallback()
            stopHotspotOnly()
            val mgr = manager
            val ch = channel
            if (mgr != null && ch != null) {
                val svc = activeServiceInfo
                if (svc != null) {
                    runCatching { mgr.removeLocalService(ch, svc, null) }
                    activeServiceInfo = null
                }
                val req = activeServiceRequest
                if (req != null) {
                    runCatching { mgr.removeServiceRequest(ch, req, null) }
                    activeServiceRequest = null
                }
                runCatching { mgr.removeGroup(ch, null) }
            }
            if (receiverRegistered) {
                runCatching { context.unregisterReceiver(receiver) }
                receiverRegistered = false
            }
        } catch (_: Exception) {
            // Safe cleanup.
        }
    }

    private fun emitState(state: String, detail: String = "", peerId: String? = null) {
        emitEvent(
            mapOf(
                "type" to "state",
                "transport" to "wifi_direct",
                "state" to state,
                "detail" to detail,
                "peerId" to peerId,
            )
        )
    }
}
