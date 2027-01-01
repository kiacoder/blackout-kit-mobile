package com.blackoutkit.vpn

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.VpnService
import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.Os
import java.io.IOException
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** Experimental same-UID descriptor broker. No network listener or raw fd numbers. */
internal class MihomoSocketProtector(
    private val protectSocket: (Int) -> Boolean,
) {
    constructor(service: VpnService) : this({ fd -> service.protect(fd) })

    val name = "blackout-protect-" + UUID.randomUUID()
    private val server = LocalServerSocket(name)
    private val running = AtomicBoolean(true)
    private val accepted = AtomicInteger(0)

    private val connections = AtomicInteger(0)
    private val peerRejected = AtomicInteger(0)
    private val malformed = AtomicInteger(0)
    private val denied = AtomicInteger(0)
    private val ioFailed = AtomicInteger(0)
    private val securityFailed = AtomicInteger(0)
    private val acceptFailed = AtomicInteger(0)

    fun successfulRequests(): Int = accepted.get()

    // Fixed numeric diagnostics for the private acceptance harness. Never
    // include descriptor values, credentials, peer IDs or socket addresses.
    fun diagnosticCounts(): String =
        "connections=${connections.get()} peer_rejected=${peerRejected.get()}" +
            " malformed=${malformed.get()} denied=${denied.get()}" +
            " io_failed=${ioFailed.get()} security_failed=${securityFailed.get()}" +
            " accept_failed=${acceptFailed.get()} success=${accepted.get()}" +
            " running=${running.get()} alive=${worker.isAlive}"

    private val worker =
        Thread(::serve, "mihomo-socket-protect").apply {
            isDaemon = true
            start()
        }

    private fun serve() {
        while (running.get()) {
            try {
                server.accept().use(::handleIfRunning)
            } catch (_: IOException) {
                if (running.getAndSet(false)) acceptFailed.incrementAndGet()
            }
        }
    }

    private fun handleIfRunning(socket: LocalSocket) {
        if (running.get()) {
            connections.incrementAndGet()
            handle(socket)
        }
    }

    private fun handle(socket: LocalSocket) {
        try {
            socket.soTimeout = REQUEST_TIMEOUT_MS
            if (socket.peerCredentials.uid != Process.myUid()) {
                peerRejected.incrementAndGet()
                return
            }
            val request = socket.inputStream.read()
            val descriptors = socket.ancillaryFileDescriptors.orEmpty()
            handleRequest(socket, request, descriptors)
        } catch (_: IOException) {
            ioFailed.incrementAndGet()
            // Missing acknowledgement causes the native dial to fail closed.
        } catch (_: SecurityException) {
            securityFailed.incrementAndGet()
            // No fallback to an unprotected socket.
        }
    }

    private fun handleRequest(
        socket: LocalSocket,
        request: Int,
        descriptors: Array<out java.io.FileDescriptor>,
    ) {
        try {
            val valid = request == REQUEST && descriptors.size == 1
            val protected =
                if (valid) {
                    ParcelFileDescriptor.dup(descriptors.single()).use { protectSocket(it.fd) }
                } else {
                    malformed.incrementAndGet()
                    false
                }
            if (protected) {
                accepted.incrementAndGet()
            } else if (valid) {
                denied.incrementAndGet()
            }
            socket.outputStream.write(if (protected) ACK else 0)
        } finally {
            descriptors.forEach { descriptor ->
                runCatching { Os.close(descriptor) }
            }
        }
    }

    fun stop() {
        running.set(false)
        // Wake the blocking accept before closing the listening descriptor.
        runCatching {
            LocalSocket().use { it.connect(LocalSocketAddress(name)) }
        }
        server.close()
        worker.join(STOP_TIMEOUT_MS)
        check(!worker.isAlive) { "Socket protector cleanup pending" }
    }

    companion object {
        private const val REQUEST = 1
        private const val ACK = 1
        private const val REQUEST_TIMEOUT_MS = 2000
        private const val STOP_TIMEOUT_MS = 3000L
    }
}
