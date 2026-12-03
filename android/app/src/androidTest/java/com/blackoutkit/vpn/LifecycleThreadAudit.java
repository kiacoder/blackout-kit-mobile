package com.blackoutkit.vpn;

import android.os.SystemClock;
import android.os.Process;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.IOException;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;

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
        if (name.startsWith("blackout-openvp") || name.equals("-openvpn-native")) return 0;
        if (name.startsWith("blackout-vpn-se") || name.equals("out-vpn-session")) return 1;
        if (name.startsWith("Binder:") || name.startsWith("HwBinder:")
                || name.startsWith("binder:") || name.startsWith("hwbinder:")) return 2;
        if (name.startsWith("Jit thread pool") || name.startsWith("HeapTaskDaemon")
                || name.startsWith("ReferenceQueueD") || name.startsWith("FinalizerDaemon")
                || name.startsWith("FinalizerWatchd") || name.startsWith("Signal Catcher")
                || name.startsWith("Profile Saver") || name.startsWith("JDWP")
                || name.startsWith("GC Thread")) return 3;
        if (name.equals("main")) return 4;
        return 5;
    }

    private static String identity(String tid) throws IOException {
        try (BufferedReader reader = new BufferedReader(
                new FileReader("/proc/self/task/" + tid + "/stat"))) {
            String stat = reader.readLine();
            if (stat == null || stat.length() > 4096) throw new IOException("Task stat unavailable");
            try {
                return LifecycleThreadIdentity.identity(tid, stat);
            } catch (IllegalArgumentException invalid) {
                throw new IOException("Task identity unavailable");
            }
        }
    }

    static String snapshot(String stage, LifecycleThreadIdentity audit) throws IOException {
        // A disappearing thread invalidates a snapshot. Retry only the
        // inventory observation, never a connection or payload check.
        for (int attempt = 0; attempt < 3; attempt++) {
            try {
                String[] ids = inventory();
                int[] counts = new int[CLASSES.length];
                Map<String, Integer> identities = new HashMap<>();
                for (String id : ids) {
                    String before = audit == null ? null : identity(id);
                    try (BufferedReader reader = new BufferedReader(
                            new FileReader("/proc/self/task/" + id + "/comm"))) {
                        String name = reader.readLine();
                        if (name == null || name.isEmpty()) throw new IOException("Thread name unavailable");
                        int kind = id.equals(Integer.toString(Process.myPid())) ? 4 : category(name);
                        counts[kind]++;
                        if (audit != null) {
                            if (!before.equals(identity(id)) || identities.put(before, kind) != null) {
                                throw new IOException("Thread identity changed");
                            }
                        }
                    }
                }
                if (!Arrays.equals(ids, inventory())) throw new IOException("Thread inventory changed");
                StringBuilder row = new StringBuilder("BLACKOUT_THREAD_AUDIT stage=")
                        .append(stage).append(" total=").append(ids.length);
                for (int i = 0; i < CLASSES.length; i++) {
                    row.append(" ").append(CLASSES[i]).append("=").append(counts[i]);
                }
                if (audit != null) row.append(audit.observe(identities));
                return row.append("\n").toString();
            } catch (IOException changed) {
                if (attempt == 2) throw changed;
                SystemClock.sleep(25);
            }
        }
        throw new IOException("Thread inventory unavailable");
    }
}
