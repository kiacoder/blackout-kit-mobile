/**
 * BlackoutCore — Unified In-House Native VPN & Proxy Engine
 * Clean C-ABI Interface for Android (VpnService) & iOS (PacketTunnelProvider)
 */

#ifndef BLACKOUT_CORE_H
#define BLACKOUT_CORE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Status / Return Codes */
#define BLACKOUT_OK 0
#define BLACKOUT_ERR_INVALID_PARAM -1
#define BLACKOUT_ERR_ALREADY_RUNNING -2
#define BLACKOUT_ERR_NOT_RUNNING -3
#define BLACKOUT_ERR_CONFIG_PARSE -4
#define BLACKOUT_ERR_NETSTACK -5
#define BLACKOUT_ERR_DIAL -6
#define BLACKOUT_ERR_INTERNAL -99

/**
 * Tunnel Statistics
 */
typedef struct {
    uint64_t tx_bytes;
    uint64_t rx_bytes;
    uint64_t tx_packets;
    uint64_t rx_packets;
    uint32_t active_connections;
} blackout_stats_t;

/**
 * Initializes the async runtime and logging subscriber.
 * Must succeed before blackout_start. Safe to call multiple times.
 *
 * @param log_level 0=error, 1=warn, 2=info, 3=debug, 4=trace
 * @return BLACKOUT_OK on success
 */
int32_t blackout_init(int32_t log_level);

/**
 * Starts an experimental, not production-approved session.
 * On Unix, pass a valid borrowed nonblocking TUN descriptor; the core
 * duplicates it once without changing its flags or closing the original.
 * The caller must keep the original valid during start and own its release.
 * Windows TUN start and iOS integration are not implemented or verified.
 *
 * @param tun_fd Valid open file descriptor to the TUN interface
 * @param config_json Null-terminated JSON string containing proxy options
 * @return BLACKOUT_OK on success, or negative error code
 */
int32_t blackout_start(int32_t tun_fd, const char* config_json);

/**
 * Signals stop and waits up to two seconds for the main session task to exit.
 * Call from an ordinary host thread, not a Tokio runtime worker.
 * On timeout, the session remains reserved and replacement is refused until
 * completion. Normal session shutdown cancels and joins its tracked TCP pumps.
 * This is not a guarantee of cancellation of external blocking resolver work.
 * Safe to call even if the engine is stopped.
 *
 * @return BLACKOUT_OK on confirmed main-session exit, or negative error code
 */
int32_t blackout_stop(void);

/**
 * Checks whether the session is marked active (not proof of packet forwarding).
 *
 * @return true if running, false otherwise
 */
bool blackout_is_running(void);

/**
 * Copies the current tunnel stats into the provided buffer.
 *
 * @param stats Pointer to blackout_stats_t buffer
 * @return BLACKOUT_OK on success
 */
int32_t blackout_get_stats(blackout_stats_t* stats);

/**
 * Retrieves the last error message recorded by the engine.
 *
 * @param buffer Output char buffer
 * @param max_len Maximum bytes to copy (including null terminator)
 * @return Length of copied error message
 */
int32_t blackout_get_last_error(char* buffer, int32_t max_len);

/**
 * Returns a static string representing the engine version.
 */
const char* blackout_version(void);

#ifdef __cplusplus
}
#endif

#endif /* BLACKOUT_CORE_H */
