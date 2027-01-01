package com.blackoutkit.vpn;

import java.util.HashMap;
import java.util.Map;

/** Private diagnostic. Kernel identities never leave this in-memory audit. */
final class LifecycleThreadIdentity {
    private Map<String, Integer> baseline;
    private Map<String, Integer> previous;

    static String identity(String tid, String stat) {
        // /proc/task/TID/stat has a parenthesized comm field that can
        // contain spaces or parentheses. Field 22 is the start time.
        int open = stat.indexOf(" (");
        int close = stat.lastIndexOf(')');
        if (!tid.matches("[1-9][0-9]{0,9}") || open < 1 || close <= open
                || !stat.substring(0, open).equals(tid)
                || close + 2 >= stat.length() || stat.charAt(close + 1) != ' ') {
            throw new IllegalArgumentException("Invalid task identity");
        }
        String[] fields = stat.substring(close + 2).trim().split("\\s+");
        if (fields.length < 20 || !fields[0].matches("[A-Za-z]")
                || !fields[19].matches("[0-9]{1,20}")) {
            throw new IllegalArgumentException("Invalid task start time");
        }
        return tid + ":" + fields[19];
    }

    String observe(Map<String, Integer> current) {
        if (current.isEmpty() || current.size() > 1024) {
            throw new IllegalArgumentException("Invalid thread identity inventory");
        }
        if (baseline == null) baseline = new HashMap<>(current);
        if (previous == null) previous = baseline;
        int retained = 0, prior = 0, newOther = 0;
        for (Map.Entry<String, Integer> entry : current.entrySet()) {
            if (baseline.containsKey(entry.getKey())) retained++;
            else if (entry.getValue() == 5) newOther++;
            if (previous.containsKey(entry.getKey())) prior++;
        }
        previous = new HashMap<>(current);
        return " baseline_retained=" + retained
                + " new_since_baseline=" + (current.size() - retained)
                + " previous_retained=" + prior + " new_other=" + newOther;
    }
}
