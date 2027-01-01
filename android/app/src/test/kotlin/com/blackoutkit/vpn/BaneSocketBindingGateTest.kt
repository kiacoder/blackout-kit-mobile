package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

class BaneSocketBindingGateTest {
    private class Fixture {
        var current = true
        var eligible = true
        var protectResult = true
        var bindResult = true
        var onProtect: () -> Unit = {}
        var onBind: () -> Unit = {}
        var onDuplicate: () -> Unit = {}
        var onClose: () -> Unit = {}
        val events = mutableListOf<String>()
        val gate =
            BaneSocketBindingGate(
                current = { current },
                eligible = { eligible },
                duplicate = { fd ->
                    events.add("duplicate:$fd")
                    onDuplicate()
                    object : BaneBorrowedSocket {
                        override fun protect(): Boolean {
                            events.add("protect")
                            onProtect()
                            return protectResult
                        }

                        override fun bind(): Boolean {
                            events.add("bind")
                            onBind()
                            return bindResult
                        }

                        override fun close() {
                            events.add("close")
                            onClose()
                        }
                    }
                },
            )
    }

    @Test
    fun protectBeforeBindingAndCloseOnlyDuplicate() {
        val f = Fixture()
        assertTrue(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "bind", "close"), f.events)
        assertTrue(f.gate.protectAndBind(20))
        assertEquals(8, f.events.size)
    }

    @Test
    fun invalidOrUnavailableLeaseNeverDuplicates() {
        val f = Fixture()
        assertFalse(f.gate.protectAndBind(-1))
        f.current = false
        assertFalse(f.gate.protectAndBind(19))
        f.current = true
        f.eligible = false
        assertFalse(f.gate.protectAndBind(19))
        assertTrue(f.events.isEmpty())
    }

    @Test
    fun refusalToProtectNeverBindsOrFallsBack() {
        val f = Fixture()
        f.protectResult = false
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "close"), f.events)
    }

    @Test
    fun refusalToBindNeverReturnsProtectionOnlySuccess() {
        val f = Fixture()
        f.bindResult = false
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "bind", "close"), f.events)
    }

    @Test
    fun revocationDuringDuplicateClosesDuplicateWithoutProtecting() {
        val f = Fixture()
        f.onDuplicate = { f.current = false }
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "close"), f.events)
    }

    @Test
    fun lossDuringProtectionCannotProceedToBind() {
        val f = Fixture()
        f.onProtect = { f.eligible = false }
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "close"), f.events)
    }

    @Test
    fun revocationDuringBindingCannotAttestSuccess() {
        val f = Fixture()
        f.onBind = { f.current = false }
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "bind", "close"), f.events)
    }

    @Test
    fun revocationDuringDuplicateCleanupCannotAttestSuccess() {
        val f = Fixture()
        f.onClose = { f.current = false }
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19", "protect", "bind", "close"), f.events)
    }

    @Test
    fun ioAndPermissionExceptionsFailClosed() {
        val f = Fixture()
        f.onDuplicate = { throw IOException("synthetic duplicate failure") }
        assertFalse(f.gate.protectAndBind(19))
        assertEquals(listOf("duplicate:19"), f.events)
        f.events.clear()
        f.onDuplicate = {}
        f.onProtect = { throw SecurityException("synthetic protection failure") }
        assertFalse(f.gate.protectAndBind(20))
        assertEquals(listOf("duplicate:20", "protect", "close"), f.events)
    }

    @Test
    fun bindingIoExceptionFailsClosed() {
        val f = Fixture()
        f.onBind = { throw IOException("synthetic pre-connect failure") }
        assertFalse(f.gate.protectAndBind(21))
        assertEquals(listOf("duplicate:21", "protect", "bind", "close"), f.events)
    }

    @Test
    fun invalidDescriptorAndCloseFailureNeverAttestSuccess() {
        val f = Fixture()
        f.onDuplicate = { throw IllegalArgumentException("synthetic fd failure") }
        assertFalse(f.gate.protectAndBind(19))
        f.onDuplicate = {}
        f.onClose = { throw IOException("synthetic cleanup failure") }
        assertFalse(f.gate.protectAndBind(20))
    }

    @Test
    fun invalidStateDuringBindingFailsClosed() {
        val f = Fixture()
        f.onBind = { throw IllegalStateException("synthetic state failure") }
        assertFalse(f.gate.protectAndBind(21))
    }

    @Test
    fun closedGateNeverAcceptsAnotherDescriptorEvenIfLeaseRecovers() {
        val f = Fixture()
        f.gate.close()
        f.gate.close()
        assertFalse(f.gate.protectAndBind(19))
        assertTrue(f.events.isEmpty())
    }
}
