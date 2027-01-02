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
import java.util.concurrent.atomic.AtomicInteger

/**
 * Native Android instant-join Wi-Fi transport manager.
 *
 * Host mode (automatic priority order for zero-hassle QR joining):
 *   1. Local-Only Hotspot (`WifiManager.startLocalOnlyHotspot`, Android 8+)
 *      Creates a real portable Wi-Fi AP (supports 6-15+ phones, works with
 *      zero router and zero Wi-Fi Direct quirks) and emits SSID, passphrase,
 *      and detected AP IP into the live Lobby QR code.
 *   2. Wi-Fi Direct Group Owner (`WifiP2pManager.createGroup`) fallback
 *      if LocalOnlyHotspot is unavailable, busy, or times out.
 *   In both cases, a single TCP ServerSocket listens on 0.0.0.0:<port>.
 *
 * Client mode:
 *   - Scans QR → Android 10+ `WifiNetworkSpecifier` joins host's Wi-Fi AP with
 *     a single native "Connect" popup.
 *   - Reads `LinkProperties.dhcpServerAddress` / default gateway from both
 *     `onAvailable` and `onLinkPropertiesChanged` so Samsung/Pixel dynamic
 *     subnets always resolve.
 *   - Binds TCP socket strictly to that `Network` (`network.socketFactory`) so
 *     5G mobile data never intercepts local game traffic.
 *   - Serializes outgoing writes on a single-thread executor to guarantee FIFO
 *     packet ordering and prevent frame interleaving.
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
        private const val MAX_PENDING_PACKETS = 256
        private const val HOTSPOT_TIMEOUT_MS = 10000L
        private const val MAX_SSID_UTF8_BYTES = 32
        private const val MIN_WPA_PSK_LEN = 8
        private const val MAX_WPA_PSK_LEN = 63

        private val EXCLUDED_IFACE_PREFIXES = listOf(
            "rmnet", "ccmni", "tun", "ppp", "pdp", "dummy", "sit", "ip6", "lo", "clat",
        )
        private val AP_IFACE_PREFIXES = listOf("ap", "swlan", "softap", "p2p")
    }

    private val manager: WifiP2pManager? =
        context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    private val wifiManager: WifiManager? =
        context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val connectivityManager: ConnectivityManager? =
        context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var channel: WifiP2pManager.Channel? = null
    @Volatile
    private var receiverRegistered = false
    private val executor = Executors.newCachedThreadPool()
    private val writeExecutor = Executors.newSingleThreadExecutor()

    private val hostGeneration = AtomicInteger(0)
    private val connectGeneration = AtomicInteger(0)
    private val serverStarting = AtomicBoolean(false)
    @Volatile
    private var pendingHostFinish: ((Boolean, String?) -> Unit)? = null

    private fun runIo(task: () -> Unit): Boolean {
        if (executor.isShutdown) return false
        return runCatching { executor.execute(task) }.isSuccess
    }

    private fun runWrite(task: () -> Unit): Boolean {
        if (writeExecutor.isShutdown) return false
        return runCatching { writeExecutor.execute(task) }.isSuccess
    }

    private fun cancelPendingHost() {
        val pending = pendingHostFinish
        pendingHostFinish = null
        pending?.invoke(false, "Hosting cancelled.")
    }

    @Volatile
    private var isHost = false
    @Volatile
    private var port = 45678
    @Volatile
    private var lastGroupIp: String = DEFAULT_HOTSPOT_IP
    @Volatile
    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    @Volatile
    private var hotspotActive = false
    @Volatile
    private var serverSocket: ServerSocket? = null
    @Volatile
    private var clientSocket: Socket? = null
    @Volatile
    private var activeNetwork: Network? = null
    @Volatile
    private var activeLinkProperties: LinkProperties? = null
    @Volatile
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val hostPeerSockets = ConcurrentHashMap<String, Socket>()
    private val discoveredDevices = ConcurrentHashMap<String, WifiP2pDevice>()
    private val serviceLabels = ConcurrentHashMap<String, String>()
    private val serviceRooms = ConcurrentHashMap<String, String>()
    private val pendingClientBytes = ConcurrentLinkedQueue<ByteArray>()
    @Volatile
    private var activeServiceInfo: WifiP2pDnsSdServiceInfo? = null
    @Volatile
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
                            val gen = hostGeneration.get()
                            startHostSocketServer(gen)
                            if (!hotspotActive && isHost) {
                                emitHostGroupInfo(mgr, ch, attempt = 0, gen = gen)
                            }
                        } else if (activeNetwork == null) {
                            val hostAddress = info.groupOwnerAddress?.hostAddress ?: DEFAULT_GO_IP
                            val p2pNetwork = findP2pNetwork()
                            val gen = connectGeneration.get()
                            connectClientSocketWithRetry(
                                qrHostIp = hostAddress,
                                fallbackIps = listOf(hostAddress, DEFAULT_GO_IP),
                                peerId = "host",
                                network = p2pNetwork,
                                gen = gen,
                            )
                        }
                    }
                }
            }
        }
    }

    fun isSupported(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O ||
            (manager != null && context.packageManager.hasSystemFeature("android.hardware.wifi.direct"))

    fun isWifiEnabled(): Boolean = runCatching { wifiManager?.isWifiEnabled == true }.getOrDefault(false)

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
        if (targetPort !in 1..65535) {
            onResult(false, "Invalid server port: $targetPort")
            return
        }
        val gen = hostGeneration.incrementAndGet()
        connectGeneration.incrementAndGet()
        mainHandler.removeCallbacksAndMessages(null)
        cancelPendingHost()
        releaseNetworkCallback()
        stopHotspotOnly()

        port = targetPort
        isHost = true
        pendingClientBytes.clear()
        startHostSocketServer(gen)

        val completed = AtomicBoolean(false)
        val fellBack = AtomicBoolean(false)
        lateinit var finish: (Boolean, String?) -> Unit
        finish = { ok, err ->
            if (completed.compareAndSet(false, true)) {
                if (pendingHostFinish === finish) {
                    pendingHostFinish = null
                }
                onResult(ok, err)
            }
        }
        pendingHostFinish = finish

        // Preferred path on Android 8+: Local-Only Hotspot (true SoftAP for instant QR join).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && wifiManager != null) {
            mainHandler.postDelayed({
                if (gen == hostGeneration.get() && isHost && !hotspotActive && !completed.get()) {
                    if (fellBack.compareAndSet(false, true)) {
                        fallbackHostWifiDirect(roomCode, hostName, gen, finish)
                    }
                }
            }, HOTSPOT_TIMEOUT_MS)

            try {
                wifiManager.startLocalOnlyHotspot(
                    object : WifiManager.LocalOnlyHotspotCallback() {
                        override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                            if (!isHost || gen != hostGeneration.get() || fellBack.get()) {
                                runCatching { reservation.close() }
                                if (gen == hostGeneration.get() && !fellBack.get()) {
                                    finish(false, "Hotspot startup cancelled.")
                                }
                                return
                            }
                            hotspotReservation = reservation
                            hotspotActive = true
                            val (ssid, psk) = extractHotspotCredentials(reservation)
                            if (ssid.isNotEmpty() && psk.isNotEmpty()) {
                                lastGroupIp = findBestHotspotIp(apOnly = true) ?: DEFAULT_HOTSPOT_IP
                                emitState("hosting", "Hotspot ready — friends scan the QR to auto-join!")
                                emitHotspotHostInfo(ssid, psk, attempt = 0, gen = gen)
                                finish(true, null)
                            } else if (fellBack.compareAndSet(false, true)) {
                                stopHotspotOnly()
                                fallbackHostWifiDirect(roomCode, hostName, gen, finish)
                            }
                        }

                        override fun onStopped() {
                            if (gen == hostGeneration.get()) {
                                hotspotActive = false
                                hotspotReservation = null
                            }
                        }

                        override fun onFailed(reason: Int) {
                            if (gen != hostGeneration.get()) return
                            hotspotActive = false
                            hotspotReservation = null
                            if (isHost && fellBack.compareAndSet(false, true)) {
                                // Fall back cleanly to Wi-Fi Direct group (e.g. if personal hotspot is already ON).
                                fallbackHostWifiDirect(roomCode, hostName, gen, finish)
                            }
                        }
                    },
                    mainHandler,
                )
                return
            } catch (_: Exception) {
                // Permission missing or OEM quirk -> fall back to Wi-Fi Direct below.
            }
        }

        if (fellBack.compareAndSet(false, true)) {
            fallbackHostWifiDirect(roomCode, hostName, gen, finish)
        }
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

    private fun emitHotspotHostInfo(ssid: String, psk: String, attempt: Int, gen: Int) {
        if (!hotspotActive || !isHost || gen != hostGeneration.get()) return
        val detectedAp = findBestHotspotIp(apOnly = true)
        val ipToEmit = detectedAp ?: lastGroupIp.ifBlank { DEFAULT_HOTSPOT_IP }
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
        if (detectedAp == null && attempt < 6 && hotspotActive && isHost && gen == hostGeneration.get()) {
            mainHandler.postDelayed({
                emitHotspotHostInfo(ssid, psk, attempt + 1, gen)
            }, 400)
        }
    }

    private fun findBestHotspotIp(apOnly: Boolean = false): String? {
        return try {
            val interfaces = Collections.list(NetworkInterface.getNetworkInterfaces())
            var fallbackSiteLocal: String? = null
            for (nif in interfaces) {
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name.lowercase()
                if (EXCLUDED_IFACE_PREFIXES.any { name.startsWith(it) }) continue
                val isApInterface = AP_IFACE_PREFIXES.any { name.startsWith(it) } ||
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
                    if (!apOnly && fallbackSiteLocal == null && addr.isSiteLocalAddress) {
                        fallbackSiteLocal = host
                    }
                }
            }
            if (apOnly) null else fallbackSiteLocal
        } catch (_: Exception) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun findP2pNetwork(): Network? {
        val cm = connectivityManager ?: return null
        return runCatching {
            cm.allNetworks.firstOrNull { net ->
                val ifName = cm.getLinkProperties(net)?.interfaceName?.lowercase().orEmpty()
                ifName.startsWith("p2p")
            }
        }.getOrNull()
    }

    @SuppressLint("MissingPermission")
    private fun fallbackHostWifiDirect(
        roomCode: String,
        hostName: String,
        gen: Int,
        onResult: (Boolean, String?) -> Unit,
    ) {
        if (!isHost || gen != hostGeneration.get()) {
            onResult(false, "Hosting cancelled.")
            return
        }
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi hotspot / Wi-Fi Direct is not supported on this device.")
            return
        }
        if (!isWifiEnabled()) {
            // Only accept an actual AP/SoftAP interface when Wi-Fi STA is OFF (never cellular 10.x.x.x).
            val apIp = findBestHotspotIp(apOnly = true)
            if (apIp != null) {
                emitState("hosting", "Lobby listening on $apIp:$port")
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
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, gen, onResult)
            }

            override fun onFailure(reason: Int) {
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, gen, onResult)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun registerHostServiceAndGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        roomCode: String,
        hostName: String,
        gen: Int,
        onResult: (Boolean, String?) -> Unit,
    ) {
        if (!isHost || gen != hostGeneration.get()) {
            onResult(false, "Hosting cancelled.")
            return
        }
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
                if (gen == hostGeneration.get()) {
                    emitState("service_advertised", "Advertising room $roomCode")
                }
            }

            override fun onFailure(reason: Int) {
                if (gen == hostGeneration.get()) {
                    emitState("service_warning", "Local service code=$reason")
                }
            }
        })

        mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                createHostGroup(mgr, ch, retried = false, gen = gen, onResult = onResult)
            }

            override fun onFailure(reason: Int) {
                createHostGroup(mgr, ch, retried = false, gen = gen, onResult = onResult)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun createHostGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        retried: Boolean,
        gen: Int,
        onResult: (Boolean, String?) -> Unit,
    ) {
        if (!isHost || gen != hostGeneration.get()) {
            onResult(false, "Hosting cancelled.")
            return
        }
        mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                if (!isHost || gen != hostGeneration.get()) {
                    onResult(false, "Hosting cancelled.")
                    return
                }
                emitState("hosting", "Wi-Fi Direct ready — friends scan the QR to auto-join!")
                emitHostGroupInfo(mgr, ch, attempt = 0, gen = gen)
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                if (!isHost || gen != hostGeneration.get()) {
                    onResult(false, "Hosting cancelled.")
                    return
                }
                if (reason == WifiP2pManager.BUSY && !retried) {
                    mainHandler.postDelayed({
                        if (isHost && gen == hostGeneration.get()) {
                            createHostGroup(mgr, ch, retried = true, gen = gen, onResult = onResult)
                        } else {
                            onResult(false, "Hosting cancelled.")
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
                emitHostGroupInfo(mgr, ch, attempt = 0, gen = gen)
                onResult(true, null)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun emitHostGroupInfo(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        attempt: Int,
        gen: Int,
    ) {
        if (!isHost || hotspotActive || gen != hostGeneration.get()) return
        mgr.requestGroupInfo(ch) { group: WifiP2pGroup? ->
            if (!isHost || hotspotActive || gen != hostGeneration.get()) return@requestGroupInfo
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
            } else if (attempt < 5 && isHost && !hotspotActive && gen == hostGeneration.get()) {
                mainHandler.postDelayed({
                    emitHostGroupInfo(mgr, ch, attempt + 1, gen)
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

        hostGeneration.incrementAndGet()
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
        val startServiceDiscovery = {
            mgr.addServiceRequest(ch, request, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    mgr.discoverServices(ch, object : WifiP2pManager.ActionListener {
                        override fun onSuccess() {
                            // DNS-SD active alongside peer discovery.
                        }

                        override fun onFailure(reason: Int) {
                            emitState("service_warning", "DNS-SD discovery code=$reason")
                        }
                    })
                }

                override fun onFailure(reason: Int) {
                    emitState("service_warning", "Service request code=$reason")
                }
            })
        }
        mgr.clearServiceRequests(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                startServiceDiscovery()
            }

            override fun onFailure(reason: Int) {
                startServiceDiscovery()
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
        val cleanSsid = ssid.trim()
        val ssidBytes = cleanSsid.toByteArray(Charsets.UTF_8)
        if (cleanSsid.isEmpty() || ssidBytes.size > MAX_SSID_UTF8_BYTES) {
            val msg = "Invalid Wi-Fi network name in QR code."
            emitState("direct_connect_failed", msg, "host")
            onResult(false, msg)
            return
        }
        if (psk.length !in MIN_WPA_PSK_LEN..MAX_WPA_PSK_LEN) {
            val msg = "Invalid Wi-Fi passphrase in QR code."
            emitState("direct_connect_failed", msg, "host")
            onResult(false, msg)
            return
        }
        if (targetPort !in 1..65535) {
            val msg = "Invalid host port in QR code."
            emitState("direct_connect_failed", msg, "host")
            onResult(false, msg)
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
        hostGeneration.incrementAndGet()
        val gen = connectGeneration.incrementAndGet()
        isHost = false
        port = targetPort
        pendingClientBytes.clear()
        releaseNetworkCallback()

        val completed = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (completed.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }

        val request: NetworkRequest = try {
            val specifier = WifiNetworkSpecifier.Builder()
                .setSsid(cleanSsid)
                .setWpa2Passphrase(psk)
                .build()

            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specifier)
                .build()
        } catch (e: Exception) {
            val msg = e.message ?: "Invalid Wi-Fi credentials in QR code."
            emitState("direct_connect_failed", msg, "host")
            finish(false, msg)
            return
        }

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (gen != connectGeneration.get() || isHost) {
                    runCatching { cm.unregisterNetworkCallback(this) }
                    finish(false, "Connection cancelled.")
                    return
                }
                activeNetwork = network
                activeLinkProperties = runCatching { cm.getLinkProperties(network) }.getOrNull()
                val candidates = resolveCandidateHostIps(cm, network, hostIp)
                emitState("connecting", "Wi-Fi connected! Entering lobby...", "host")
                connectClientSocketWithRetry(
                    qrHostIp = hostIp,
                    fallbackIps = candidates,
                    peerId = "host",
                    network = network,
                    gen = gen,
                )
                finish(true, null)
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                if (gen == connectGeneration.get() && activeNetwork == network) {
                    activeLinkProperties = linkProperties
                }
            }

            override fun onUnavailable() {
                if (gen != connectGeneration.get()) return
                releaseNetworkCallback()
                emitState(
                    "direct_connect_failed",
                    "Wi-Fi popup was cancelled or timed out. Tap Retry to connect again.",
                    "host",
                )
                finish(false, "Wi-Fi connection cancelled or timed out.")
            }

            override fun onLost(network: Network) {
                if (activeNetwork == network) {
                    connectGeneration.incrementAndGet()
                    activeNetwork = null
                    activeLinkProperties = null
                    handleSocketClosed("host", clientSocket)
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
        cm: ConnectivityManager?,
        network: Network?,
        qrHostIp: String,
    ): List<String> {
        val list = mutableListOf<String>()
        val lp: LinkProperties? = if (network != null) {
            activeLinkProperties ?: cm?.let { runCatching { it.getLinkProperties(network) }.getOrNull() }
        } else {
            null
        }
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

        hostGeneration.incrementAndGet()
        val gen = connectGeneration.incrementAndGet()
        isHost = false
        pendingClientBytes.clear()

        mgr.requestConnectionInfo(ch) { info: WifiP2pInfo? ->
            if (gen != connectGeneration.get() || isHost) {
                onResult(false, "Connection cancelled.")
                return@requestConnectionInfo
            }
            if (info != null && info.groupFormed && !info.isGroupOwner) {
                val hostIp = info.groupOwnerAddress?.hostAddress
                if (!hostIp.isNullOrBlank()) {
                    val net = activeNetwork ?: findP2pNetwork()
                    connectClientSocketWithRetry(
                        qrHostIp = hostIp,
                        fallbackIps = listOf(hostIp, DEFAULT_GO_IP),
                        peerId = peerId,
                        network = net,
                        gen = gen,
                    )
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
                    if (gen == connectGeneration.get()) {
                        emitState("connecting", "Connecting via Wi-Fi Direct...", peerId)
                    }
                    onResult(true, null)
                }

                override fun onFailure(reason: Int) {
                    onResult(false, "Wi-Fi Direct connect failed (code=$reason)")
                }
            })
        }
    }

    private fun enqueuePendingClientBytes(bytes: ByteArray) {
        while (pendingClientBytes.size >= MAX_PENDING_PACKETS) {
            pendingClientBytes.poll() ?: break
        }
        pendingClientBytes.add(bytes)
    }

    private fun flushPendingLocked(socket: Socket) {
        val out = socket.getOutputStream()
        var wrote = false
        while (true) {
            val next = pendingClientBytes.poll() ?: break
            out.write(next)
            wrote = true
        }
        if (wrote) {
            out.flush()
        }
    }

    private fun writePacket(socket: Socket, bytes: ByteArray, flushPending: Boolean) {
        synchronized(socket) {
            if (flushPending) {
                flushPendingLocked(socket)
            }
            val out = socket.getOutputStream()
            out.write(bytes)
            out.flush()
        }
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        runWrite {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || socket.isClosed || !socket.isConnected) {
                    enqueuePendingClientBytes(bytes)
                    return@runWrite
                }
                try {
                    writePacket(socket, bytes, flushPending = true)
                } catch (_: Exception) {
                    handleSocketClosed(peerId, socket)
                }
                return@runWrite
            }

            val socket = hostPeerSockets[peerId]
            if (socket == null || socket.isClosed) return@runWrite
            try {
                writePacket(socket, bytes, flushPending = false)
            } catch (_: Exception) {
                handleSocketClosed(peerId, socket)
            }
        }
    }

    fun broadcast(bytes: ByteArray) {
        runWrite {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || socket.isClosed || !socket.isConnected) {
                    enqueuePendingClientBytes(bytes)
                    return@runWrite
                }
                try {
                    writePacket(socket, bytes, flushPending = true)
                } catch (_: Exception) {
                    handleSocketClosed("host", socket)
                }
                return@runWrite
            }
            for ((peerId, socket) in hostPeerSockets.entries.toList()) {
                if (socket.isClosed) continue
                try {
                    writePacket(socket, bytes, flushPending = false)
                } catch (_: Exception) {
                    runCatching { handleSocketClosed(peerId, socket) }
                }
            }
        }
    }

    private fun startHostSocketServer(gen: Int) {
        if (serverSocket != null && serverSocket?.isClosed == false) return
        if (!serverStarting.compareAndSet(false, true)) return
        val started = runIo {
            var server: ServerSocket? = null
            try {
                val s = ServerSocket()
                s.reuseAddress = true
                s.bind(InetSocketAddress(port))
                server = s
                if (!isHost || gen != hostGeneration.get()) {
                    runCatching { s.close() }
                    return@runIo
                }
                serverSocket = s
                serverStarting.set(false)
                emitState("server_ready", "Game lobby open — waiting for players")
                while (!s.isClosed && isHost && gen == hostGeneration.get()) {
                    val socket = s.accept()
                    if (!isHost || gen != hostGeneration.get()) {
                        runCatching { socket.close() }
                        break
                    }
                    runCatching { socket.tcpNoDelay = true }
                    val peerId = socket.inetAddress?.hostAddress ?: "peer-${socket.port}"
                    val previous = hostPeerSockets.put(peerId, socket)
                    if (previous != null && previous !== socket) {
                        runCatching { previous.close() }
                    }
                    emitState("peer_connected", "Player joined!", peerId)
                    readLoop(peerId, socket, gen)
                }
            } catch (e: Exception) {
                val active = server
                if (isHost && gen == hostGeneration.get() && (active == null || !active.isClosed)) {
                    emitState("error", e.message ?: "TCP server error")
                }
            } finally {
                serverStarting.set(false)
                val active = server
                if (active != null) {
                    runCatching { active.close() }
                    if (serverSocket === active) {
                        serverSocket = null
                    }
                }
            }
        }
        if (!started) {
            serverStarting.set(false)
        }
    }

    private fun connectClientSocketWithRetry(
        qrHostIp: String,
        fallbackIps: List<String>,
        peerId: String,
        network: Network?,
        gen: Int,
    ) {
        runIo {
            if (isHost || gen != connectGeneration.get()) return@runIo
            if (clientSocket != null && clientSocket?.isClosed == false && clientSocket?.isConnected == true) {
                return@runIo
            }
            var lastError: Exception? = null
            for (round in 1..6) {
                if (isHost || gen != connectGeneration.get()) return@runIo
                val candidateIps = (resolveCandidateHostIps(connectivityManager, network, qrHostIp) + fallbackIps)
                    .distinct()
                for (hostIp in candidateIps) {
                    if (isHost || gen != connectGeneration.get()) return@runIo
                    var socket: Socket? = null
                    try {
                        val created = network?.socketFactory?.createSocket() ?: Socket()
                        socket = created
                        created.connect(InetSocketAddress(hostIp, port), 1800)
                        if (isHost || gen != connectGeneration.get()) {
                            runCatching { created.close() }
                            return@runIo
                        }
                        runCatching { created.tcpNoDelay = true }
                        val previous = clientSocket
                        if (previous != null && previous !== created) {
                            runCatching { previous.close() }
                        }
                        clientSocket = created
                        flushPendingClientBytes(created)
                        emitState("connected", "Connected to host!", peerId)
                        readLoop(peerId, created, gen)
                        return@runIo
                    } catch (e: Exception) {
                        runCatching { socket?.close() }
                        lastError = e
                    }
                }
                if (isHost || gen != connectGeneration.get()) return@runIo
                emitState("connecting", "Joining host lobby (attempt $round/6)...", peerId)
                runCatching { Thread.sleep(450) }
            }
            if (!isHost && gen == connectGeneration.get()) {
                emitState("error", lastError?.message ?: "Could not reach host lobby socket.", peerId)
            }
        }
    }

    private fun flushPendingClientBytes(socket: Socket) {
        runWrite {
            try {
                synchronized(socket) {
                    flushPendingLocked(socket)
                }
            } catch (_: Exception) {
                // Read loop handles disconnect cleanup.
            }
        }
    }

    private fun readLoop(peerId: String, socket: Socket, gen: Int) {
        runIo {
            val buffer = ByteArray(8192)
            try {
                val input = BufferedInputStream(socket.getInputStream())
                while (!socket.isClosed) {
                    val activeGen = if (isHost) hostGeneration.get() else connectGeneration.get()
                    if (activeGen != gen) break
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
                handleSocketClosed(peerId, socket)
            }
        }
    }

    private fun handleSocketClosed(peerId: String, socket: Socket? = null) {
        if (socket != null) {
            runCatching { socket.close() }
        }
        val removedHostPeer = if (socket != null) {
            hostPeerSockets.remove(peerId, socket)
        } else {
            val old = hostPeerSockets.remove(peerId)
            runCatching { old?.close() }
            old != null
        }

        if (!isHost) {
            val wasActiveClient = socket == null || clientSocket === socket
            if (wasActiveClient) {
                val current = clientSocket
                if (current != null) {
                    clientSocket = null
                    runCatching { current.close() }
                    emitState("disconnected", "Disconnected from host", peerId)
                }
            }
        } else if (removedHostPeer) {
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
        val reservation = hotspotReservation
        hotspotReservation = null
        if (reservation != null) {
            runCatching { reservation.close() }
        }
    }

    private fun releaseNetworkCallback() {
        val cb = networkCallback
        networkCallback = null
        if (cb != null) {
            runCatching { connectivityManager?.unregisterNetworkCallback(cb) }
        }
        activeNetwork = null
        activeLinkProperties = null
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        hostGeneration.incrementAndGet()
        connectGeneration.incrementAndGet()
        mainHandler.removeCallbacksAndMessages(null)
        isHost = false
        cancelPendingHost()
        serverStarting.set(false)
        pendingClientBytes.clear()
        runCatching { serverSocket?.close() }
        serverSocket = null
        runCatching { clientSocket?.close() }
        clientSocket = null
        hostPeerSockets.values.forEach { runCatching { it.close() } }
        hostPeerSockets.clear()
        serviceLabels.clear()
        serviceRooms.clear()
        discoveredDevices.clear()
        releaseNetworkCallback()
        stopHotspotOnly()
        val mgr = manager
        val ch = channel
        if (mgr != null && ch != null) {
            runCatching { mgr.stopPeerDiscovery(ch, null) }
            runCatching { mgr.cancelConnect(ch, null) }
            val svc = activeServiceInfo
            activeServiceInfo = null
            if (svc != null) {
                runCatching { mgr.removeLocalService(ch, svc, null) }
            }
            val req = activeServiceRequest
            activeServiceRequest = null
            if (req != null) {
                runCatching { mgr.removeServiceRequest(ch, req, null) }
            }
            runCatching { mgr.removeGroup(ch, null) }
        }
        if (receiverRegistered) {
            runCatching { context.unregisterReceiver(receiver) }
            receiverRegistered = false
        }
    }

    fun dispose() {
        stop()
        runCatching { writeExecutor.shutdownNow() }
        runCatching { executor.shutdownNow() }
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
