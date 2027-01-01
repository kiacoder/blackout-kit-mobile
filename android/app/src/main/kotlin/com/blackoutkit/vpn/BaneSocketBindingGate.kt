package com.blackoutkit.vpn

import java.io.Closeable
import java.io.IOException

/**
 * A duplicate of an engine-owned socket. The native caller must retain the
 * original fd throughout the pre-connect callback and close it on refusal.
 * Closing this wrapper must close only its duplicate.
 */
internal interface BaneBorrowedSocket : Closeable {
    fun protect(): Boolean

    fun bind(): Boolean
}

/**
 * One immutable selected upstream and one service-owner lease. No default-path
 * fallback, process-wide bind, connected-socket migration or network request.
 * The host must revoke the lease and cancel/drain the owning engine on loss,
 * permission withdrawal or expiry. Success only attests the local pre-connect
 * operations, not DNS, actual traffic or seamless handover.
 */
internal class BaneSocketBindingGate(
    private val current: () -> Boolean,
    private val eligible: () -> Boolean,
    private val duplicate: (Int) -> BaneBorrowedSocket,
) : Closeable {
    private var closed = false

    private fun admitted(): Boolean = !closed && current() && eligible()

    @Synchronized
    fun protectAndBind(fd: Int): Boolean =
        try {
            fd >= 0 &&
                admitted() &&
                duplicate(fd).use { socket ->
                    admitted() &&
                        socket.protect() &&
                        admitted() &&
                        socket.bind() &&
                        admitted()
                } &&
                admitted()
        } catch (_: IOException) {
            false
        } catch (_: SecurityException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: IllegalStateException) {
            false
        }

    @Synchronized
    override fun close() {
        closed = true
    }
}
