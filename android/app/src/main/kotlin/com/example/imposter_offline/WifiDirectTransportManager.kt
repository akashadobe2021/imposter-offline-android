package com.example.imposter_offline

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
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
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native Android Wi-Fi Direct (P2P) + direct WifiNetworkSpecifier transport manager.
 *
 * Host mode:
 *   - Opens a multi-client TCP ServerSocket immediately.
 *   - Advertises a DNS-SD service (_imposter._tcp) containing room/host/port.
 *   - Creates a Wi-Fi Direct group and emits `host_info` (SSID, passphrase, IP, port)
 *     so the Lobby QR code lets guests join directly without P2P discovery delays.
 *
 * Client mode:
 *   - Supports direct QR credential join via Android 10+ WifiNetworkSpecifier
 *     with sockets explicitly bound to that Network (prevents 5G/cellular from
 *     hijacking 192.168.49.1).
 *   - Also supports DNS-SD peer discovery + classic WifiP2pManager.connect().
 */
class WifiDirectTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val SERVICE_INSTANCE = "ImposterParty"
        private const val SERVICE_REG_TYPE = "_imposter._tcp"
        private const val DEFAULT_GO_IP = "192.168.49.1"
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
    private var lastGroupIp: String = DEFAULT_GO_IP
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
                            emitHostGroupInfo(mgr, ch, attempt = 0)
                        } else if (activeNetwork == null) {
                            // Classic P2P client path (only when not already joined via WifiNetworkSpecifier).
                            val hostAddress = info.groupOwnerAddress?.hostAddress ?: DEFAULT_GO_IP
                            connectClientSocketWithRetry(hostAddress, "host", network = null)
                        }
                    }
                }
            }
        }
    }

    fun isSupported(): Boolean =
        manager != null && context.packageManager.hasSystemFeature("android.hardware.wifi.direct")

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
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not supported on this device.")
            return
        }
        if (!isWifiEnabled()) {
            onResult(false, "Wi-Fi is turned off. Turn on Wi-Fi to host nearby.")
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

        port = targetPort
        isHost = true
        lastGroupIp = DEFAULT_GO_IP
        pendingClientBytes.clear()
        startHostSocketServer()

        val completed = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (completed.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }

        // Clear stale local services before registering the new room.
        mgr.clearLocalServices(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, finish)
            }

            override fun onFailure(reason: Int) {
                registerHostServiceAndGroup(mgr, ch, roomCode, hostName, finish)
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
                emitState("hosting", "Wi-Fi Direct ready — waiting for players")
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
                // Still try reading an existing group in case one is already formed.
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
                    )
                )
            } else if (attempt < 5 && isHost) {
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
     * Direct QR join for Android 10+ (API 29+): requests the host's exact
     * Wi-Fi Direct SoftAP group by SSID & WPA2 passphrase, then connects the TCP
     * socket bound strictly to that Network so 5G cellular never intercepts it.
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
            onResult(false, "Direct QR Wi-Fi join requires Android 10 or newer.")
            return
        }
        val cm = connectivityManager
        if (cm == null) {
            onResult(false, "Connectivity service unavailable.")
            return
        }
        if (!isWifiEnabled()) {
            onResult(false, "Wi-Fi is turned off. Turn on Wi-Fi and try again.")
            return
        }

        ensureInitialized()
        isHost = false
        port = targetPort
        pendingClientBytes.clear()
        releaseNetworkCallback()

        val targetIp = hostIp.ifBlank { DEFAULT_GO_IP }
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
                emitState("connecting", "Wi-Fi linked! Opening game lobby...", "host")
                connectClientSocketWithRetry(targetIp, "host", network = network)
                finish(true, null)
            }

            override fun onUnavailable() {
                emitState(
                    "direct_connect_failed",
                    "Wi-Fi popup was cancelled or timed out. Tap Retry or try Bluetooth.",
                    "host",
                )
                finish(false, "Direct Wi-Fi connection declined or timed out.")
            }

            override fun onLost(network: Network) {
                if (activeNetwork == network) {
                    activeNetwork = null
                    handleSocketClosed("host")
                }
            }
        }

        networkCallback = callback
        emitState("connecting", "Tap 'Connect' on the Android Wi-Fi popup for $ssid...", "host")
        try {
            cm.requestNetwork(request, callback, 30000)
        } catch (e: Exception) {
            releaseNetworkCallback()
            val msg = e.message ?: "Could not request host Wi-Fi network."
            emitState("direct_connect_failed", msg, "host")
            finish(false, msg)
        }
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
                    connectClientSocketWithRetry(hostIp, peerId, network = activeNetwork)
                    onResult(true, null)
                    return@requestConnectionInfo
                }
            }
            val config = WifiP2pConfig().apply {
                deviceAddress = peerId
                groupOwnerIntent = 0 // Prefer the host phone staying Group Owner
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
                    emitState("peer_connected", "Player joined via Wi-Fi Direct", peerId)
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
        hostIp: String,
        peerId: String,
        network: Network?,
    ) {
        executor.execute {
            if (clientSocket != null && clientSocket?.isClosed == false && clientSocket?.isConnected == true) {
                return@execute
            }
            var lastError: Exception? = null
            for (attempt in 1..10) {
                try {
                    // Bind socket to the WifiNetworkSpecifier Network so cellular 5G does not intercept it.
                    val socket = network?.socketFactory?.createSocket() ?: Socket()
                    socket.connect(InetSocketAddress(hostIp, port), 3000)
                    runCatching { socket.tcpNoDelay = true }
                    clientSocket = socket
                    flushPendingClientBytes(socket)
                    emitState("connected", "Connected to host!", peerId)
                    readLoop(peerId, socket)
                    return@execute
                } catch (e: Exception) {
                    lastError = e
                    emitState("connecting", "Joining host lobby (attempt $attempt/10)...", peerId)
                    runCatching { Thread.sleep(500) }
                }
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
            pendingClientBytes.clear()
            serverSocket?.close()
            serverSocket = null
            clientSocket?.close()
            clientSocket = null
            hostPeerSockets.values.forEach { runCatching { it.close() } }
            hostPeerSockets.clear()
            releaseNetworkCallback()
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
                if (isHost) {
                    runCatching { mgr.removeGroup(ch, null) }
                }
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
