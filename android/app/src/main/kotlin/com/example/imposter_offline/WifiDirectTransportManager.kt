package com.example.imposter_offline

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.WifiManager
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pInfo
import android.net.wifi.p2p.WifiP2pManager
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceInfo
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceRequest
import android.os.Build
import android.os.Looper
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors

/**
 * Native Android Wi-Fi Direct (P2P) transport manager.
 *
 * Host mode advertises a DNS-SD local service containing the room code and
 * host name, creates a P2P group, and listens on a multi-client TCP
 * ServerSocket. Client mode runs both peer discovery and DNS-SD service
 * discovery so Imposter Party hosts stand out clearly, retries TCP connect
 * while the Group Owner interface stabilizes, and queues any early outgoing
 * frames until the TCP socket is live.
 */
class WifiDirectTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val SERVICE_INSTANCE = "ImposterParty"
        private const val SERVICE_REG_TYPE = "_imposter._tcp"
    }

    private val manager: WifiP2pManager? =
        context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    private val wifiManager: WifiManager? =
        context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

    private var channel: WifiP2pManager.Channel? = null
    private var receiverRegistered = false
    private val executor = Executors.newCachedThreadPool()

    private var isHost = false
    private var port = 45678
    private var serverSocket: ServerSocket? = null
    @Volatile
    private var clientSocket: Socket? = null
    private val hostPeerSockets = ConcurrentHashMap<String, Socket>()
    private val discoveredDevices = ConcurrentHashMap<String, WifiP2pDevice>()
    private val serviceLabels = ConcurrentHashMap<String, String>()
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
                        if (info.isGroupOwner || isHost) {
                            startHostSocketServer()
                        } else {
                            val hostAddress = info.groupOwnerAddress?.hostAddress
                            if (!hostAddress.isNullOrBlank()) {
                                connectClientSocketWithRetry(hostAddress, "host")
                            }
                        }
                    }
                }
            }
        }
    }

    fun isSupported(): Boolean =
        manager != null && context.packageManager.hasSystemFeature("android.hardware.wifi.direct")

    fun isWifiEnabled(): Boolean = wifiManager?.isWifiEnabled == true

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
        port = targetPort
        isHost = true
        pendingClientBytes.clear()
        startHostSocketServer()

        val mgr = manager!!
        val ch = channel!!

        // Clear stale group/services first so repeated hosting always works cleanly.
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
                createHostGroup(mgr, ch, onResult)
            }

            override fun onFailure(reason: Int) {
                createHostGroup(mgr, ch, onResult)
            }
        })
    }

    @SuppressLint("MissingPermission")
    private fun createHostGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        onResult: (Boolean, String?) -> Unit,
    ) {
        mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("hosting", "Wi-Fi Direct group ready on port $port")
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                emitState("hosting_warning", "Group creation code=$reason (TCP server still listening)")
                onResult(true, null)
            }
        })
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
        isHost = false
        serviceLabels.clear()
        val mgr = manager!!
        val ch = channel!!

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
                    val room = record["room"].orEmpty()
                    val host = record["host"].orEmpty()
                    val label = if (room.isNotEmpty() && host.isNotEmpty()) {
                        "Imposter: $host ($room)"
                    } else if (room.isNotEmpty()) {
                        "Imposter Room $room"
                    } else {
                        "Imposter Party Host"
                    }
                    serviceLabels[srcDevice.deviceAddress] = label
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

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not initialized.")
            return
        }
        isHost = false
        pendingClientBytes.clear()

        // If already connected in a P2P group, check connection info right away.
        manager!!.requestConnectionInfo(channel!!) { info: WifiP2pInfo? ->
            if (info != null && info.groupFormed && !info.isGroupOwner) {
                val hostIp = info.groupOwnerAddress?.hostAddress
                if (!hostIp.isNullOrBlank()) {
                    connectClientSocketWithRetry(hostIp, peerId)
                    onResult(true, null)
                    return@requestConnectionInfo
                }
            }
            val config = WifiP2pConfig().apply {
                deviceAddress = peerId
                groupOwnerIntent = 0 // Prefer the host phone remaining Group Owner
            }
            manager.connect(channel!!, config, object : WifiP2pManager.ActionListener {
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
                    // Queue outgoing frames until the TCP socket finishes connecting.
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
                emitState("server_ready", "Host socket listening on port $port")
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

    private fun connectClientSocketWithRetry(hostIp: String, peerId: String) {
        executor.execute {
            if (clientSocket != null && clientSocket?.isClosed == false && clientSocket?.isConnected == true) {
                return@execute
            }
            var lastError: Exception? = null
            for (attempt in 1..8) {
                try {
                    val socket = Socket()
                    socket.connect(InetSocketAddress(hostIp, port), 3000)
                    runCatching { socket.tcpNoDelay = true }
                    clientSocket = socket
                    flushPendingClientBytes(socket)
                    emitState("connected", "Connected to host $hostIp:$port", peerId)
                    readLoop(peerId, socket)
                    return@execute
                } catch (e: Exception) {
                    lastError = e
                    emitState("connecting", "Connecting to host (attempt $attempt/8)...", peerId)
                    runCatching { Thread.sleep(500) }
                }
            }
            emitState("error", lastError?.message ?: "Could not reach host TCP socket", peerId)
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
            val friendlyName = serviceLabels[device.deviceAddress]
                ?: device.deviceName?.takeIf { it.isNotBlank() }
                ?: device.deviceAddress
            mapOf(
                "id" to device.deviceAddress,
                "name" to friendlyName,
                "transport" to "wifi_direct",
                "connected" to (device.status == WifiP2pDevice.CONNECTED),
            )
        }.sortedByDescending { (it["name"] as String).startsWith("Imposter") }

        emitEvent(
            mapOf(
                "type" to "peers",
                "transport" to "wifi_direct",
                "peers" to list,
            )
        )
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
