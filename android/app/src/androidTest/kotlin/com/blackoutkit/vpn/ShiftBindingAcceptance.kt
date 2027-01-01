package com.blackoutkit.vpn

import android.app.Activity
import android.app.Instrumentation
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants

/**
 * Explicit isolated ARM64 instrumentation probe; no VPN consent, TUN,
 * connection, traffic or live routing changes. The test callback performs
 * a real descriptor duplication/fstat/close, with simulated protect/bind
 * decisions. This checks JNI ownership, not physical network protection.
 */
class ShiftBindingAcceptance : Instrumentation() {
    private var requested = false

    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        requested = arguments?.getString("mode") == "shift-binding-abi"
        start()
    }

    override fun onStart() {
        val result =
            runCatching {
                check(requested)
                check(targetContext.packageName == TEST_PACKAGE)
                check(android.os.Process.is64Bit())
                System.loadLibrary("blackout_shift_probe")
                checkSuccessAndRevoke()
                checkDenialAndRevocationDuringCallback()
            }
        val report = Bundle()
        if (result.isSuccess) {
            report.putString("stream", "\nSHIFT_BINDING_ABI_PASS (simulated protect/bind; no traffic)\n")
            finish(Activity.RESULT_OK, report)
        } else {
            report.putString("stream", "\nSHIFT_BINDING_ABI_FAIL: ${result.exceptionOrNull()?.javaClass?.simpleName}\n")
            finish(Activity.RESULT_CANCELED, report)
        }
    }

    private fun checkSuccessAndRevoke() {
        val fixture = ProbeFixture()
        val route = fixture.open()
        val handle = checkNotNull(route.nativeHandle())
        try {
            check(ShiftRouteNative.probeBinding(handle) == ACCEPTED)
            check(fixture.events == listOf("duplicate", "protect", "bind", "close"))
        } finally {
            route.close()
        }
        check(ShiftRouteNative.probeBinding(handle) == REVOKED)
        check(fixture.events.size == SUCCESS_EVENT_COUNT)
    }

    private fun checkDenialAndRevocationDuringCallback() {
        val denied = ProbeFixture()
        denied.allowProtection = false
        denied.open().use { route ->
            val handle = checkNotNull(route.nativeHandle())
            check(ShiftRouteNative.probeBinding(handle) == REFUSED)
            check(denied.events == listOf("duplicate", "protect", "close"))
        }
        val revoking = ProbeFixture()
        val route = revoking.open()
        val handle = checkNotNull(route.nativeHandle())
        try {
            revoking.onBind = { route.close() }
            check(ShiftRouteNative.probeBinding(handle) == REVOKED)
            check(revoking.events == listOf("duplicate", "protect", "bind", "close"))
            check(ShiftRouteNative.probeBinding(handle) == REVOKED)
        } finally {
            route.close()
        }
    }

    private class ProbeFixture {
        val events = mutableListOf<String>()
        var allowProtection = true
        var onBind: () -> Unit = {}
        private val gate =
            BaneSocketBindingGate(
                current = { true },
                eligible = { true },
                duplicate = { fd ->
                    events.add("duplicate")
                    val duplicate = ParcelFileDescriptor.fromFd(fd)
                    object : BaneBorrowedSocket {
                        override fun protect(): Boolean {
                            events.add("protect")
                            check(OsConstants.S_ISSOCK(Os.fstat(duplicate.fileDescriptor).st_mode))
                            // Simulate platform decision; no VpnService call.
                            return allowProtection
                        }

                        override fun bind(): Boolean {
                            events.add("bind")
                            onBind()
                            // Simulate physical-network eligibility; no route call.
                            return true
                        }

                        override fun close() {
                            events.add("close")
                            duplicate.close()
                        }
                    }
                },
            )
        private val native =
            object : ShiftRouteNativeApi {
                override fun register(
                    callback: ShiftRouteBinding,
                    generation: Long,
                    address: ByteArray,
                    port: Int,
                    expiresMs: Long,
                ): Long = ShiftRouteNative.registerRoute(callback, generation, address, port, expiresMs)

                override fun revoke(handle: Long): Boolean = ShiftRouteNative.revokeRoute(handle)
            }

        fun open(): ShiftRouteBinding =
            checkNotNull(
                ShiftRouteBinding.forGate(
                    gate,
                    ShiftRouteSpec(
                        GENERATION,
                        byteArrayOf(127, 0, 0, 1),
                        PROBE_PORT,
                        PROBE_LIFETIME_MS,
                    ),
                    native,
                ),
            )
    }

    private companion object {
        const val TEST_PACKAGE = "com.blackoutkit.vpn.shiftbindingtest"
        const val GENERATION = 17L
        const val PROBE_PORT = 443
        const val PROBE_LIFETIME_MS = 5000L
        const val ACCEPTED = 0
        const val REVOKED = -1
        const val REFUSED = -2
        const val SUCCESS_EVENT_COUNT = 4
    }
}
