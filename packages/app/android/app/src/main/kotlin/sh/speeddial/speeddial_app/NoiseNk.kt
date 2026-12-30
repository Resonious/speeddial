package sh.speeddial.speeddial_app

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.zip.DataFormatException
import java.util.zip.Deflater
import java.util.zip.Inflater
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Pure-Kotlin `Noise_NK_25519_ChaChaPoly_SHA256` initiator and encrypted
 * transport framing matching `packages/protocol/lib/src/noise_nk.dart`.
 *
 * Uses pure-Kotlin RFC 7748 X25519 and RFC 8439 ChaCha20-Poly1305 alongside
 * standard JCA SHA-256 / HMAC-SHA256 so background notification replies work
 * identically across all Android API levels (API 24+) and JVM unit tests
 * without adding runtime dependencies.
 */
class NoiseException(message: String, cause: Throwable? = null) :
    Exception(message, cause)

internal object NoiseConstants {
    const val PROTOCOL_NAME = "Noise_NK_25519_ChaChaPoly_SHA256"
    const val PROLOGUE = "speeddial-relay-v1"
    const val TAG_LENGTH = 16
    const val KEY_LENGTH = 32
    const val MAX_MESSAGE_BYTES = 65535
    const val MAX_CHUNK_PLAINTEXT_BYTES = 65000
    const val MAX_FRAME_BYTES = 64 * 1024 * 1024
    const val COMPRESSION_MIN_BYTES = 512

    const val CAPS_PREFIX = "sd-caps:"
    const val CAP_ZLIB = "zlib"

    const val MAX_NONCE = 0x001fffffffffffffL // 2^53 - 1

    const val FLAG_CONTINUATION: Byte = 0x00
    const val FLAG_FINAL: Byte = 0x01
    const val FLAG_KEEPALIVE: Byte = 0x02
    const val FLAG_FINAL_ZLIB: Byte = 0x03
}

internal data class NoiseKeyPair(
    val privateKey: ByteArray,
    val publicKey: ByteArray,
) {
    companion object {
        private val secureRandom = SecureRandom()

        fun generate(): NoiseKeyPair {
            val seed = ByteArray(NoiseConstants.KEY_LENGTH)
            secureRandom.nextBytes(seed)
            return fromPrivateKey(seed)
        }

        fun fromPrivateKey(privateKey: ByteArray): NoiseKeyPair {
            if (privateKey.size != NoiseConstants.KEY_LENGTH) {
                throw NoiseException(
                    "X25519 private key must be ${NoiseConstants.KEY_LENGTH} bytes",
                )
            }
            val clamped = X25519.clampPrivateKey(privateKey)
            val pub = X25519.publicKey(clamped)
            return NoiseKeyPair(privateKey = clamped, publicKey = pub)
        }
    }
}

internal fun encodeNoiseRelayCapabilities(zlib: Boolean): ByteArray {
    if (!zlib) return ByteArray(0)
    return (NoiseConstants.CAPS_PREFIX + NoiseConstants.CAP_ZLIB)
        .toByteArray(StandardCharsets.UTF_8)
}

internal fun parseNoiseRelayCapabilities(payload: ByteArray): Boolean {
    if (payload.isEmpty()) return false
    val decoded = String(payload, StandardCharsets.UTF_8)
    if (!decoded.startsWith(NoiseConstants.CAPS_PREFIX)) return false
    val rest = decoded.substring(NoiseConstants.CAPS_PREFIX.length)
    return rest.split(',').any { it.trim() == NoiseConstants.CAP_ZLIB }
}

internal class NoiseCipherState(key: ByteArray? = null) {
    private var keyBytes: ByteArray? = null
    var nonce: Long = 0L
        private set

    init {
        if (key != null) initializeKey(key)
    }

    fun initializeKey(key: ByteArray) {
        if (key.size != NoiseConstants.KEY_LENGTH) {
            throw NoiseException("Cipher key must be ${NoiseConstants.KEY_LENGTH} bytes")
        }
        keyBytes = key.copyOf()
        nonce = 0L
    }

