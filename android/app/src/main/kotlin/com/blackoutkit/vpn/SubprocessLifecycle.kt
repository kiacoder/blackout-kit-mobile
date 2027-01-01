package com.blackoutkit.vpn

private const val PROCESS_NANOS_PER_MILLI = 1_000_000L
private const val MONITOR_MAX_STOP_MS = 10_000L

/** Process lifecycle rules shared by the Android runner and JVM tests. */
internal class SubprocessLifecycle(
    private val isAlive: (Process) -> Boolean = ProcessCompat::isAlive,
    private val waitFor: (Process, Long) -> Boolean = ProcessCompat::waitForExit,
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
    private val forceStop: (Process) -> Unit = ProcessCompat::forceStop,
) {
    fun awaitStartup(
        processes: List<Process>,
        timeoutMs: Long,
        pollMs: Long = 50,
    ): String? {
        val deadline = System.nanoTime() + timeoutMs * PROCESS_NANOS_PER_MILLI
        while (System.nanoTime() < deadline) {
            val exited = processes.firstOrNull { !isAlive(it) }
            if (exited != null) {
                return try {
                    "Engine process exited during startup (code ${exited.exitValue()})."
                } catch (_: IllegalThreadStateException) {
                    "Engine process exited during startup."
                }
            }
            val remainingMs = ((deadline - System.nanoTime()).coerceAtLeast(0) / PROCESS_NANOS_PER_MILLI)
            if (remainingMs == 0L) break
            sleep(minOf(pollMs, remainingMs))
        }
        return if (processes.all(isAlive)) null else "Engine process exited during startup."
    }

    fun exitedProcess(processes: List<Process>): Process? = processes.firstOrNull { !isAlive(it) }

    /** Bounded TERM -> KILL cleanup; never discard a live process after TERM. */
    fun stop(
        processes: List<Process>,
        graceMs: Long = 500,
    ) {
        require(graceMs > 0)
        val children = processes.asReversed().distinct()
        val cleanup = CleanupState()
        try {
            // Signal all children first, then drain each independently.
            for (process in children) {
                cleanup.attempt { if (isAlive(process)) process.destroy() }
            }
            for (process in children) {
                cleanup.attempt { drain(process, graceMs, cleanup) }
            }
            cleanup.failure?.let { throw it }
        } finally {
            cleanup.restoreInterrupt()
        }
    }

    private fun drain(
        process: Process,
        graceMs: Long,
        cleanup: CleanupState,
    ) {
        if (!isAlive(process) || cleanup.awaitExit { waitFor(process, graceMs) }) return
        if (!isAlive(process)) return
        // A failed wait is not evidence of exit. Attempt escalation and
        // confirmation independently; callers still retain unresolved handles.
        cleanup.attempt { forceStop(process) }
        cleanup.awaitExit { waitFor(process, graceMs) }
    }

    private class CleanupState {
        private var interrupted = Thread.interrupted()
        var failure: Exception? = null
            private set

        private fun record(error: Exception) {
            if (failure == null) failure = error
        }

        // Process implementations and injected platform adapters may throw
        // different exceptions. Isolate failures per child, then rethrow the
        // first one after all siblings have received cleanup. Do not catch Error.
        @Suppress("TooGenericExceptionCaught")
        fun attempt(action: () -> Unit) {
            try {
                action()
            } catch (error: InterruptedException) {
                interrupted = true
                record(error)
            } catch (error: Exception) {
                record(error)
            }
        }

        @Suppress("TooGenericExceptionCaught")
        fun awaitExit(action: () -> Boolean): Boolean =
            try {
                action()
            } catch (_: InterruptedException) {
                interrupted = true
                false
            } catch (error: Exception) {
                record(error)
                false
            }

        fun restoreInterrupt() {
            if (interrupted) Thread.currentThread().interrupt()
        }
    }

    fun waitForExit(
        process: Process,
        timeoutMs: Long,
    ): Boolean = waitFor(process, timeoutMs)
}

/** Serialized owner of one monitor thread; retain the handle until it exits. */
internal class OwnedEngineMonitor {
    private var thread: Thread? = null
    private var cancelled: java.util.concurrent.atomic.AtomicBoolean? = null

    fun start(run: (java.util.concurrent.atomic.AtomicBoolean) -> Unit) {
        check(thread == null) { "Previous engine monitor cleanup pending" }
        val flag =
            java.util.concurrent.atomic
                .AtomicBoolean(false)
        val worker =
            Thread({ run(flag) }, "blackout-engine-monitor").apply {
                isDaemon = true
            }
        cancelled = flag
        thread = worker
        worker.start()
    }

    /** Cancellation is not proof of exit; a timed-out handle remains owned. */
    fun stop(timeoutMs: Long = 500): Boolean {
        require(timeoutMs in 1..MONITOR_MAX_STOP_MS)
        val worker = thread
        return if (worker == null) {
            true
        } else {
            cancelled?.set(true)
            worker.interrupt()
            worker !== Thread.currentThread() && drainWorker(worker, timeoutMs)
        }
    }

    private fun drainWorker(
        worker: Thread,
        timeoutMs: Long,
    ): Boolean {
        val deadline =
            System.nanoTime() +
                java.util.concurrent.TimeUnit.MILLISECONDS
                    .toNanos(timeoutMs)
        var interrupted = Thread.interrupted()
        try {
            while (worker.isAlive) {
                val remaining = deadline - System.nanoTime()
                if (remaining <= 0) return false
                try {
                    // Positive rounding prevents an accidental unbounded join.
                    worker.join((remaining + PROCESS_NANOS_PER_MILLI - 1) / PROCESS_NANOS_PER_MILLI)
                } catch (_: InterruptedException) {
                    interrupted = true
                }
            }
            thread = null
            cancelled = null
            return true
        } finally {
            if (interrupted) Thread.currentThread().interrupt()
        }
    }
}
