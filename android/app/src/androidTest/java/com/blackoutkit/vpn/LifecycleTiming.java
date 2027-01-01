package com.blackoutkit.vpn;

import android.os.SystemClock;
import java.io.File;

/** Private instrumentation only. Own-process counts, never device-wide identities. */
final class LifecycleTiming {
    private long started, ready, verified, stopping, stopped;
    private int fdBefore, threadsBefore, fdAfter, threadsAfter;

    static int cycles(String raw) {
        if (raw == null || !raw.matches("[1-9][0-9]{0,2}")) throw new AssertionError("Invalid cycle count");
        int count = Integer.parseInt(raw);
        if (count > 100) throw new AssertionError("Invalid cycle count");
        return count;
    }

    private static int count(String path) {
        String[] names = new File(path).list();
        if (names == null || names.length == 0) throw new AssertionError("Process inventory unavailable");
        for (String name : names) {
            if (!name.matches("[0-9]+")) throw new AssertionError("Invalid process inventory");
        }
        return names.length;
    }

    void begin() {
        fdBefore = count("/proc/self/fd");
        threadsBefore = count("/proc/self/task");
        started = SystemClock.elapsedRealtimeNanos();
    }

    void engineReady() { ready = SystemClock.elapsedRealtimeNanos(); }
    void trafficReady() { verified = SystemClock.elapsedRealtimeNanos(); }
    void beginStop() { stopping = SystemClock.elapsedRealtimeNanos(); }

    void stopped() {
        stopped = SystemClock.elapsedRealtimeNanos();
        // Let asynchronous framework callbacks settle, but exclude this fixed
        // observation delay from teardown timing.
        SystemClock.sleep(250);
        fdAfter = count("/proc/self/fd");
        threadsAfter = count("/proc/self/task");
    }

    String sample(String engine, int index) {
        if (started <= 0 || ready <= started || verified <= ready
                || stopping < verified || stopped <= stopping) {
            throw new AssertionError("Incomplete lifecycle timing");
        }
        return "BLACKOUT_LIFECYCLE_SAMPLE engine=" + engine + " cycle=" + index
                + " ready_ns=" + (ready - started) + " traffic_ns=" + (verified - started)
                + " stop_ns=" + (stopped - stopping) + " fd_before=" + fdBefore + " fd_after=" + fdAfter
                + " threads_before=" + threadsBefore + " threads_after=" + threadsAfter + "\n";
    }
}
