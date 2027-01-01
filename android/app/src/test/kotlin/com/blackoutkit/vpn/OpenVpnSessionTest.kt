package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

class OpenVpnSessionTest {
    private class Fake : OpenVpnSession.Backend {
        val entered = CountDownLatch(1)
        val finish = CountDownLatch(1)
        val released = AtomicBoolean(false)
        var cancelWorks = true
        var reconnects = 0
        lateinit var notifyLink: (Boolean) -> Unit

        override fun run(report: (Boolean) -> Unit) {
            notifyLink = report
            report(true)
            entered.countDown()
            finish.await()
            report(false)
        }

        override fun reconnect(): Boolean {
            reconnects++
            return true
        }

        override fun cancel() {
            if (cancelWorks) finish.countDown()
        }

        override fun release() {
            released.set(true)
        }
    }

    @Test
    fun debouncesNetworkMembershipAndIgnoresUnknownObservations() {
        val changes = OpenVpnNetworkChanges()
        assertFalse(changes.observe(setOf(1L)))
        assertFalse(changes.observe(setOf(1L)))
        assertFalse(changes.observe(setOf(1L, 2L)))
        assertFalse(changes.observe(setOf(1L)))
        assertFalse(changes.observe(setOf(2L)))
        assertFalse(changes.observe(null))
        assertFalse(changes.observe(setOf(2L)))
        assertTrue(changes.observe(setOf(2L)))
        assertFalse(changes.observe(setOf(2L)))
    }

    @Test
    fun restorationFromEmptyRequestsRecoveryOnlyOnce() {
        val changes = OpenVpnNetworkChanges()
        changes.observe(setOf(1L))
        changes.observe(setOf(1L))
        assertFalse(changes.observe(emptySet()))
        assertFalse(changes.observe(emptySet()))
        assertFalse(changes.observe(setOf(1L)))
        assertTrue(changes.observe(setOf(1L)))
        assertFalse(changes.observe(setOf(1L)))
    }

