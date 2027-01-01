package com.blackoutkit.vpn

/** Parse only the bounded fixed-byte diagnostic protocol, never raw native logs. */
internal object HookTraceSummary {
    private const val MAX_EVENTS = 256
    private val stages =
        linkedMapOf(
            'E' to "entered",
            'C' to "control",
            'D' to "dial_failed",
            'U' to "unix_connected",
            'T' to "transport_failed",
            'W' to "write_failed",
            'S' to "sent",
            'R' to "ack_failed",
            'A' to "acknowledged",
            'X' to "control_failed",
        )

    fun parse(bytes: ByteArray): String? {
        if (bytes.isEmpty() || bytes.size > MAX_EVENTS || bytes[0] != 'I'.code.toByte()) return null
        return summarizeEvents(bytes)
    }

    private fun summarizeEvents(bytes: ByteArray): String? {
        val counts = stages.keys.associateWith { 0 }.toMutableMap()
        for (index in 1 until bytes.size) {
            val stage = bytes[index].toInt().toChar()
            val previous = counts[stage] ?: return null
            counts[stage] = previous + 1
        }
        return "events=${bytes.size} capped=${bytes.size == MAX_EVENTS} " +
            stages.entries.joinToString(" ") { (stage, label) -> "$label=${counts.getValue(stage)}" }
    }
}
