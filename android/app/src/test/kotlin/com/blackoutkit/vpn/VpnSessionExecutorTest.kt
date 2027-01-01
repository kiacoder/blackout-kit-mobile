package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class VpnSessionExecutorTest {
    @Test
    fun nestedForCurrentCompletesWithoutDeadlock() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val started = CountDownLatch(1)
        val nested = CountDownLatch(1)

        val ticket =
            executor.start(
                cleanup = {},
                start = {
                    started.countDown()
                    true
                },
                complete = {},
            ) ?: error("executor refused start")

        assertTrue(started.await(2, TimeUnit.SECONDS))

        executor.forCurrent(ticket) {
            executor.forCurrent(ticket) {
                nested.countDown()
            }
        }

        assertTrue("nested forCurrent callback did not complete", nested.await(2, TimeUnit.SECONDS))
        executor.stop(cleanup = {}, close = true)
    }

    @Test
    fun foreignTicketCannotQueueActionOnDifferentOwner() {
        val first = VpnSessionExecutor(dispatch = { it() })
        val second = VpnSessionExecutor(dispatch = { it() })
        val started = CountDownLatch(2)
        val settled = CountDownLatch(1)
        val forbidden = CountDownLatch(1)
        assertFalse(first.isOwnerThread())
        assertFalse(second.isOwnerThread())
        val foreign =
            checkNotNull(
                first.start({}, {
                    started.countDown()
                    true
                }, {}),
            )
        val local =
            checkNotNull(
                second.start({}, {
                    started.countDown()
                    true
                }, {}),
            )
        assertTrue(started.await(2, TimeUnit.SECONDS))
        second.forCurrent(foreign) { forbidden.countDown() }
        second.forCurrent(local) {
            assertTrue(second.isOwnerThread())
            assertFalse(first.isOwnerThread())
            settled.countDown()
        }
        assertTrue(settled.await(2, TimeUnit.SECONDS))
        assertEquals(1L, forbidden.count)
        first.stop(cleanup = {}, close = true)
        second.stop(cleanup = {}, close = true)
    }

    @Test
    fun staleTicketCannotPublishAfterNewGenerationStarts() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val firstStarted = CountDownLatch(1)
        val secondStarted = CountDownLatch(1)
        val staleRan = CountDownLatch(1)

        val first =
            executor.start(
                cleanup = {},
                start = {
                    firstStarted.countDown()
                    true
                },
                complete = {},
            ) ?: error("executor refused first start")
        assertTrue(firstStarted.await(2, TimeUnit.SECONDS))

        executor.start(
            cleanup = {},
            start = {
                secondStarted.countDown()
                true
            },
            complete = {},
        ) ?: error("executor refused second start")
        assertTrue(secondStarted.await(2, TimeUnit.SECONDS))

        executor.forCurrent(first) {
            staleRan.countDown()
        }

        assertFalse("stale ticket callback ran after a newer generation", staleRan.await(250, TimeUnit.MILLISECONDS))
        executor.stop(cleanup = {}, close = true)
    }

    @Test
    fun stopDuringBlockingStartWaitsAndThenCleansInOwnerOrder() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val enteredStart = CountDownLatch(1)
        val releaseStart = CountDownLatch(1)
        val stopComplete = CountDownLatch(1)
        val events = mutableListOf<String>()

        executor.start(
            cleanup = { events.add("cleanup") },
            start = {
                events.add("start")
                enteredStart.countDown()
                assertTrue(releaseStart.await(2, TimeUnit.SECONDS))
                true
            },
            complete = { events.add("stale-complete") },
        ) ?: error("executor refused start")

        assertTrue(enteredStart.await(2, TimeUnit.SECONDS))
        executor.stop(
            cleanup = { events.add("stop-cleanup") },
            complete = { _, cleaned ->
                assertTrue(cleaned)
                events.add("stop-complete")
                stopComplete.countDown()
            },
            close = true,
        )

        assertFalse(
            "stop raced cleanup against blocking native start",
            stopComplete.await(150, TimeUnit.MILLISECONDS),
        )
        releaseStart.countDown()
        assertTrue(stopComplete.await(2, TimeUnit.SECONDS))
        assertEquals(
            listOf("cleanup", "start", "cleanup", "stop-cleanup", "stop-complete"),
            events,
        )
    }

    @Test
    fun stopCompletionSettlesItsCallerEvenAfterNewerStartExists() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val blockerEntered = CountDownLatch(1)
        val releaseBlocker = CountDownLatch(1)
        val stopSettled = CountDownLatch(1)
        var stopWasCurrent = true
        var stopWasCleaned = false

        executor.start(
            cleanup = {},
            start = {
                blockerEntered.countDown()
                assertTrue(releaseBlocker.await(2, TimeUnit.SECONDS))
                true
            },
            complete = {},
        ) ?: error("executor refused blocker")
        assertTrue(blockerEntered.await(2, TimeUnit.SECONDS))

        executor.stop(
            cleanup = {},
            complete = { current, cleaned ->
                stopWasCurrent = current
                stopWasCleaned = cleaned
                stopSettled.countDown()
            },
        )
        executor.start(
            cleanup = {},
            start = { true },
            complete = {},
        ) ?: error("executor refused replacement")

        releaseBlocker.countDown()
        assertTrue(stopSettled.await(2, TimeUnit.SECONDS))
        assertFalse("older stop must not claim it still owns terminal UI state", stopWasCurrent)
        assertTrue(stopWasCleaned)
        executor.stop(cleanup = {}, close = true)
    }

    @Test
    fun supersededQueuedStartDisposesHandoffWithoutRunningOrPublishing() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val entered = CountDownLatch(1)
        val unblock = CountDownLatch(1)
        val discarded = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val events = java.util.concurrent.ConcurrentLinkedQueue<String>()
        val secret = OpenVpnCredentials(byteArrayOf(1), byteArrayOf(2))
        val token = OpenVpnProfileHandoff.stage("synthetic-profile", secret)
        try {
            executor.start(cleanup = {}, start = {
                entered.countDown()
                unblock.await(2, TimeUnit.SECONDS)
                true
            }, complete = {})
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            executor.start(cleanup = { events.add("cleanup") }, start = {
                events.add("start")
                true
            }, complete = { events.add("complete") }, finished = {
                OpenVpnProfileHandoff.discard(token)
                discarded.countDown()
            })
            executor.stop(cleanup = {}, complete = { _, _ -> closed.countDown() }, close = true)
            unblock.countDown()
            assertTrue(discarded.await(2, TimeUnit.SECONDS))
            assertTrue(closed.await(2, TimeUnit.SECONDS))
            assertTrue(events.isEmpty())
            assertTrue(secret.username.all { it == 0.toByte() })
            assertTrue(secret.password.all { it == 0.toByte() })
            assertEquals(null, OpenVpnProfileHandoff.take(token))
        } finally {
            unblock.countDown()
            executor.stop(cleanup = {}, close = true)
            OpenVpnProfileHandoff.discard(token)
        }
    }

    @Test
    fun requestDisposalDoesNotDependOnUiDispatch() {
        val deliveries = java.util.concurrent.LinkedBlockingQueue<() -> Unit>()
        val executor = VpnSessionExecutor(dispatch = { deliveries.add(it) })
        val finished = CountDownLatch(1)
        val events = java.util.concurrent.ConcurrentLinkedQueue<String>()
        try {
            executor.start(cleanup = {}, start = { true }, complete = {
                events.add("old-complete")
            }, finished = {
                events.add("old-finished")
                finished.countDown()
            })
            assertTrue(finished.await(2, TimeUnit.SECONDS))
            val oldDelivery = deliveries.poll(2, TimeUnit.SECONDS) ?: error("No delivery")
            executor.start(cleanup = {}, start = { true }, complete = {
                events.add("new-complete")
            }, finished = { events.add("new-finished") })
            oldDelivery()
            val newDelivery = deliveries.poll(2, TimeUnit.SECONDS) ?: error("No delivery")
            newDelivery()
            assertEquals(listOf("old-finished", "new-finished", "new-complete"), events.toList())
        } finally {
            executor.stop(cleanup = {}, close = true)
        }
    }

    @Test
    fun failedStartDisposesBeforePublishingAndRefusedStartLeavesCallerOwnership() {
        val executor = VpnSessionExecutor(dispatch = { it() })
        val completed = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val events = java.util.concurrent.ConcurrentLinkedQueue<String>()
        executor.start(cleanup = {}, start = { throw IllegalStateException("synthetic") }, complete = {
            assertFalse(it)
            events.add("complete")
            completed.countDown()
        }, finished = { events.add("finished") })
        assertTrue(completed.await(2, TimeUnit.SECONDS))
        executor.stop(cleanup = {}, complete = { _, _ -> closed.countDown() }, close = true)
        assertTrue(closed.await(2, TimeUnit.SECONDS))
        assertEquals(
            null,
            executor.start(
                cleanup = {},
                start = { true },
                complete = {},
                finished = { events.add("refused") },
            ),
        )
        assertEquals(listOf("finished", "complete"), events.toList())
    }
}
