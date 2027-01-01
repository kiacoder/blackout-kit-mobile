package com.blackoutkit.vpn

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class ShiftRouteBindingTest {
    private class Fixture {
        val address = byteArrayOf(127, 0, 0, 1)
        val events = mutableListOf<String>()
        var current = true
        var protect = true
        var bind = true
        var registerResult = 41L
        var revokeResult = true
        var onBind: () -> Unit = {}
        var onRegister: (ShiftRouteBinding) -> Unit = {}
        var onRevoke: () -> Unit = {}
        var registered: ShiftRouteBinding? = null
        val gate =
            BaneSocketBindingGate(
                current = { current },
                eligible = { true },
                duplicate = { fd ->
                    events.add("duplicate:$fd")
                    object : BaneBorrowedSocket {
                        override fun protect(): Boolean {
                            events.add("protect")
                            return protect
                        }

                        override fun bind(): Boolean {
                            events.add("bind")
                            onBind()
                            return bind
                        }

                        override fun close() {
                            events.add("close dup")
                        }
                    }
                },
            )

        val native =
            object : ShiftRouteNativeApi {
                override fun register(
                    callback: ShiftRouteBinding,
                    generation: Long,
                    address: ByteArray,
                    port: Int,
                    expiresMs: Long,
                ): Long {
                    events.add("register")
                    registered = callback
                    onRegister(callback)
                    assertEquals(7L, generation)
                    assertArrayEquals(this@Fixture.address, address)
                    assertEquals(443, port)
                    assertEquals(1000L, expiresMs)
                    return registerResult
                }

                override fun revoke(handle: Long): Boolean {
                    events.add("revoke:$handle")
                    onRevoke()
                    return revokeResult
                }
            }

        fun create(): ShiftRouteBinding? =
            ShiftRouteBinding.forGate(gate, ShiftRouteSpec(7, address, 443, 1000), native)
    }

    @Test
    fun exactEndpointAndGenerationBindOnlyBorrowedSocket() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        assertEquals(41L, route.nativeHandle())
        assertTrue(route.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register", "duplicate:19", "protect", "bind", "close dup"), f.events)
        route.close()
        route.close()
        assertNull(route.nativeHandle())
        assertFalse(route.protectAndBind(19, 7, f.address, 443))
        assertEquals("revoke:41", f.events.last())
        assertEquals(1, f.events.count { it == "revoke:41" })
    }

    @Test
    fun wrongGenerationEndpointPortAndFdNeverDuplicate() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        assertFalse(route.protectAndBind(19, 8, f.address, 443))
        assertFalse(route.protectAndBind(19, 7, byteArrayOf(127, 0, 0, 2), 443))
        assertFalse(route.protectAndBind(19, 7, f.address, 444))
        assertFalse(route.protectAndBind(-1, 7, f.address, 443))
        // The admitted endpoint was copied at creation.
        f.address[3] = 2
        assertFalse(route.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register"), f.events)
        route.close()
    }

    @Test
    fun protectionOrNetworkRefusalNeverReportsSuccess() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        f.protect = false
        assertFalse(route.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register", "duplicate:19", "protect", "close dup"), f.events)
        f.protect = true
        f.bind = false
        assertFalse(route.protectAndBind(20, 7, f.address, 443))
        f.current = false
        val count = f.events.size
        assertFalse(route.protectAndBind(21, 7, f.address, 443))
        assertEquals(count, f.events.size)
        route.close()
    }

    @Test
    fun ownerRevocationDuringBindCannotAttestOrRevive() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        f.onBind = { route.close() }
        assertFalse(route.protectAndBind(19, 7, f.address, 443))
        assertNull(route.nativeHandle())
        assertFalse(route.protectAndBind(20, 7, f.address, 443))
        assertEquals(listOf("register", "duplicate:19", "protect", "bind", "revoke:41", "close dup"), f.events)
    }

    @Test
    fun rejectedNativeRegistrationClosesGateWithoutHandle() {
        val f = Fixture()
        f.registerResult = 0L
        assertNull(f.create())
        val rejected = checkNotNull(f.registered)
        assertNull(rejected.nativeHandle())
        assertFalse(rejected.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register"), f.events)
    }

    @Test
    fun unconfirmedNativeRevocationIsReportedAndGateStillCloses() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        f.revokeResult = false
        assertThrows(IllegalStateException::class.java) { route.close() }
        assertNull(route.nativeHandle())
        assertFalse(route.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register", "revoke:41"), f.events)
        f.revokeResult = true
        route.close()
        route.close()
        assertEquals(listOf("register", "revoke:41", "revoke:41"), f.events)
    }

    @Test
    fun closeDuringRegistrationRevokesLateNativeHandle() {
        val f = Fixture()
        f.onRegister = { it.close() }
        assertNull(f.create())
        val rejected = checkNotNull(f.registered)
        assertNull(rejected.nativeHandle())
        assertFalse(rejected.protectAndBind(19, 7, f.address, 443))
        assertEquals(listOf("register", "revoke:41"), f.events)
    }

    @Test
    fun concurrentCloseAndReentrantBindCloseDoNotDeadlock() {
        val f = Fixture()
        val route = checkNotNull(f.create())
        val enteredBind = CountDownLatch(1)
        val enteredRevoke = CountDownLatch(1)
        val failure = AtomicReference<Throwable?>()
        f.onRevoke = { enteredRevoke.countDown() }
        f.onBind = {
            enteredBind.countDown()
            check(enteredRevoke.await(5, TimeUnit.SECONDS))
            route.close()
        }
        val binding =
            Thread {
                try {
                    assertFalse(route.protectAndBind(19, 7, f.address, 443))
                } catch (error: Throwable) {
                    failure.set(error)
                }
            }.apply { isDaemon = true }
        val closing =
            Thread {
                try {
                    route.close()
                } catch (error: Throwable) {
                    failure.set(error)
                }
            }.apply { isDaemon = true }

        binding.start()
        assertTrue(enteredBind.await(5, TimeUnit.SECONDS))
        closing.start()
        binding.join(5_000)
        closing.join(5_000)
        assertFalse("binding thread deadlocked", binding.isAlive)
        assertFalse("closing thread deadlocked", closing.isAlive)
        assertNull(failure.get())
        assertNull(route.nativeHandle())
        assertEquals(1, f.events.count { it == "revoke:41" })
    }

    @Test
    fun invalidGenerationPolicyNeverRegisters() {
        val f = Fixture()
        assertNull(ShiftRouteBinding.forGate(f.gate, ShiftRouteSpec(0, f.address, 443, 1000), f.native))
        assertFalse(f.gate.protectAndBind(19))
        assertTrue(f.events.isEmpty())
    }
}