    fun encryptWithAd(associatedData: ByteArray, plaintext: ByteArray): ByteArray {
        val k = keyBytes ?: return plaintext.copyOf()
        if (nonce >= NoiseConstants.MAX_NONCE) {
            throw NoiseException("Noise cipher nonce exhausted")
        }
        val nonceBytes = encodeNoiseNonce(nonce++)
        return ChaCha20Poly1305.encrypt(k, nonceBytes, associatedData, plaintext)
    }

    fun decryptWithAd(associatedData: ByteArray, ciphertext: ByteArray): ByteArray {
        val k = keyBytes ?: return ciphertext.copyOf()
        if (nonce >= NoiseConstants.MAX_NONCE) {
            throw NoiseException("Noise cipher nonce exhausted")
        }
        if (ciphertext.size < NoiseConstants.TAG_LENGTH) {
            throw NoiseException("Ciphertext shorter than AEAD tag")
        }
        val nonceBytes = encodeNoiseNonce(nonce)
        val plain = ChaCha20Poly1305.decrypt(k, nonceBytes, associatedData, ciphertext)
        nonce++
        return plain
    }

    companion object {
        private fun encodeNoiseNonce(nonce: Long): ByteArray {
            val out = ByteArray(12)
            out[4] = (nonce and 0xffL).toByte()
            out[5] = ((nonce ushr 8) and 0xffL).toByte()
            out[6] = ((nonce ushr 16) and 0xffL).toByte()
            out[7] = ((nonce ushr 24) and 0xffL).toByte()
            out[8] = ((nonce ushr 32) and 0xffL).toByte()
            out[9] = ((nonce ushr 40) and 0xffL).toByte()
            out[10] = ((nonce ushr 48) and 0xffL).toByte()
            out[11] = ((nonce ushr 56) and 0xffL).toByte()
            return out
        }
    }
}

internal class NoiseSymmetricState(protocolName: String) {
    private val cipher = NoiseCipherState()
    private var ck: ByteArray
    private var h: ByteArray

    init {
        val nameBytes = protocolName.toByteArray(StandardCharsets.UTF_8)
        h = if (nameBytes.size <= 32) {
            ByteArray(32).also { System.arraycopy(nameBytes, 0, it, 0, nameBytes.size) }
        } else {
            noiseSha256(nameBytes)
        }
        ck = h.copyOf()
    }

    val handshakeHash: ByteArray
        get() = h.copyOf()

    fun mixKey(inputKeyMaterial: ByteArray) {
        val (nextCk, tempK) = hkdf2(ck, inputKeyMaterial)
        ck = nextCk
        cipher.initializeKey(tempK)
    }

    fun mixHash(data: ByteArray) {
        val combined = ByteArray(h.size + data.size)
        System.arraycopy(h, 0, combined, 0, h.size)
        System.arraycopy(data, 0, combined, h.size, data.size)
        h = noiseSha256(combined)
    }

