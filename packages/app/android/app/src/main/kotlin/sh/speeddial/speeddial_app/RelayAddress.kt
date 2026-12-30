package sh.speeddial.speeddial_app

import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets

/**
 * Parses SpeedDial anonymous relay endpoint URIs (`speeddial+relay://v1/<pubKey>[?relay=...]`)
 * and derives the client WebSocket URL (`<relayUrl>/<roomId>?role=client`), matching
 * `packages/protocol/lib/src/relay.dart`.
 */
internal data class RelayAddress(
    val publicKey: ByteArray,
    val relayUrl: String = DEFAULT_RELAY_URL,
) {
    val roomId: String by lazy { deriveRoomId(publicKey) }

    fun clientWebSocketUrl(): String {
        val base = relayUrl.trimEnd('/')
        return "$base/$roomId?role=client"
    }

    companion object {
        const val DEFAULT_RELAY_URL = "wss://speeddial.sh/api/relay/v1"
        const val RELAY_SCHEME = "speeddial+relay"
        const val CLOSE_DAEMON_OFFLINE = 4404
        const val CLOSE_REJECTED = 4403
        const val CLOSE_ROOM_FULL = 4429
        const val CLOSE_REPLACED = 4409

        private const val ROOM_PREFIX = "speeddial-relay-room-v1:"
        private val BASE64_URL_CHARS =
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

        fun isRelayEndpointUrl(raw: String): Boolean =
            raw.trim().lowercase().startsWith("$RELAY_SCHEME://")

        fun tryParseEndpointUrl(raw: String): RelayAddress? {
            val trimmed = raw.trim()
            if (!isRelayEndpointUrl(trimmed)) return null
            val uri = try {
                URI(trimmed)
            } catch (_: Exception) {
                return null
            }
            if (!RELAY_SCHEME.equals(uri.scheme, ignoreCase = true) || uri.host != "v1") {
                return null
            }
            val segments = (uri.rawPath ?: "").split('/').filter { it.isNotEmpty() }
            if (segments.size != 1) return null
            val key = decodeKeyBase64Url(segments[0]) ?: return null
            val relayParam = parseQueryParam(uri.rawQuery, "relay")?.trim()
            val relayUrl = if (relayParam.isNullOrEmpty()) {
                DEFAULT_RELAY_URL
            } else {
                normalizeRelayBaseUrl(relayParam) ?: return null
            }
            return RelayAddress(publicKey = key, relayUrl = relayUrl)
        }

        fun deriveRoomId(publicKey: ByteArray): String {
            require(publicKey.size == NoiseConstants.KEY_LENGTH)
            val prefix = ROOM_PREFIX.toByteArray(StandardCharsets.UTF_8)
            val input = ByteArray(prefix.size + publicKey.size)
            System.arraycopy(prefix, 0, input, 0, prefix.size)
            System.arraycopy(publicKey, 0, input, prefix.size, publicKey.size)
            return encodeBase64UrlNoPad(noiseSha256(input))
        }

        private fun normalizeRelayBaseUrl(raw: String): String? {
            val uri = try {
                URI(raw.trim())
            } catch (_: Exception) {
                return null
            }
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme != "wss" && scheme != "ws") return null
            if (uri.host.isNullOrEmpty() ||
                !uri.userInfo.isNullOrEmpty() ||
                uri.rawQuery != null ||
                uri.rawFragment != null
            ) {
                return null
            }
            var path = uri.rawPath ?: ""
            while (path.endsWith("/") && path.length > 1) {
                path = path.substring(0, path.length - 1)
            }
            if (path.isEmpty() || path == "/") {
                path = "/api/relay/v1"
            }
            val portPart = if (uri.port != -1) ":${uri.port}" else ""
            return "$scheme://${uri.host}$portPart$path"
        }

        private fun parseQueryParam(rawQuery: String?, name: String): String? {
            if (rawQuery.isNullOrEmpty()) return null
            for (pair in rawQuery.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val key = if (eq >= 0) pair.substring(0, eq) else pair
                if (decodePercent(key) == name) {
                    val value = if (eq >= 0) pair.substring(eq + 1) else ""
                    return decodePercent(value)
                }
            }
            return null
        }

        private fun decodePercent(raw: String): String = try {
            URLDecoder.decode(raw, "UTF-8")
        } catch (_: Exception) {
            raw
        }

        internal fun encodeBase64UrlNoPad(bytes: ByteArray): String {
            val out = StringBuilder((bytes.size * 4 + 2) / 3)
            var i = 0
            while (i < bytes.size) {
                val b0 = bytes[i].toInt() and 0xff
                val has1 = i + 1 < bytes.size
                val has2 = i + 2 < bytes.size
                val b1 = if (has1) bytes[i + 1].toInt() and 0xff else 0
                val b2 = if (has2) bytes[i + 2].toInt() and 0xff else 0
                out.append(BASE64_URL_CHARS[b0 ushr 2])
                out.append(BASE64_URL_CHARS[((b0 and 0x03) shl 4) or (b1 ushr 4)])
                if (has1) {
                    out.append(BASE64_URL_CHARS[((b1 and 0x0f) shl 2) or (b2 ushr 6)])
                }
                if (has2) {
                    out.append(BASE64_URL_CHARS[b2 and 0x3f])
                }
                i += 3
            }
            return out.toString()
        }

        internal fun decodeKeyBase64Url(raw: String): ByteArray? {
            val trimmed = raw.trim()
            if (trimmed.length != 43 && !(trimmed.length == 44 && trimmed[43] == '=')) {
                return null
            }
            val clean = if (trimmed.length == 44) trimmed.substring(0, 43) else trimmed
            val out = ByteArray(NoiseConstants.KEY_LENGTH)
            var inIdx = 0
            var outIdx = 0
            while (inIdx < clean.length) {
                val c0 = decodeBase64UrlChar(clean[inIdx++])
                val c1 = decodeBase64UrlChar(clean[inIdx++])
                if (c0 < 0 || c1 < 0) return null
                out[outIdx++] = ((c0 shl 2) or (c1 ushr 4)).toByte()
                if (inIdx < clean.length) {
                    val c2 = decodeBase64UrlChar(clean[inIdx++])
                    if (c2 < 0) return null
                    out[outIdx++] = (((c1 and 0x0f) shl 4) or (c2 ushr 2)).toByte()
                    if (inIdx < clean.length) {
                        val c3 = decodeBase64UrlChar(clean[inIdx++])
                        if (c3 < 0) return null
                        out[outIdx++] = (((c2 and 0x03) shl 6) or c3).toByte()
                    }
                }
            }
            return if (outIdx == NoiseConstants.KEY_LENGTH) out else null
        }

        private fun decodeBase64UrlChar(ch: Char): Int = when (ch) {
            in 'A'..'Z' -> ch - 'A'
            in 'a'..'z' -> ch - 'a' + 26
            in '0'..'9' -> ch - '0' + 52
            '-' -> 62
            '_' -> 63
            else -> -1
        }
    }
}
