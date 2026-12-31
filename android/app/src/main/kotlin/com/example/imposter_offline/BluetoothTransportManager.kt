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
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors

/**
 * Native Android Bluetooth Classic RFCOMM fallback transport manager.
 *
 * Uses insecure RFCOMM sockets so nearby players can connect directly without
 * manual PIN pairing dialogs, and queues outgoing bytes until connected.
 */
class BluetoothTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private val APP_UUID: UUID = UUID.fromString("8f3c6a10-4b7d-4e92-a2c1-9d8e7f6a5b4c")
        private const val SERVICE_NAME = "ImposterPartyGame"
    }

    private val adapter: BluetoothAdapter? =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    private val executor = Executors.newCachedThreadPool()

    private var isHost = false
    private var receiverRegistered = false
    private var serverSocket: BluetoothServerSocket? = null
    @Volatile
    private var clientSocket: BluetoothSocket? = null
    private val hostPeerSockets = ConcurrentHashMap<String, BluetoothSocket>()
    private val discoveredDevices = ConcurrentHashMap<String, BluetoothDevice>()
    private val pendingClientBytes = ConcurrentLinkedQueue<ByteArray>()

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
    fun getDeviceName(): String = runCatching { adapter?.name.orEmpty() }.getOrDefault("")

    fun hasPeer(peerId: String): Boolean = hostPeerSockets.containsKey(peerId)

    @SuppressLint("MissingPermission")
    fun host(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth to host nearby.")
            return
        }
        isHost = true
        pendingClientBytes.clear()
        val replied = java.util.concurrent.atomic.AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (replied.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }
        executor.execute {
            try {
                serverSocket?.close()
                // Insecure RFCOMM allows nearby friends to join without PIN pairing.
                val server = bt.listenUsingInsecureRfcommWithServiceRecord(SERVICE_NAME, APP_UUID)
                serverSocket = server
                emitState("hosting", "Bluetooth game server listening")
                finish(true, null)

                while (true) {
                    val socket = server.accept() ?: break
                    val peerId = socket.remoteDevice?.address ?: "bt-${System.currentTimeMillis()}"
                    hostPeerSockets[peerId] = socket
                    emitState("peer_connected", "Player joined via Bluetooth", peerId)
                    readLoop(peerId, socket)
                }
            } catch (e: Exception) {
                emitState("error", e.message ?: "Bluetooth host error")
                finish(false, e.message ?: "Bluetooth host failed")
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun startDiscovery(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth to find hosts.")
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
            emitState("discovering", "Scanning nearby Bluetooth devices...")
            onResult(true, null)
        } else {
            onResult(false, "Failed to start Bluetooth discovery.")
        }
    }

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth first.")
            return
        }
        isHost = false
        pendingClientBytes.clear()
        val device = discoveredDevices[peerId] ?: runCatching { bt.getRemoteDevice(peerId) }.getOrNull()
        if (device == null) {
            onResult(false, "Bluetooth device $peerId not found.")
            return
        }
        executor.execute {
            try {
                if (bt.isDiscovering) bt.cancelDiscovery()
                clientSocket?.close()
                val socket = device.createInsecureRfcommSocketToServiceRecord(APP_UUID)
                socket.connect()
                clientSocket = socket
                flushPendingClientBytes(socket)
                emitState("connected", "Connected via Bluetooth", peerId)
                onResult(true, null)
                readLoop(peerId, socket)
            } catch (e: Exception) {
                emitState("error", e.message ?: "Bluetooth connect failed", peerId)
                onResult(false, e.message ?: "Bluetooth connect failed")
            }
        }
    }

    private fun flushPendingClientBytes(socket: BluetoothSocket) {
        try {
            val out = BufferedOutputStream(socket.outputStream)
            while (true) {
                val next = pendingClientBytes.poll() ?: break
                out.write(next)
            }
            out.flush()
        } catch (_: Exception) {
            // Read loop handles disconnect.
        }
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        executor.execute {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || !socket.isConnected) {
                    pendingClientBytes.add(bytes)
                    return@execute
                }
                try {
                    val out = BufferedOutputStream(socket.outputStream)
                    out.write(bytes)
                    out.flush()
                } catch (_: Exception) {
                    handleSocketClosed(peerId)
                }
                return@execute
            }

            val socket = hostPeerSockets[peerId]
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
                val socket = clientSocket
                if (socket == null || !socket.isConnected) {
                    pendingClientBytes.add(bytes)
                    return@execute
                }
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
            pendingClientBytes.clear()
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
