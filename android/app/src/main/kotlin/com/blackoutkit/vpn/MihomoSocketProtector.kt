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

    fun successfulRequests(): Int = accepted.get()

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
                if (running.get()) running.set(false)
            }
        }
    }

    private fun handleIfRunning(socket: LocalSocket) {
        if (running.get()) handle(socket)
    }

    private fun handle(socket: LocalSocket) {
        try {
            socket.soTimeout = REQUEST_TIMEOUT_MS
            if (socket.peerCredentials.uid != Process.myUid()) return
            val request = socket.inputStream.read()
            val descriptors = socket.ancillaryFileDescriptors.orEmpty()
            try {
                val protected =
                    request == REQUEST &&
                        descriptors.size == 1 &&
                        ParcelFileDescriptor.dup(descriptors.single()).use { protectSocket(it.fd) }
                if (protected) accepted.incrementAndGet()
                socket.outputStream.write(if (protected) ACK else 0)
            } finally {
                descriptors.forEach { descriptor ->
                    runCatching { Os.close(descriptor) }
                }
            }
        } catch (_: IOException) {
            // Missing acknowledgement causes the native dial to fail closed.
        } catch (_: SecurityException) {
            // No fallback to an unprotected socket.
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
