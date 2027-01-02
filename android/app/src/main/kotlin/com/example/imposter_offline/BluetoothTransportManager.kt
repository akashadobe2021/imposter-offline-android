package com.example.imposter_offline

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothClass
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import java.io.BufferedInputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Native Android Bluetooth Classic RFCOMM fallback transport manager.
 *
 * Uses insecure RFCOMM sockets so nearby players can connect directly without
 * manual PIN pairing dialogs, queues outgoing bytes until connected, and
 * serializes socket writes on a dedicated single-thread executor to prevent
 * frame interleaving.
 */
class BluetoothTransportManager(
    private val context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private val APP_UUID: UUID = UUID.fromString("8f3c6a10-4b7d-4e92-a2c1-9d8e7f6a5b4c")
        private const val SERVICE_NAME = "ImposterPartyGame"
        private const val MAX_PENDING_PACKETS = 256
    }

    private val adapter: BluetoothAdapter? =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    private val executor = Executors.newCachedThreadPool()
    private val writeExecutor = Executors.newSingleThreadExecutor()

    private fun runIo(task: () -> Unit): Boolean {
        if (executor.isShutdown) return false
        return runCatching { executor.execute(task) }.isSuccess
    }

    private fun runWrite(task: () -> Unit): Boolean {
        if (writeExecutor.isShutdown) return false
        return runCatching { writeExecutor.execute(task) }.isSuccess
    }

    private val sessionGeneration = AtomicInteger(0)
    @Volatile
    private var isHost = false
    @Volatile
    private var receiverRegistered = false
    @Volatile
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
            val address = runCatching { device?.address }.getOrNull()
            if (device != null && !address.isNullOrBlank()) {
                discoveredDevices[address] = device
                emitPeerList()
            }
        }
    }

    fun isAvailable(): Boolean = adapter != null

    fun isEnabled(): Boolean = runCatching { adapter?.isEnabled == true }.getOrDefault(false)

    fun hasConnectPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    fun hasScanPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_SCAN) ==
            PackageManager.PERMISSION_GRANTED

    @SuppressLint("MissingPermission")
    fun getDeviceName(): String {
        if (!hasConnectPermission()) return ""
        return runCatching { adapter?.name.orEmpty() }.getOrDefault("")
    }

    fun hasPeer(peerId: String): Boolean = hostPeerSockets.containsKey(peerId)

    @SuppressLint("MissingPermission")
    fun host(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !isEnabled()) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth to host nearby.")
            return
        }
        if (!hasConnectPermission()) {
            onResult(false, "Bluetooth permission is required to host nearby.")
            return
        }
        val gen = sessionGeneration.incrementAndGet()
        isHost = true
        pendingClientBytes.clear()
        val replied = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (replied.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }
        val started = runIo {
            var localServer: BluetoothServerSocket? = null
            try {
                runCatching { serverSocket?.close() }
                // Insecure RFCOMM allows nearby friends to join without PIN pairing.
                val server = bt.listenUsingInsecureRfcommWithServiceRecord(SERVICE_NAME, APP_UUID)
                localServer = server
                if (!isHost || gen != sessionGeneration.get()) {
                    runCatching { server.close() }
                    finish(false, "Bluetooth hosting cancelled.")
                    return@runIo
                }
                serverSocket = server
                emitState("hosting", "Bluetooth game server listening")
                finish(true, null)

                while (isHost && serverSocket === server && gen == sessionGeneration.get()) {
                    val socket = server.accept() ?: break
                    if (!isHost || gen != sessionGeneration.get()) {
                        runCatching { socket.close() }
                        break
                    }
                    val peerId = runCatching { socket.remoteDevice?.address }.getOrNull()
                        ?.takeIf { it.isNotBlank() }
                        ?: "bt-${System.currentTimeMillis()}"
                    val previous = hostPeerSockets.put(peerId, socket)
                    if (previous != null && previous !== socket) {
                        runCatching { previous.close() }
                    }
                    emitState("peer_connected", "Player joined via Bluetooth", peerId)
                    readLoop(peerId, socket, gen)
                }
            } catch (e: Exception) {
                val active = isHost && gen == sessionGeneration.get() &&
                    (localServer == null || serverSocket === localServer)
                if (active) {
                    emitState("error", e.message ?: "Bluetooth host error")
                    finish(false, e.message ?: "Bluetooth host failed")
                } else {
                    finish(false, "Bluetooth hosting stopped.")
                }
            } finally {
                val server = localServer
                if (server != null) {
                    runCatching { server.close() }
                    if (serverSocket === server) {
                        serverSocket = null
                    }
                }
            }
        }
        if (!started) {
            finish(false, "Bluetooth transport shutting down.")
        }
    }

    @SuppressLint("MissingPermission")
    fun startDiscovery(onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !isEnabled()) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth to find hosts.")
            return
        }
        if (!hasConnectPermission() || !hasScanPermission()) {
            onResult(false, "Bluetooth permissions are required to scan nearby devices.")
            return
        }
        sessionGeneration.incrementAndGet()
        isHost = false
        discoveredDevices.clear()

        try {
            bt.bondedDevices?.forEach { device ->
                val address = runCatching { device.address }.getOrNull()
                if (!address.isNullOrBlank()) {
                    discoveredDevices[address] = device
                }
            }
        } catch (_: SecurityException) {
            onResult(false, "Bluetooth connect permission denied.")
            return
        }
        emitPeerList()

        registerReceiverIfNeeded()
        val started = try {
            if (bt.isDiscovering) bt.cancelDiscovery()
            bt.startDiscovery()
        } catch (_: SecurityException) {
            unregisterReceiverIfNeeded()
            onResult(false, "Bluetooth scan permission denied.")
            return
        } catch (e: Exception) {
            unregisterReceiverIfNeeded()
            onResult(false, e.message ?: "Failed to start Bluetooth discovery.")
            return
        }

        if (started) {
            emitState("discovering", "Scanning nearby Bluetooth devices...")
            onResult(true, null)
        } else {
            unregisterReceiverIfNeeded()
            onResult(false, "Failed to start Bluetooth discovery.")
        }
    }

    @SuppressLint("MissingPermission")
    fun connect(peerId: String, onResult: (Boolean, String?) -> Unit) {
        val bt = adapter
        if (bt == null || !isEnabled()) {
            onResult(false, "Bluetooth is off. Please enable Bluetooth first.")
            return
        }
        if (!hasConnectPermission()) {
            onResult(false, "Bluetooth permission is required to connect.")
            return
        }
        if (peerId.isBlank()) {
            onResult(false, "Invalid Bluetooth peer ID.")
            return
        }
        val gen = sessionGeneration.incrementAndGet()
        isHost = false
        pendingClientBytes.clear()
        val device = discoveredDevices[peerId] ?: runCatching { bt.getRemoteDevice(peerId) }.getOrNull()
        if (device == null) {
            onResult(false, "Bluetooth device $peerId not found.")
            return
        }
        val replied = AtomicBoolean(false)
        val finish: (Boolean, String?) -> Unit = { ok, err ->
            if (replied.compareAndSet(false, true)) {
                onResult(ok, err)
            }
        }
        val started = runIo {
            var socket: BluetoothSocket? = null
            try {
                if (hasScanPermission()) {
                    runCatching { if (bt.isDiscovering) bt.cancelDiscovery() }
                }
                val previous = clientSocket
                clientSocket = null
                runCatching { previous?.close() }

                val created = device.createInsecureRfcommSocketToServiceRecord(APP_UUID)
                socket = created
                created.connect()
                if (isHost || gen != sessionGeneration.get()) {
                    runCatching { created.close() }
                    finish(false, "Bluetooth connection cancelled.")
                    return@runIo
                }
                clientSocket = created
                flushPendingClientBytes(created)
                emitState("connected", "Connected via Bluetooth", peerId)
                finish(true, null)
                readLoop(peerId, created, gen)
            } catch (e: Exception) {
                runCatching { socket?.close() }
                if (gen == sessionGeneration.get()) {
                    emitState("error", e.message ?: "Bluetooth connect failed", peerId)
                }
                finish(false, e.message ?: "Bluetooth connect failed")
            }
        }
        if (!started) {
            finish(false, "Bluetooth transport shutting down.")
        }
    }

    private fun enqueuePendingClientBytes(bytes: ByteArray) {
        while (pendingClientBytes.size >= MAX_PENDING_PACKETS) {
            pendingClientBytes.poll() ?: break
        }
        pendingClientBytes.add(bytes)
    }

    private fun flushPendingClientBytes(socket: BluetoothSocket) {
        runWrite {
            try {
                synchronized(socket) {
                    val out = socket.outputStream
                    while (true) {
                        val next = pendingClientBytes.poll() ?: break
                        out.write(next)
                    }
                    out.flush()
                }
            } catch (_: Exception) {
                // Read loop handles disconnect.
            }
        }
    }

    private fun writePacket(socket: BluetoothSocket, bytes: ByteArray) {
        synchronized(socket) {
            val out = socket.outputStream
            out.write(bytes)
            out.flush()
        }
    }

    fun sendTo(peerId: String, bytes: ByteArray) {
        runWrite {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || !socket.isConnected) {
                    enqueuePendingClientBytes(bytes)
                    return@runWrite
                }
                try {
                    writePacket(socket, bytes)
                } catch (_: Exception) {
                    handleSocketClosed(peerId, socket)
                }
                return@runWrite
            }

            val socket = hostPeerSockets[peerId]
            if (socket == null || !socket.isConnected) return@runWrite
            try {
                writePacket(socket, bytes)
            } catch (_: Exception) {
                handleSocketClosed(peerId, socket)
            }
        }
    }

    fun broadcast(bytes: ByteArray) {
        runWrite {
            if (!isHost) {
                val socket = clientSocket
                if (socket == null || !socket.isConnected) {
                    enqueuePendingClientBytes(bytes)
                    return@runWrite
                }
                try {
                    writePacket(socket, bytes)
                } catch (_: Exception) {
                    handleSocketClosed("host", socket)
                }
                return@runWrite
            }
            for ((peerId, socket) in hostPeerSockets.entries.toList()) {
                if (!socket.isConnected) continue
                try {
                    writePacket(socket, bytes)
                } catch (_: Exception) {
                    runCatching { handleSocketClosed(peerId, socket) }
                }
            }
        }
    }

    private fun readLoop(peerId: String, socket: BluetoothSocket, gen: Int) {
        runIo {
            val buffer = ByteArray(4096)
            try {
                val input = BufferedInputStream(socket.inputStream)
                while (socket.isConnected && gen == sessionGeneration.get()) {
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
                handleSocketClosed(peerId, socket)
            }
        }
    }

    private fun handleSocketClosed(peerId: String, socket: BluetoothSocket? = null) {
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
                    emitState("disconnected", "Bluetooth disconnected", peerId)
                }
            }
        } else if (removedHostPeer) {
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

    private fun unregisterReceiverIfNeeded() {
        if (!receiverRegistered) return
        runCatching { context.unregisterReceiver(receiver) }
        receiverRegistered = false
    }

    @SuppressLint("MissingPermission")
    private fun emitPeerList() {
        val canReadName = hasConnectPermission()
        val list = discoveredDevices.values.mapNotNull { device ->
            val address = runCatching { device.address }.getOrNull() ?: return@mapNotNull null
            if (address.isBlank()) return@mapNotNull null
            val friendlyName = if (canReadName) {
                runCatching { device.name }.getOrNull()?.takeIf { it.isNotBlank() } ?: address
            } else {
                address
            }
            val isPhone = if (canReadName) {
                runCatching {
                    device.bluetoothClass?.majorDeviceClass == BluetoothClass.Device.Major.PHONE
                }.getOrDefault(false)
            } else {
                false
            }
            isPhone to mapOf(
                "id" to address,
                "name" to friendlyName,
                "transport" to "bluetooth",
                "connected" to false,
            )
        }
            .sortedByDescending { it.first }
            .map { it.second }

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
        sessionGeneration.incrementAndGet()
        isHost = false
        pendingClientBytes.clear()
        if (hasScanPermission()) {
            runCatching { if (adapter?.isDiscovering == true) adapter.cancelDiscovery() }
        }
        runCatching { serverSocket?.close() }
        serverSocket = null
        runCatching { clientSocket?.close() }
        clientSocket = null
        hostPeerSockets.values.forEach { runCatching { it.close() } }
        hostPeerSockets.clear()
        discoveredDevices.clear()
        unregisterReceiverIfNeeded()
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
                "transport" to "bluetooth",
                "state" to state,
                "detail" to detail,
                "peerId" to peerId,
            )
        )
    }
}
