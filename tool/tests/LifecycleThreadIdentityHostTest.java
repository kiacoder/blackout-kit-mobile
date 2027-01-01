package com.blackoutkit.vpn;

import java.util.Map;

public final class LifecycleThreadIdentityHostTest {
    private static void equal(String expected, String actual) {
        if (!expected.equals(actual)) throw new AssertionError("Unexpected identity summary");
    }

    private static String stat(String tid, String start) {
        return tid + " (thread ) name) S" + " 0".repeat(18) + " " + start + " 0";
    }

    public static void main(String[] args) {
        String first = LifecycleThreadIdentity.identity("123", stat("123", "50"));
        String recycled = LifecycleThreadIdentity.identity("123", stat("123", "51"));
        equal("123:50", first);
        equal("123:51", recycled);
        for (String invalid : new String[]{stat("124", "50"), stat("123", "-1"), "123 (x) S 0"}) {
            try {
                LifecycleThreadIdentity.identity("123", invalid);
                throw new AssertionError("Malformed task stat admitted");
            } catch (IllegalArgumentException expected) {
                // Refused.
            }
        }
        LifecycleThreadIdentity audit = new LifecycleThreadIdentity();
        equal(" baseline_retained=2 new_since_baseline=0 previous_retained=2 new_other=0",
                audit.observe(Map.of(first, 5, "124:60", 4)));
        equal(" baseline_retained=1 new_since_baseline=2 previous_retained=1 new_other=1",
                audit.observe(Map.of(recycled, 5, "124:60", 4, "125:70", 2)));
        equal(" baseline_retained=1 new_since_baseline=1 previous_retained=2 new_other=1",
                audit.observe(Map.of(recycled, 5, "124:60", 4)));
        System.out.println("THREAD_IDENTITY_HOST_CONTRACT_PASS");
    }
}