    @Test
    fun handoverReusesWorkerAndNeverRequestsAfterTicketInvalidation() {
        val fake = Fake()
        val current = AtomicBoolean(true)
        val session = OpenVpnSession(fake, current = current::get)
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            repeat(2) { session.observeNetworks(setOf(1L)) }
            repeat(2) { session.observeNetworks(setOf(2L)) }
            assertEquals(1, fake.reconnects)
            assertFalse(fake.released.get())
            fake.notifyLink(false)
            repeat(2) { session.observeNetworks(setOf(3L)) }
            assertEquals(2, fake.reconnects)
            current.set(false)
            repeat(2) { session.observeNetworks(setOf(4L)) }
            assertEquals(2, fake.reconnects)
        } finally {
            session.stop(1000)
        }
    }

    @Test
    fun recoveringWorkerCanRestoreConnectionWithoutRelease() {
        val fake = Fake()
        val now = AtomicLong(0)
        val session = OpenVpnSession(fake, recoveryMs = 100, now = now::get) { true }
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            fake.notifyLink(false)
            assertEquals(OpenVpnSession.Link.RECOVERING, session.link())
            assertFalse(fake.released.get())
            now.set(TimeUnit.MILLISECONDS.toNanos(70))
            fake.notifyLink(true)
            assertEquals(OpenVpnSession.Link.CONNECTED, session.link())
            fake.notifyLink(false)
            now.set(TimeUnit.MILLISECONDS.toNanos(120))
            assertEquals(OpenVpnSession.Link.RECOVERING, session.link())
        } finally {
            session.stop(1000)
        }
        assertTrue(fake.released.get())
    }

    @Test
    fun repeatedDownEventsDoNotExtendDeadlineAndLateSuccessIsRejected() {
        val fake = Fake()
        val now = AtomicLong(0)
        val session = OpenVpnSession(fake, recoveryMs = 100, now = now::get) { true }
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            fake.notifyLink(false)
            now.set(TimeUnit.MILLISECONDS.toNanos(90))
            fake.notifyLink(false)
            now.set(TimeUnit.MILLISECONDS.toNanos(101))
            fake.notifyLink(true)
            assertEquals(OpenVpnSession.Link.ENDED, session.link())
            assertFalse(session.isConnected())
            assertFalse(fake.released.get())
        } finally {
            session.stop(1000)
        }
        assertTrue(fake.released.get())
    }

    @Test
    fun exitedWorkerDoesNotWaitForRecoveryWindow() {
        val fake = Fake()
        val session = OpenVpnSession(fake) { true }
        session.start()
        assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
        fake.finish.countDown()
        session.stop(1000)
        assertEquals(OpenVpnSession.Link.ENDED, session.link())
    }

    @Test
    fun stopJoinsBeforeRelease() {
        val fake = Fake()
        val session = OpenVpnSession(fake) { true }
        session.start()
        try {
            assertTrue(session.awaitConnected(1000))
            assertFalse(fake.released.get())
        } finally {
            session.stop(1000)
        }
        assertTrue(fake.released.get())
        assertFalse(session.isConnected())
    }

    @Test
    fun cancelledTicketNeverReportsConnected() {
        val fake = Fake()
        val current = AtomicBoolean(true)
        val session = OpenVpnSession(fake, current = current::get)
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            current.set(false)
            assertFalse(session.awaitConnected(1000))
        } finally {
            session.stop(1000)
        }
    }

    @Test
    fun timedOutStopRetainsNativeOwnership() {
        val fake = Fake().apply { cancelWorks = false }
        val session = OpenVpnSession(fake) { true }
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            val failed = runCatching { session.stop(10) }.isFailure
            assertTrue(failed)
            assertFalse(fake.released.get())
            assertFalse(session.isConnected())
        } finally {
            fake.finish.countDown()
            session.stop(1000)
        }
        assertTrue(fake.released.get())
    }

    private class DelayedBackend : OpenVpnSession.Backend {
        val entered = CountDownLatch(1)
        val finish = CountDownLatch(1)
        lateinit var callback: (Boolean) -> Unit

        override fun run(report: (Boolean) -> Unit) {
            callback = report
            entered.countDown()
            finish.await()
        }

        override fun cancel() {
            finish.countDown()
        }

        override fun release() = Unit
    }

    @Test
    fun readinessCallbackWakesWaitingStartupAndCoalescesRepeatedEvents() {
        val fake = DelayedBackend()
        val session = OpenVpnSession(fake) { true }
        val completed = CountDownLatch(1)
        val result = AtomicBoolean(false)
        val waiter =
            Thread {
                result.set(session.awaitConnected(2000))
                completed.countDown()
            }
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            waiter.start()
            // A successful callback is observed while the native worker
            // remains alive; no end-of-worker latch is required.
            repeat(1000) { fake.callback(false) }
            fake.callback(true)
            repeat(1000) { fake.callback(true) }
            assertTrue(completed.await(1, TimeUnit.SECONDS))
            assertTrue(result.get())
            assertEquals(1L, fake.finish.count)
            fake.callback(false)
            assertFalse(session.awaitConnected(5))
            fake.callback(true)
            assertTrue(session.awaitConnected(1000))
        } finally {
            session.stop(1000)
            waiter.join(2000)
        }
    }

    @Test
    fun workerExitAndTicketCancellationSettleStartupWithoutConnectedState() {
        for (exit in listOf(true, false)) {
            val fake = DelayedBackend()
            val current = AtomicBoolean(true)
            val session = OpenVpnSession(fake, current = current::get)
            val completed = CountDownLatch(1)
            val result = AtomicBoolean(true)
            val waiter =
                Thread {
                    result.set(session.awaitConnected(2000))
                    completed.countDown()
                }
            session.start()
            try {
                assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
                waiter.start()
                if (exit) fake.finish.countDown() else current.set(false)
                assertTrue(completed.await(1, TimeUnit.SECONDS))
                assertFalse(result.get())
            } finally {
                session.stop(1000)
                waiter.join(2000)
            }
        }
    }

    @Test
    fun expiredStartupBudgetCannotBeRenewedByCallbacks() {
        val fake = DelayedBackend()
        val session = OpenVpnSession(fake) { true }
        session.start()
        try {
            assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
            assertFalse(session.awaitConnected(5))
            fake.callback(true)
            assertFalse(session.awaitConnected(0))
            assertTrue(session.awaitConnected(1000))
        } finally {
            session.stop(1000)
        }
    }

    @Test
    fun matchedCallbackToReadinessObservation() {
        // This is a host observation, not a timing-sensitive pass criterion.
        // Wait for either implementation to enter a timed wait, then issue
        // exactly the same synthetic connection callback.
        fun observe(eventDriven: Boolean): Long {
            val fake = DelayedBackend()
            val session = OpenVpnSession(fake) { true }
            val completed = CountDownLatch(1)
            val result = AtomicBoolean(false)
            val returned = AtomicLong(0)
            val legacyEnded = CountDownLatch(1)
            val waiter =
                Thread {
                    val ok =
                        if (eventDriven) {
                            session.awaitConnected(2000)
                        } else {
                            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
                            while (session.link() == OpenVpnSession.Link.RECOVERING &&
                                System.nanoTime() < deadline
                            ) {
                                legacyEnded.await(50, TimeUnit.MILLISECONDS)
                            }
                            session.isConnected()
                        }
                    returned.set(System.nanoTime())
                    result.set(ok)
                    completed.countDown()
                }
            session.start()
            try {
                assertTrue(fake.entered.await(1, TimeUnit.SECONDS))
                waiter.start()
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(1)
                while (waiter.state != Thread.State.TIMED_WAITING &&
                    System.nanoTime() < deadline
                ) {
                    Thread.sleep(1)
                }
                assertEquals(Thread.State.TIMED_WAITING, waiter.state)
                val sent = System.nanoTime()
                fake.callback(true)
                assertTrue(completed.await(2, TimeUnit.SECONDS))
                assertTrue(result.get())
                return (returned.get() - sent).also { assertTrue(it >= 0) }
            } finally {
                session.stop(1000)
                waiter.join(2500)
            }
        }

        val old = mutableListOf<Long>()
        val current = mutableListOf<Long>()
        observe(false)
        observe(true)
        repeat(15) { i ->
            if (i % 2 == 0) {
                old.add(observe(false))
                current.add(observe(true))
            } else {
                current.add(observe(true))
                old.add(observe(false))
            }
        }

        fun stats(values: List<Long>): String {
            val sorted = values.sorted()
            return "min_ns=${sorted.first()} median_ns=${sorted[7]} max_ns=${sorted.last()}"
        }
        println("OPENVPN_READINESS_HOST_OBSERVATION pairs=15 legacy ${stats(old)} current ${stats(current)}")
    }
}
