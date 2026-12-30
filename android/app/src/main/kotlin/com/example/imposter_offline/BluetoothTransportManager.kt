package com.example.imposter_offline

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Native Android Bluetooth Classic RFCOMM fallback transport manager.
 *
 * Uses the same raw length-prefixed byte framing as WifiDirectTransportManager
 * so higher-level Dart protocol messages remain 100% transport-agnostic.
 */
class BluetoothTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private val APP_UUID: UUID = UUID.fromString("8f3c6a10-4b7d-4e92-a2c1-9d8e7f6a5b4c")
        private const val SERVICE_NAME = "ImposterOfflineGame"
    }

    private val adapter: BluetoothAdapter? =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    private val executor = Executors.newCachedThreadPool()

    private var isHost = false
    private var receiverRegistered = false
    private var serverSocket: BluetoothServerSocket? = null
    private var clientSocket: BluetoothSocket? = null
    private val hostPeerSockets = ConcurrentHashMap<String, BluetoothSocket>()
    private val discoveredDevices = ConcurrentHashMap<String, BluetoothDevice>()

    private val receiver = object : BroadcastReceiver() {
        @SuppressLint("MissingPermission")
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (intent?.action != BluetoothDevice.ACTION_FOUND) return
            val device: BluetoothDevice? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
            }
            if (device != null && !device.address.isNullOrBlank()) {
                discoveredDevices[device.address] = device
                emitPeerList()
            }
        }
    }

    fun isAvailable(): Boolean = adapter != null

    fun isEnabled(): Boolean = adapter?.isEnabled == true

    @SuppressLint("MissingPermission")
    fun host(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is unavailable or disabled.")
            return
        }
        isHost = true
        executor.execute {
            try {
                serverSocket?.close()
                val server = bt.listenUsingRfcommWithServiceRecord(SERVICE_NAME, APP_UUID)
                serverSocket = server
                emitState("hosting", "Bluetooth RFCOMM server listening")
                onResult(true, null)

                while (true) {
                    val socket = server.accept() ?: break
                    val peerId = socket.remoteDevice?.address ?: "bt-${System.currentTimeMillis()}"
                    hostPeerSockets[peerId] = socket
                    emitState("peer_connected", "Peer joined via Bluetooth", peerId)
                    readLoop(peerId, socket)
                }
            } catch (e: Exception) {
                emitState("error", e.message ?: "Bluetooth host error")
                onResult(false, e.message ?: "Bluetooth host failed")
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun startDiscovery(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is unavailable or disabled.")
            return
        }
        isHost = false
        registerReceiverIfNeeded()

        discoveredDevices.clear()
        bt.bondedDevices?.forEach { device ->
            if (!device.address.isNullOrBlank()) {
                discoveredDevices[device.address] = device
            }
        }
        emitPeerList()

        if (bt.isDiscovering) bt.cancelDiscovery()
        val started = bt.startDiscovery()
        if (started) {
            emitState("discovering", "Scanning nearby Bluetooth devices")
            onResult(true, null)
        } else {
            onResult(false, "Failed to start Bluetooth discovery.")
        }
    }

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is unavailable or disabled.")
            return
        }
        val device = discoveredDevices[peerId] ?: runCatching { bt.getRemoteDevice(peerId) }.getOrNull()
        if (device == null) {
            onResult(false, "Bluetooth device $peerId not found.")
            return
        }
        executor.execute {
            try {
                if (bt.isDiscovering) bt.cancelDiscovery()
                clientSocket?.close()
                val socket = device.createRfcommSocketToServiceRecord(APP_UUID)
                socket.connect()
                clientSocket = socket
                emitState("connected", "Connected via Bluetooth RFCOMM", peerId)
                onResult(true, null)
                readLoop(peerId, socket)
            } catch (e: Exception) {
                emitState("error", e.message ?: "Bluetooth connect failed", peerId)
                onResult(false, e.message ?: "Bluetooth connect failed")
            }
        }
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        executor.execute {
            val socket = if (isHost) hostPeerSockets[peerId] else clientSocket
            if (socket == null || !socket.isConnected) return@execute
            try {
                val out = BufferedOutputStream(socket.outputStream)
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
                    val out = BufferedOutputStream(socket.outputStream)
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed("host")
                }
                return@execute
            }
            for ((peerId, socket) in hostPeerSockets.entries) {
                if (!socket.isConnected) continue
                try {
                    val out = BufferedOutputStream(socket.outputStream)
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed(peerId)
                }
            }
        }
    }

    private fun readLoop(peerId: String, socket: BluetoothSocket) {
        executor.execute {
            val buffer = ByteArray(4096)
            try {
                val input = BufferedInputStream(socket.inputStream)
                while (socket.isConnected) {
                    val count = input.read(buffer)
                    if (count <= 0) break
                    val chunk = buffer.copyOf(count)
                    emitEvent(
                        mapOf(
                            "type" to "data",
                            "transport" to "bluetooth",
                            "peerId" to peerId,
                            "bytes" to chunk,
                        )
                    )
                }
            } catch (_: Exception) {
                // Disconnected.
            } finally {
                handleSocketClosed(peerId)
            }
        }
    }

    private fun handleSocketClosed(peerId: String) {
        runCatching { hostPeerSockets.remove(peerId)?.close() }
        if (!isHost) {
            runCatching { clientSocket?.close() }
            clientSocket = null
            emitState("disconnected", "Bluetooth disconnected", peerId)
        } else {
            emitState("peer_disconnected", "Bluetooth peer disconnected", peerId)
        }
    }

    private fun registerReceiverIfNeeded() {
        if (receiverRegistered) return
        val filter = IntentFilter(BluetoothDevice.ACTION_FOUND)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(receiver, filter)
        }
        receiverRegistered = true
    }

    @SuppressLint("MissingPermission")
    private fun emitPeerList() {
        val list = discoveredDevices.values.map { device ->
            mapOf(
                "id" to device.address,
                "name" to (device.name ?: device.address),
                "transport" to "bluetooth",
                "connected" to false,
            )
        }
        emitEvent(
            mapOf(
                "type" to "peers",
                "transport" to "bluetooth",
                "peers" to list,
            )
        )
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        runCatching {
            if (adapter?.isDiscovering == true) adapter.cancelDiscovery()
            serverSocket?.close()
            serverSocket = null
            clientSocket?.close()
            clientSocket = null
            hostPeerSockets.values.forEach { runCatching { it.close() } }
            hostPeerSockets.clear()
            if (receiverRegistered) {
                context.unregisterReceiver(receiver)
                receiverRegistered = false
            }
        }
    }

    private fun emitState(state: String, detail: String = "", peerId: String? = null) {
        emitEvent(
            mapOf(
                "type" to "state",
                "transport" to "bluetooth",
                "state" to state,
                "detail" to detail,
                "peerId" to peerId,
            )
        )
    }
}
