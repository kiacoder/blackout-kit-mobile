package com.blackoutkit.vpn;

import android.os.SystemClock;
import android.os.Process;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.IOException;
import java.util.Arrays;

/** Private instrumentation: aggregate own-process thread classes, never names or IDs. */
final class LifecycleThreadAudit {
    private static final String[] CLASSES = {
        "vpn_worker", "session_executor", "binder", "runtime", "main", "other"
    };

    private static String[] inventory() throws IOException {
        String[] ids = new File("/proc/self/task").list();
        if (ids == null || ids.length == 0 || ids.length > 1024) {
            throw new IOException("Thread inventory unavailable");
        }
        for (String id : ids) {
            if (!id.matches("[0-9]+")) throw new IOException("Invalid thread inventory");
        }
        Arrays.sort(ids);
        return ids;
    }

    private static int category(String name) {
        // Linux comm is truncated at 15 bytes. These prefixes match the
        // explicitly named application workers, not arbitrary thread names.
        if (name.startsWith("blackout-openvp")) return 0;
        if (name.startsWith("blackout-vpn-se")) return 1;
        if (name.startsWith("Binder:") || name.startsWith("HwBinder:")) return 2;
        if (name.startsWith("Jit thread pool") || name.startsWith("HeapTaskDaemon")
                || name.startsWith("ReferenceQueueD") || name.startsWith("FinalizerDaemon")
                || name.startsWith("FinalizerWatchd") || name.startsWith("Signal Catcher")
                || name.startsWith("Profile Saver") || name.startsWith("JDWP")
                || name.startsWith("GC Thread")) return 3;
        if (name.equals("main")) return 4;
        return 5;
    }

    static String snapshot(String stage) throws IOException {
        // A disappearing thread invalidates a snapshot. Retry only the
        // inventory observation, never a connection or payload check.
        for (int attempt = 0; attempt < 3; attempt++) {
            try {
                String[] ids = inventory();
                int[] counts = new int[CLASSES.length];
                for (String id : ids) {
                    try (BufferedReader reader = new BufferedReader(
                            new FileReader("/proc/self/task/" + id + "/comm"))) {
                        String name = reader.readLine();
                        if (name == null || name.isEmpty()) throw new IOException("Thread name unavailable");
                        counts[id.equals(Integer.toString(Process.myPid())) ? 4 : category(name)]++;
                    }
                }
                if (!Arrays.equals(ids, inventory())) throw new IOException("Thread inventory changed");
                StringBuilder row = new StringBuilder("BLACKOUT_THREAD_AUDIT stage=")
                        .append(stage).append(" total=").append(ids.length);
                for (int i = 0; i < CLASSES.length; i++) {
                    row.append(" ").append(CLASSES[i]).append("=").append(counts[i]);
                }
                return row.append("\n").toString();
            } catch (IOException changed) {
                if (attempt == 2) throw changed;
                SystemClock.sleep(25);
            }
        }
        throw new IOException("Thread inventory unavailable");
    }
}
