package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ShiftServiceRouteOwnerTest {
    private class Route(
        private val current: () -> Boolean,
        private val handle: Long,
    ) : ShiftOwnedRoute {
        var closeCount = 0
        var closeFails = false

        fun canBind(): Boolean = current()

        override fun nativeHandle(): Long = handle

        override fun close() {
            closeCount++
            check(!closeFails)
        }
    }

    private class Fixture {
        val owner = ShiftServiceRouteOwner<String, Boolean>()
        val scheduled = mutableListOf<() -> Unit>()
        val routes = mutableListOf<Route>()
        var current = true
        var onCreate: () -> Unit = {}

        fun open(network: String): Long? =
            owner.open(network, { current }, { it }, { scheduled.add(it) }) { admitted ->
                Route(admitted, routes.size.toLong() + 1).also {
                    routes.add(it)
                    onCreate()
                }
            }
    }

    @Test
    fun onlyOneRouteAtATimeAndOnlyExactNetworkLossInvalidates() {
        val f = Fixture()
        assertEquals(1L, f.open("wifi"))
        val route = f.routes.single()
        assertNull(f.open("cell"))
        f.owner.networkLost("cell")
        assertTrue(route.canBind())
        assertTrue(f.scheduled.isEmpty())
        f.owner.networkLost("wifi")
        f.owner.networkLost("wifi")
        assertFalse(route.canBind())
        assertEquals(1, f.scheduled.size)
        assertEquals(0, route.closeCount)
        assertNull(f.open("cell"))
        f.scheduled.single().invoke()
        assertEquals(1, route.closeCount)
        assertEquals(2L, f.open("cell"))
        f.scheduled.single().invoke()
        assertTrue(f.routes.last().canBind())
        assertEquals(0, f.routes.last().closeCount)
        f.owner.close()
    }

    @Test
    fun networkLossDuringRegistrationNeverPublishesHandle() {
        val f = Fixture()
        f.onCreate = { f.owner.networkLost("wifi") }
        assertNull(f.open("wifi"))
        assertFalse(f.routes.single().canBind())
        assertEquals(1, f.routes.single().closeCount)
        f.onCreate = {}
        assertEquals(2L, f.open("cell"))
        f.scheduled.single().invoke()
        assertTrue(f.routes.last().canBind())
        f.owner.close()
    }

    @Test
    fun ticketInvalidationAndCapabilitiesLossRejectBinding() {
        val f = Fixture()
        assertEquals(1L, f.open("wifi"))
        f.owner.networkChanged("wifi", true)
        assertTrue(f.scheduled.isEmpty())
        f.current = false
        assertFalse(f.routes.single().canBind())
        f.owner.networkChanged("cell", false)
        assertTrue(f.scheduled.isEmpty())
        f.owner.networkChanged("wifi", false)
        assertEquals(1, f.scheduled.size)
        f.current = true
        assertFalse(f.routes.single().canBind())
        f.scheduled.single().invoke()
        assertEquals(1, f.routes.single().closeCount)
    }

    @Test
    fun failedRevocationKeepsSlotClosedAndTeardownRetries() {
        val f = Fixture()
        assertEquals(1L, f.open("wifi"))
        val route = f.routes.single()
        route.closeFails = true
        f.owner.networkLost("wifi")
        assertThrows(IllegalStateException::class.java) { f.scheduled.single().invoke() }
        assertFalse(route.canBind())
        assertNull(f.open("cell"))
        route.closeFails = false
        f.owner.close()
        assertEquals(2, route.closeCount)
        assertEquals(2L, f.open("cell"))
        f.owner.close()
    }

    @Test
    fun staleSessionNeverCreatesRouteAndCloseInvalidatesBeforeRelease() {
        val f = Fixture()
        f.current = false
        assertNull(f.open("wifi"))
        assertTrue(f.routes.isEmpty())
        f.current = true
        assertEquals(1L, f.open("wifi"))
        val route = f.routes.single()
        var released = false
        assertTrue(
            stopEnginesBeforeRelease(
                stops = listOf(f.owner::close, { assertFalse(route.canBind()) }),
                release = { released = true },
            ),
        )
        assertTrue(released)
        assertEquals(1, route.closeCount)
        f.owner.close()
        assertEquals(1, route.closeCount)
    }
}
