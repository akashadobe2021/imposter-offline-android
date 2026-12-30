package com.example.imposter_offline

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pInfo
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Looper
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Native Android Wi-Fi Direct (P2P) transport manager.
 *
 * Host mode creates a P2P group and runs a TCP ServerSocket accepting up to
 * 20 concurrent players. Client mode discovers peers, joins the host group,
 * and opens a TCP socket to the group owner. Messages are passed as raw framed
 * bytes matching Dart's FrameCodec/FrameDecoder (4-byte big-endian length prefix).
 */
class WifiDirectTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    private val manager: WifiP2pManager? =
        context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    private var channel: WifiP2pManager.Channel? = null
    private var receiverRegistered = false
    private val executor = Executors.newCachedThreadPool()

    private var isHost = false
    private var port = 45678
    private var serverSocket: ServerSocket? = null
    private var clientSocket: Socket? = null
    private val hostPeerSockets = ConcurrentHashMap<String, Socket>()
    private val discoveredDevices = ConcurrentHashMap<String, WifiP2pDevice>()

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
                        val list = peerList.deviceList.map { device ->
                            discoveredDevices[device.deviceAddress] = device
                            mapOf(
                                "id" to device.deviceAddress,
                                "name" to (device.deviceName ?: device.deviceAddress),
                                "transport" to "wifi_direct",
                                "connected" to (device.status == WifiP2pDevice.CONNECTED),
                            )
                        }
                        emitEvent(
                            mapOf(
                                "type" to "peers",
                                "transport" to "wifi_direct",
                                "peers" to list,
                            )
                        )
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
                                connectClientSocket(hostAddress, info.groupOwnerAddress?.hostName ?: "host")
                            }
                        }
                    }
                }
            }
        }
    }

    fun isSupported(): Boolean =
        manager != null && context.packageManager.hasSystemFeature("android.hardware.wifi.direct")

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
    fun host(targetPort: Int, onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not supported on this device.")
            return
        }
        port = targetPort
        isHost = true
        startHostSocketServer()

        val mgr = manager!!
        val ch = channel!!
        mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("hosting", "Wi-Fi Direct group created on port $port")
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                emitState("hosting_warning", "Group creation code=$reason (TCP server still listening)")
                onResult(false, "Wi-Fi Direct createGroup failed (code=$reason)")
            }
        })
    }

    @SuppressLint("MissingPermission")
    fun startDiscovery(onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not supported on this device.")
            return
        }
        isHost = false
        val mgr = manager!!
        val ch = channel!!
        mgr.discoverPeers(ch, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("discovering", "Scanning Wi-Fi Direct peers")
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                onResult(false, "Wi-Fi Direct discovery failed (code=$reason)")
            }
        })
    }

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        if (!ensureInitialized()) {
            onResult(false, "Wi-Fi Direct is not initialized.")
            return
        }
        val config = WifiP2pConfig().apply {
            deviceAddress = peerId
        }
        manager!!.connect(channel!!, config, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                emitState("connecting", "Connecting to $peerId", peerId)
                onResult(true, null)
            }

            override fun onFailure(reason: Int) {
                onResult(false, "Wi-Fi Direct connect failed (code=$reason)")
            }
        })
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        executor.execute {
            val socket = if (isHost) hostPeerSockets[peerId] else clientSocket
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
                val socket = clientSocket ?: return@execute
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
                serverSocket = server
                emitState("server_ready", "TCP host socket listening on port $port")
                while (!server.isClosed) {
                    val socket = server.accept()
                    val peerId = socket.inetAddress.hostAddress ?: "peer-${socket.port}"
                    hostPeerSockets[peerId] = socket
                    emitState("peer_connected", "Peer joined via Wi-Fi Direct", peerId)
                    readLoop(peerId, socket)
                }
            } catch (e: Exception) {
                if (serverSocket?.isClosed == false) {
                    emitState("error", e.message ?: "TCP server error")
                }
            }
        }
    }

    private fun connectClientSocket(hostIp: String, peerId: String) {
        executor.execute {
            try {
                clientSocket?.close()
                val socket = Socket()
                socket.connect(InetSocketAddress(hostIp, port), 5000)
                clientSocket = socket
                emitState("connected", "Connected to host $hostIp:$port", peerId)
                readLoop(peerId, socket)
            } catch (e: Exception) {
                emitState("error", e.message ?: "TCP connect failed", peerId)
            }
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
    fun stop() {
        try {
            serverSocket?.close()
            serverSocket = null
            clientSocket?.close()
            clientSocket = null
            hostPeerSockets.values.forEach { runCatching { it.close() } }
            hostPeerSockets.clear()
            if (isHost && manager != null && channel != null) {
                manager.removeGroup(channel!!, null)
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