    fun encryptAndHash(plaintext: ByteArray): ByteArray {
        val ciphertext = cipher.encryptWithAd(h, plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    fun decryptAndHash(ciphertext: ByteArray): ByteArray {
        val plaintext = cipher.decryptWithAd(h, ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    fun split(): Pair<NoiseCipherState, NoiseCipherState> {
        val (k1, k2) = hkdf2(ck, EMPTY_BYTES)
        return NoiseCipherState(k1) to NoiseCipherState(k2)
    }
}

internal class NoiseNkInitiator(
    remoteStaticPublicKey: ByteArray,
    prologue: ByteArray = NoiseConstants.PROLOGUE.toByteArray(StandardCharsets.UTF_8),
    private val ephemeralOverride: NoiseKeyPair? = null,
) {
    private val remoteStaticPublicKey: ByteArray = remoteStaticPublicKey.copyOf()
    private val symmetric = NoiseSymmetricState(NoiseConstants.PROTOCOL_NAME)
    private var ephemeral: NoiseKeyPair? = null
    private var sentMsg1 = false
    private var completed = false

    init {
        if (this.remoteStaticPublicKey.size != NoiseConstants.KEY_LENGTH) {
            throw NoiseException(
                "Remote static public key must be ${NoiseConstants.KEY_LENGTH} bytes",
            )
        }
        symmetric.mixHash(prologue)
        // Pre-message: <- s
        symmetric.mixHash(this.remoteStaticPublicKey)
    }

    fun writeMessage1(payload: ByteArray = EMPTY_BYTES): ByteArray {
        if (sentMsg1) throw NoiseException("Handshake message 1 already sent")
        sentMsg1 = true
        val e = ephemeralOverride ?: NoiseKeyPair.generate()
        ephemeral = e
        symmetric.mixHash(e.publicKey)
        val es = X25519.dh(e.privateKey, remoteStaticPublicKey)
        symmetric.mixKey(es)
        val encryptedPayload = symmetric.encryptAndHash(payload)
        val out = ByteArray(e.publicKey.size + encryptedPayload.size)
        System.arraycopy(e.publicKey, 0, out, 0, e.publicKey.size)
        System.arraycopy(encryptedPayload, 0, out, e.publicKey.size, encryptedPayload.size)
        if (out.size > NoiseConstants.MAX_MESSAGE_BYTES) {
            throw NoiseException("Handshake message 1 exceeds Noise max size")
        }
        return out
    }

    data class HandshakeResult(
        val payload: ByteArray,
        val transport: NoiseTransport,
    )

    fun readMessage2(message: ByteArray): HandshakeResult {
        if (!sentMsg1 || completed) {
            throw NoiseException("Invalid handshake state for message 2")
        }
        if (message.size < NoiseConstants.KEY_LENGTH + NoiseConstants.TAG_LENGTH ||
            message.size > NoiseConstants.MAX_MESSAGE_BYTES
        ) {
            throw NoiseException("Invalid handshake message 2 length")
        }
        val re = message.copyOfRange(0, NoiseConstants.KEY_LENGTH)
        symmetric.mixHash(re)
        val ee = X25519.dh(ephemeral!!.privateKey, re)
        symmetric.mixKey(ee)
        val payload = symmetric.decryptAndHash(
            message.copyOfRange(NoiseConstants.KEY_LENGTH, message.size),
        )
        completed = true
        val (sendCipher, recvCipher) = symmetric.split()
        return HandshakeResult(
            payload = payload,
            transport = NoiseTransport(
                sendCipher = sendCipher,
                recvCipher = recvCipher,
                handshakeHash = symmetric.handshakeHash,
            ),
        )
    }
}

internal class NoiseTransport(
    private val sendCipher: NoiseCipherState,
    private val recvCipher: NoiseCipherState,
    handshakeHash: ByteArray,
    private val maxFrameBytes: Int = NoiseConstants.MAX_FRAME_BYTES,
    var compressionEnabled: Boolean = false,
) {
    val handshakeHash: ByteArray = handshakeHash.copyOf()
    private val reassembly = ByteArrayOutputStream()

    fun encryptTextFrame(text: String, compress: Boolean = true): List<ByteArray> {
        val utf8Bytes = text.toByteArray(StandardCharsets.UTF_8)
        if (utf8Bytes.size > maxFrameBytes) {
            throw NoiseException("Frame length ${utf8Bytes.size} exceeds max $maxFrameBytes bytes")
        }
        if (utf8Bytes.isEmpty()) {
            return listOf(
                sendCipher.encryptWithAd(EMPTY_BYTES, byteArrayOf(NoiseConstants.FLAG_FINAL)),
            )
        }
        var wireBytes = utf8Bytes
        var finalFlag = NoiseConstants.FLAG_FINAL
        if (compress &&
            compressionEnabled &&
            utf8Bytes.size >= NoiseConstants.COMPRESSION_MIN_BYTES
        ) {
            val compressed = zlibCompress(utf8Bytes)
            if (compressed.size < utf8Bytes.size) {
                wireBytes = compressed
                finalFlag = NoiseConstants.FLAG_FINAL_ZLIB
            }
        }
        val packets = ArrayList<ByteArray>(
            (wireBytes.size + NoiseConstants.MAX_CHUNK_PLAINTEXT_BYTES - 1) /
                NoiseConstants.MAX_CHUNK_PLAINTEXT_BYTES,
        )
        var offset = 0
        while (offset < wireBytes.size) {
            val end = minOf(offset + NoiseConstants.MAX_CHUNK_PLAINTEXT_BYTES, wireBytes.size)
            val isFinal = end == wireBytes.size
            val chunk = ByteArray(1 + (end - offset))
            chunk[0] = if (isFinal) finalFlag else NoiseConstants.FLAG_CONTINUATION
            System.arraycopy(wireBytes, offset, chunk, 1, end - offset)
            packets.add(sendCipher.encryptWithAd(EMPTY_BYTES, chunk))
            offset = end
        }
        return packets
    }

    fun decryptPacket(packet: ByteArray): String? {
        if (packet.size > NoiseConstants.MAX_MESSAGE_BYTES) {
            throw NoiseException("Transport packet exceeds Noise max size")
        }
        val plain = recvCipher.decryptWithAd(EMPTY_BYTES, packet)
        if (plain.isEmpty()) {
            throw NoiseException("Empty transport payload")
        }
        val flag = plain[0]
        if (flag == NoiseConstants.FLAG_KEEPALIVE) {
            return null
        }
        if (flag != NoiseConstants.FLAG_CONTINUATION &&
            flag != NoiseConstants.FLAG_FINAL &&
            flag != NoiseConstants.FLAG_FINAL_ZLIB
        ) {
            throw NoiseException("Unknown transport chunk flag: ${flag.toInt() and 0xff}")
        }
        if (flag == NoiseConstants.FLAG_FINAL_ZLIB && !compressionEnabled) {
            reassembly.reset()
            throw NoiseException(
                "Compressed transport frame received without negotiated compression",
            )
        }
        val payloadLen = plain.size - 1
        if (reassembly.size() + payloadLen > maxFrameBytes) {
            reassembly.reset()
            throw NoiseException("Reassembled frame exceeds max $maxFrameBytes bytes")
        }
        if (payloadLen > 0) {
            reassembly.write(plain, 1, payloadLen)
        }
        if (flag == NoiseConstants.FLAG_CONTINUATION) {
            return null
        }
        var complete = reassembly.toByteArray()
        reassembly.reset()
        if (flag == NoiseConstants.FLAG_FINAL_ZLIB) {
            complete = zlibDecompress(complete, maxFrameBytes)
        }
        return String(complete, StandardCharsets.UTF_8)
    }
}

private val EMPTY_BYTES = ByteArray(0)

internal fun noiseSha256(data: ByteArray): ByteArray =
    MessageDigest.getInstance("SHA-256").digest(data)

private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(key, "HmacSHA256"))
    return mac.doFinal(data)
}

private fun hkdf2(chainingKey: ByteArray, ikm: ByteArray): Pair<ByteArray, ByteArray> {
    val tempKey = hmacSha256(chainingKey, ikm)
    val out1 = hmacSha256(tempKey, byteArrayOf(0x01))
    val out2Input = ByteArray(out1.size + 1)
    System.arraycopy(out1, 0, out2Input, 0, out1.size)
    out2Input[out1.size] = 0x02
    val out2 = hmacSha256(tempKey, out2Input)
    return out1 to out2
}

private fun zlibCompress(input: ByteArray): ByteArray {
    val deflater = Deflater()
    try {
        deflater.setInput(input)
        deflater.finish()
        val out = ByteArrayOutputStream(input.size)
        val buffer = ByteArray(4096)
        while (!deflater.finished()) {
            val count = deflater.deflate(buffer)
            if (count > 0) out.write(buffer, 0, count)
        }
        return out.toByteArray()
    } finally {
        deflater.end()
    }
}

private fun zlibDecompress(input: ByteArray, maxBytes: Int): ByteArray {
    val inflater = Inflater()
    try {
        inflater.setInput(input)
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(4096)
        while (!inflater.finished()) {
            val count = try {
                inflater.inflate(buffer)
            } catch (error: DataFormatException) {
                throw NoiseException("Invalid compressed frame: ${error.message}", error)
            }
            if (count == 0) {
                if (inflater.needsInput() || inflater.needsDictionary()) {
                    throw NoiseException("Truncated or invalid compressed frame")
                }
                break
            }
            if (out.size() + count > maxBytes) {
                throw NoiseException("Decompressed frame exceeds max $maxBytes bytes")
            }
            out.write(buffer, 0, count)
        }
        return out.toByteArray()
    } finally {
        inflater.end()
    }
}

/**
 * Constant-time RFC 7748 X25519 scalar multiplication over GF(2^255 - 19)
 * using TweetNaCl's 16-limb representation.
 */
internal object X25519 {
    private val BASEPOINT = ByteArray(32).apply { this[0] = 9 }
    private val CONST_121665 = LongArray(16).apply {
        this[0] = 0xdb41L
        this[1] = 1L
    }

    fun clampPrivateKey(privateKey: ByteArray): ByteArray {
        val clamped = privateKey.copyOf()
        clamped[0] = (clamped[0].toInt() and 248).toByte()
        clamped[31] = ((clamped[31].toInt() and 127) or 64).toByte()
        return clamped
    }

    fun publicKey(privateKey: ByteArray): ByteArray = scalarMult(privateKey, BASEPOINT)

    fun dh(privateKey: ByteArray, remotePublicKey: ByteArray): ByteArray {
        val shared = scalarMult(privateKey, remotePublicKey)
        var acc = 0
        for (b in shared) acc = acc or (b.toInt() and 0xff)
        if (acc == 0) {
            throw NoiseException("Rejected low-order X25519 public key")
        }
        return shared
    }

    fun scalarMult(scalar: ByteArray, point: ByteArray): ByteArray {
        require(scalar.size == 32 && point.size == 32)
        val z = clampPrivateKey(scalar)
        val x = LongArray(16)
        unpack25519(x, point)

        val a = LongArray(16).apply { this[0] = 1L }
        val b = x.copyOf()
        val c = LongArray(16)
        val d = LongArray(16).apply { this[0] = 1L }
        val e = LongArray(16)
        val f = LongArray(16)

        for (i in 254 downTo 0) {
            val r = ((z[i ushr 3].toInt() ushr (i and 7)) and 1).toLong()
            sel25519(a, b, r)
            sel25519(c, d, r)
            add(e, a, c)
            sub(a, a, c)
            add(c, b, d)
            sub(b, b, d)
            sq(d, e)
            sq(f, a)
            mul(a, c, a)
            mul(c, b, e)
            add(e, a, c)
            sub(a, a, c)
            sq(b, a)
            sub(c, d, f)
            mul(a, c, CONST_121665)
            add(a, a, d)
            mul(c, c, a)
            mul(a, d, f)
            mul(d, b, x)
            sq(b, e)
            sel25519(a, b, r)
            sel25519(c, d, r)
        }

        inv25519(c, c)
        mul(a, a, c)
        val out = ByteArray(32)
        pack25519(out, a)
        return out
    }

    private fun unpack25519(out: LongArray, bytes: ByteArray) {
        for (i in 0 until 16) {
            out[i] = (bytes[2 * i].toInt() and 0xff).toLong() +
                ((bytes[2 * i + 1].toInt() and 0xff).toLong() shl 8)
        }
        out[15] = out[15] and 0x7fffL
    }

    private fun car25519(o: LongArray) {
        for (i in 0 until 16) {
            o[i] += 1L shl 16
            val c = o[i] shr 16
            if (i < 15) {
                o[i + 1] += c - 1L
            } else {
                o[0] += 38L * (c - 1L)
            }
            o[i] -= c shl 16
        }
    }

    private fun sel25519(p: LongArray, q: LongArray, b: Long) {
        val c = -b
        for (i in 0 until 16) {
            val t = c and (p[i] xor q[i])
            p[i] = p[i] xor t
            q[i] = q[i] xor t
        }
    }

    private fun pack25519(out: ByteArray, n: LongArray) {
        val t = n.copyOf()
        car25519(t)
        car25519(t)
        car25519(t)
        val m = LongArray(16)
        repeat(2) {
            m[0] = t[0] - 0xffedL
            for (i in 1 until 15) {
                m[i] = t[i] - 0xffffL - ((m[i - 1] shr 16) and 1L)
                m[i - 1] = m[i - 1] and 0xffffL
            }
            m[15] = t[15] - 0x7fffL - ((m[14] shr 16) and 1L)
            val b = (m[15] shr 16) and 1L
            m[14] = m[14] and 0xffffL
            sel25519(t, m, 1L - b)
        }
        for (i in 0 until 16) {
            out[2 * i] = (t[i] and 0xffL).toByte()
            out[2 * i + 1] = ((t[i] shr 8) and 0xffL).toByte()
        }
    }

    private fun add(out: LongArray, a: LongArray, b: LongArray) {
        for (i in 0 until 16) out[i] = a[i] + b[i]
    }

    private fun sub(out: LongArray, a: LongArray, b: LongArray) {
        for (i in 0 until 16) out[i] = a[i] - b[i]
    }

    private fun mul(out: LongArray, a: LongArray, b: LongArray) {
        val t = LongArray(31)
        for (i in 0 until 16) {
            val ai = a[i]
            for (j in 0 until 16) {
                t[i + j] += ai * b[j]
            }
        }
        for (i in 0 until 15) {
            t[i] += 38L * t[i + 16]
        }
        for (i in 0 until 16) out[i] = t[i]
        car25519(out)
        car25519(out)
    }

    private fun sq(out: LongArray, a: LongArray) = mul(out, a, a)

    private fun inv25519(out: LongArray, input: LongArray) {
        val c = input.copyOf()
        for (a in 253 downTo 0) {
            sq(c, c)
            if (a != 2 && a != 4) mul(c, c, input)
        }
        for (i in 0 until 16) out[i] = c[i]
    }
}

/**
 * Pure-Kotlin RFC 8439 ChaCha20-Poly1305 AEAD construction.
 */
internal object ChaCha20Poly1305 {
    private const val SIGMA0 = 0x61707865
    private const val SIGMA1 = 0x3320646e
    private const val SIGMA2 = 0x79622d32
    private const val SIGMA3 = 0x6b206574

    fun encrypt(
        key: ByteArray,
        nonce: ByteArray,
        aad: ByteArray,
        plaintext: ByteArray,
    ): ByteArray {
        require(key.size == 32 && nonce.size == 12)
        val polyKey = chacha20Block(key, 0, nonce).copyOfRange(0, 32)
        val ciphertext = chacha20Xor(key, 1, nonce, plaintext)
        val tag = computeAeadTag(polyKey, aad, ciphertext)
        val out = ByteArray(ciphertext.size + 16)
        System.arraycopy(ciphertext, 0, out, 0, ciphertext.size)
        System.arraycopy(tag, 0, out, ciphertext.size, 16)
        return out
    }

    fun decrypt(
        key: ByteArray,
        nonce: ByteArray,
        aad: ByteArray,
        ciphertextWithTag: ByteArray,
    ): ByteArray {
        require(key.size == 32 && nonce.size == 12)
        if (ciphertextWithTag.size < 16) {
            throw NoiseException("Ciphertext shorter than AEAD tag")
        }
        val bodyLen = ciphertextWithTag.size - 16
        val ciphertext = ciphertextWithTag.copyOfRange(0, bodyLen)
        val expectedTag = ciphertextWithTag.copyOfRange(bodyLen, ciphertextWithTag.size)
        val polyKey = chacha20Block(key, 0, nonce).copyOfRange(0, 32)
        val actualTag = computeAeadTag(polyKey, aad, ciphertext)
        var diff = 0
        for (i in 0 until 16) {
            diff = diff or ((actualTag[i].toInt() xor expectedTag[i].toInt()) and 0xff)
        }
        if (diff != 0) {
            throw NoiseException("Noise AEAD authentication failed")
        }
        return chacha20Xor(key, 1, nonce, ciphertext)
    }

    private fun chacha20Xor(
        key: ByteArray,
        initialCounter: Int,
        nonce: ByteArray,
        input: ByteArray,
    ): ByteArray {
        val out = ByteArray(input.size)
        var counter = initialCounter
        var offset = 0
        while (offset < input.size) {
            val block = chacha20Block(key, counter++, nonce)
            val len = minOf(64, input.size - offset)
            for (i in 0 until len) {
                out[offset + i] = (input[offset + i].toInt() xor block[i].toInt()).toByte()
            }
            offset += len
        }
        return out
    }

    private fun chacha20Block(key: ByteArray, counter: Int, nonce: ByteArray): ByteArray {
        val state = IntArray(16)
        state[0] = SIGMA0
        state[1] = SIGMA1
        state[2] = SIGMA2
        state[3] = SIGMA3
        for (i in 0 until 8) {
            state[4 + i] = le32(key, i * 4)
        }
        state[12] = counter
        state[13] = le32(nonce, 0)
        state[14] = le32(nonce, 4)
        state[15] = le32(nonce, 8)

        val x = state.copyOf()
        repeat(10) {
            quarterRound(x, 0, 4, 8, 12)
            quarterRound(x, 1, 5, 9, 13)
            quarterRound(x, 2, 6, 10, 14)
            quarterRound(x, 3, 7, 11, 15)
            quarterRound(x, 0, 5, 10, 15)
            quarterRound(x, 1, 6, 11, 12)
            quarterRound(x, 2, 7, 8, 13)
            quarterRound(x, 3, 4, 9, 14)
        }
        val out = ByteArray(64)
        for (i in 0 until 16) {
            putLe32(out, i * 4, x[i] + state[i])
        }
        return out
    }

    private fun quarterRound(x: IntArray, a: Int, b: Int, c: Int, d: Int) {
        x[a] += x[b]; x[d] = (x[d] xor x[a]).rotateLeft(16)
        x[c] += x[d]; x[b] = (x[b] xor x[c]).rotateLeft(12)
        x[a] += x[b]; x[d] = (x[d] xor x[a]).rotateLeft(8)
        x[c] += x[d]; x[b] = (x[b] xor x[c]).rotateLeft(7)
    }

    private fun computeAeadTag(
        polyKey: ByteArray,
        aad: ByteArray,
        ciphertext: ByteArray,
    ): ByteArray {
        val aadPad = (16 - (aad.size % 16)) % 16
        val ctPad = (16 - (ciphertext.size % 16)) % 16
        val macInput = ByteArray(aad.size + aadPad + ciphertext.size + ctPad + 16)
        var pos = 0
        System.arraycopy(aad, 0, macInput, pos, aad.size)
        pos += aad.size + aadPad
        System.arraycopy(ciphertext, 0, macInput, pos, ciphertext.size)
        pos += ciphertext.size + ctPad
        putLe64(macInput, pos, aad.size.toLong())
        putLe64(macInput, pos + 8, ciphertext.size.toLong())
        return poly1305Mac(polyKey, macInput)
    }

    internal fun poly1305Mac(key: ByteArray, message: ByteArray): ByteArray {
        require(key.size == 32)
        val r0 = (le32u(key, 0)) and 0x3ffffffL
        val r1 = (le32u(key, 3) ushr 2) and 0x3ffff03L
        val r2 = (le32u(key, 6) ushr 4) and 0x3ffc0ffL
        val r3 = (le32u(key, 9) ushr 6) and 0x3f03fffL
        val r4 = (le32u(key, 12) ushr 8) and 0x00fffffL

        val s1 = r1 * 5L
        val s2 = r2 * 5L
        val s3 = r3 * 5L
        val s4 = r4 * 5L

        var h0 = 0L
        var h1 = 0L
        var h2 = 0L
        var h3 = 0L
        var h4 = 0L

        var offset = 0
        val partial = ByteArray(16)
        while (offset < message.size) {
            val remaining = message.size - offset
            val blk: ByteArray
            val blkOff: Int
            val hibit: Long
            if (remaining >= 16) {
                blk = message
                blkOff = offset
                hibit = 1L shl 24
            } else {
                partial.fill(0)
                System.arraycopy(message, offset, partial, 0, remaining)
                partial[remaining] = 1
                blk = partial
                blkOff = 0
                hibit = 0L
            }

            h0 += le32u(blk, blkOff) and 0x3ffffffL
            h1 += (le32u(blk, blkOff + 3) ushr 2) and 0x3ffffffL
            h2 += (le32u(blk, blkOff + 6) ushr 4) and 0x3ffffffL
            h3 += (le32u(blk, blkOff + 9) ushr 6) and 0x3ffffffL
            h4 += (le32u(blk, blkOff + 12) ushr 8) or hibit

            val d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
            var d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
            var d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
            var d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
            var d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0

            var c = d0 ushr 26; h0 = d0 and 0x3ffffffL; d1 += c
            c = d1 ushr 26; h1 = d1 and 0x3ffffffL; d2 += c
            c = d2 ushr 26; h2 = d2 and 0x3ffffffL; d3 += c
            c = d3 ushr 26; h3 = d3 and 0x3ffffffL; d4 += c
            c = d4 ushr 26; h4 = d4 and 0x3ffffffL; h0 += c * 5L
            c = h0 ushr 26; h0 = h0 and 0x3ffffffL; h1 += c

            offset += 16
        }

        // Full carry chain.
        var c = h1 ushr 26; h1 = h1 and 0x3ffffffL; h2 += c
        c = h2 ushr 26; h2 = h2 and 0x3ffffffL; h3 += c
        c = h3 ushr 26; h3 = h3 and 0x3ffffffL; h4 += c
        c = h4 ushr 26; h4 = h4 and 0x3ffffffL; h0 += c * 5L
        c = h0 ushr 26; h0 = h0 and 0x3ffffffL; h1 += c

        // Compute h + 5 - 2^130.
        var g0 = h0 + 5L; c = g0 ushr 26; g0 = g0 and 0x3ffffffL
        var g1 = h1 + c; c = g1 ushr 26; g1 = g1 and 0x3ffffffL
        var g2 = h2 + c; c = g2 ushr 26; g2 = g2 and 0x3ffffffL
        var g3 = h3 + c; c = g3 ushr 26; g3 = g3 and 0x3ffffffL
        val g4 = h4 + c - (1L shl 26)

        // Select h if h < p (g4 < 0), else g.
        var mask = (g4 ushr 63) - 1L
        g0 = g0 and mask
        g1 = g1 and mask
        g2 = g2 and mask
        g3 = g3 and mask
        val g4m = g4 and mask
        mask = mask.inv()
        h0 = (h0 and mask) or g0
        h1 = (h1 and mask) or g1
        h2 = (h2 and mask) or g2
        h3 = (h3 and mask) or g3
        h4 = (h4 and mask) or g4m

        // Pack into 32-bit limbs and add s = key[16..31].
        var f0 = ((h0 or (h1 shl 26)) and 0xffffffffL) + le32u(key, 16)
        var f1 = (((h1 ushr 6) or (h2 shl 20)) and 0xffffffffL) + le32u(key, 20) + (f0 ushr 32)
        var f2 = (((h2 ushr 12) or (h3 shl 14)) and 0xffffffffL) + le32u(key, 24) + (f1 ushr 32)
        val f3 = (((h3 ushr 18) or (h4 shl 8)) and 0xffffffffL) + le32u(key, 28) + (f2 ushr 32)

        f0 = f0 and 0xffffffffL
        f1 = f1 and 0xffffffffL
        f2 = f2 and 0xffffffffL

        val tag = ByteArray(16)
        putLe32(tag, 0, f0.toInt())
        putLe32(tag, 4, f1.toInt())
        putLe32(tag, 8, f2.toInt())
        putLe32(tag, 12, f3.toInt())
        return tag
    }

    private fun le32(b: ByteArray, off: Int): Int =
        (b[off].toInt() and 0xff) or
            ((b[off + 1].toInt() and 0xff) shl 8) or
            ((b[off + 2].toInt() and 0xff) shl 16) or
            ((b[off + 3].toInt() and 0xff) shl 24)

    private fun le32u(b: ByteArray, off: Int): Long = le32(b, off).toLong() and 0xffffffffL

    private fun putLe32(b: ByteArray, off: Int, v: Int) {
        b[off] = (v and 0xff).toByte()
        b[off + 1] = ((v ushr 8) and 0xff).toByte()
        b[off + 2] = ((v ushr 16) and 0xff).toByte()
        b[off + 3] = ((v ushr 24) and 0xff).toByte()
    }

    private fun putLe64(b: ByteArray, off: Int, v: Long) {
        putLe32(b, off, v.toInt())
        putLe32(b, off + 4, (v ushr 32).toInt())
    }
}
