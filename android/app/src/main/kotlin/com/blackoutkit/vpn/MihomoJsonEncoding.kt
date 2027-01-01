package com.blackoutkit.vpn

/**
 * Android JSONObject escapes forward slashes; the pinned Mihomo YAML parser
 * rejects that optional JSON escape. Normalize only complete escape pairs,
 * preserving escaped backslashes and every other character.
 */
internal object MihomoJsonEncoding {
    fun forNative(json: String): String =
        buildString(json.length) {
            var index = 0
            var quoted = false
            while (index < json.length) {
                val current = json[index++]
                if (quoted && current == '\\' && index < json.length) {
                    val next = json[index++]
                    if (next != '/') append(current)
                    append(next)
                } else {
                    if (current == '"') quoted = !quoted
                    append(current)
                }
            }
        }
}
