package sh.speeddial.speeddial_app

import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class NoiseRelayRpcTest {

    @Test
    fun x25519MatchesRfc7748TestVectors() {
        // RFC 7748 Section 6.1
        val alicePrivate = hexToBytes(
            "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a",
        )
        val alicePublic = X25519.publicKey(alicePrivate)
        assertEquals(
            "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a",
            bytesToHex(alicePublic),
        )

        val bobPrivate = hexToBytes(
            "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb",
        )
        val bobPublic = X25519.publicKey(bobPrivate)
        assertEquals(
            "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f",
            bytesToHex(bobPublic),
        )

        val sharedA = X25519.dh(alicePrivate, bobPublic)
        val sharedB = X25519.dh(bobPrivate, alicePublic)
        assertArrayEquals(sharedA, sharedB)
        assertEquals(
            "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742",
            bytesToHex(sharedA),
        )

        // Low-order all-zero public key must be rejected.
        try {
            X25519.dh(alicePrivate, ByteArray(32))
            fail("Expected NoiseException for low-order X25519 public key")
        } catch (_: NoiseException) {
            // Expected.
        }
    }

    @Test
    fun chaCha20Poly1305MatchesRfc8439TestVectors() {
        // RFC 8439 Section 2.5.2 Poly1305 vector
        val polyKey = hexToBytes(
            "85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b",
        )
        val polyMsg = "Cryptographic Forum Research Group".toByteArray(StandardCharsets.UTF_8)
        assertEquals(
            "a8061dc1305136c6c22b8baf0c0127a9",
            bytesToHex(ChaCha20Poly1305.poly1305Mac(polyKey, polyMsg)),
        )

        // RFC 8439 Section 2.8.2 AEAD vector
        val key = hexToBytes(
            "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f",
        )
        val nonce = hexToBytes("070000004041424344454647")
        val aad = hexToBytes("50515253c0c1c2c3c4c5c6c7")
        val plaintext = (
            "Ladies and Gentlemen of the class of '99: " +
                "If I could offer you only one tip for the future, sunscreen would be it."
            ).toByteArray(StandardCharsets.UTF_8)

        val sealed = ChaCha20Poly1305.encrypt(key, nonce, aad, plaintext)
        val expectedCiphertext = hexToBytes(
            "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6" +
                "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36" +
                "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc" +
                "3ff4def08e4b7a9de576d26586cec64b6116",
        )
        val expectedTag = hexToBytes("1ae10b594f09e26a7e902ecbd0600691")
        assertArrayEquals(expectedCiphertext + expectedTag, sealed)

        val opened = ChaCha20Poly1305.decrypt(key, nonce, aad, sealed)
        assertArrayEquals(plaintext, opened)

        // Tampering fails authentication.
        val tampered = sealed.copyOf().apply { this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte() }
        try {
            ChaCha20Poly1305.decrypt(key, nonce, aad, tampered)
            fail("Expected NoiseException on tampered AEAD tag")
        } catch (_: NoiseException) {
            // Expected.
        }
    }

    @Test
    fun noiseNkMatchesDeterministicSpeedDialProtocolVector() {
        // Exact vector from packages/protocol/test/noise_relay_test.dart.
        val daemonStatic = NoiseKeyPair.fromPrivateKey(
            hexToBytes("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"),
        )
        assertEquals(
            "31e0303fd6418d2f8c0e78b91f22e8caed0fbe48656dcf4767e4834f701b8f62",
            bytesToHex(daemonStatic.publicKey),
        )
        val clientEphemeral = NoiseKeyPair.fromPrivateKey(
            hexToBytes("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"),
        )
        val initiator = NoiseNkInitiator(
            remoteStaticPublicKey = daemonStatic.publicKey,
            prologue = "Prologue123".toByteArray(StandardCharsets.UTF_8),
            ephemeralOverride = clientEphemeral,
        )

        val msg1 = initiator.writeMessage1("Ludwig".toByteArray(StandardCharsets.UTF_8))
        assertEquals(
            "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944" +
                "8134d00711fd0873c589d6aad3c57050efb2b785c27d",
            bytesToHex(msg1),
        )

        val msg2 = hexToBytes(
            "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843" +
                "b5b57224a809b3de68362c4d63e7c37d7272f2",
        )
        val result = initiator.readMessage2(msg2)
        assertEquals("van", String(result.payload, StandardCharsets.UTF_8))
        assertEquals(
            "5d8c06b0a8e1f4389d2d20fcc222c3f22cffeb76e7051828ad4ec24a5b9bad70",
            bytesToHex(result.transport.handshakeHash),
        )
    }

    @Test
    fun noiseTransportChunksCompressesAndRejectsTampering() {
        val daemonStatic = NoiseKeyPair.generate()
        val initiator = NoiseNkInitiator(remoteStaticPublicKey = daemonStatic.publicKey)
        val responder = TestNoiseNkResponder(daemonStatic)

        val msg1 = initiator.writeMessage1(encodeNoiseRelayCapabilities(zlib = true))
        val clientCaps = responder.readMessage1(msg1)
        assertTrue(parseNoiseRelayCapabilities(clientCaps))
        val (msg2, daemonTransport) = responder.writeMessage2(
            encodeNoiseRelayCapabilities(zlib = true),
        )
        val initRes = initiator.readMessage2(msg2)
        assertTrue(parseNoiseRelayCapabilities(initRes.payload))
        val clientTransport = initRes.transport
        clientTransport.compressionEnabled = true
        daemonTransport.compressionEnabled = true
        assertArrayEquals(clientTransport.handshakeHash, daemonTransport.handshakeHash)

        // Large incompressible-ish multi-chunk frame (> 65000 bytes) with UTF-8 emoji.
        val largeUncompressed = "A".repeat(70_000) + "\uD83D\uDD25" + "B".repeat(90_000)
        val rawPackets = clientTransport.encryptTextFrame(largeUncompressed, compress = false)
        assertTrue(rawPackets.size >= 3)
        for (pkt in rawPackets) {
            assertTrue(pkt.size <= NoiseConstants.MAX_MESSAGE_BYTES)
        }
        assertNull(daemonTransport.decryptPacket(rawPackets[0]))
        assertNull(daemonTransport.decryptPacket(rawPackets[1]))
        assertEquals(largeUncompressed, daemonTransport.decryptPacket(rawPackets[2]))

        // Compressed roundtrip (>= 512 bytes repetitive JSON).
        val repetitive = "{\"ok\":true,\"data\":\"${"speeddial-".repeat(200)}\"}"
        val compressedPackets = daemonTransport.encryptTextFrame(repetitive, compress = true)
        assertEquals(1, compressedPackets.size)
        assertTrue(compressedPackets.single().size < repetitive.length)
        assertEquals(repetitive, clientTransport.decryptPacket(compressedPackets.single()))

        // Tampered packet fails without advancing nonce; authentic packet still succeeds.
        val pkt = daemonTransport.encryptTextFrame("{\"ok\":1}", compress = false).single()
        val tampered = pkt.copyOf().apply { this[0] = (this[0].toInt() xor 0xff).toByte() }
        try {
            clientTransport.decryptPacket(tampered)
            fail("Expected NoiseException on tampered transport packet")
        } catch (_: NoiseException) {
            // Expected.
        }
        assertEquals("{\"ok\":1}", clientTransport.decryptPacket(pkt))
    }

    @Test
    fun relayAddressParsesDefaultAndCustomRelayUris() {
        val daemonStatic = NoiseKeyPair.fromPrivateKey(
            hexToBytes("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"),
        )
        val pubB64 = RelayAddress.encodeBase64UrlNoPad(daemonStatic.publicKey)
        assertEquals(43, pubB64.length)

        val defaultAddr = RelayAddress.tryParseEndpointUrl("speeddial+relay://v1/$pubB64")
        assertNotNull(defaultAddr)
        assertArrayEquals(daemonStatic.publicKey, defaultAddr!!.publicKey)
        assertEquals("wss://speeddial.sh/api/relay/v1", defaultAddr.relayUrl)
        assertEquals(
            "wss://speeddial.sh/api/relay/v1/${defaultAddr.roomId}?role=client",
            defaultAddr.clientWebSocketUrl(),
        )

        val customAddr = RelayAddress.tryParseEndpointUrl(
            "speeddial+relay://v1/$pubB64?relay=ws%3A%2F%2F127.0.0.1%3A8787%2Fapi%2Frelay%2Fv1%2F",
        )
        assertNotNull(customAddr)
        assertEquals("ws://127.0.0.1:8787/api/relay/v1", customAddr!!.relayUrl)
        assertEquals(
            "ws://127.0.0.1:8787/api/relay/v1/${customAddr.roomId}?role=client",
            customAddr.clientWebSocketUrl(),
        )

        assertNull(RelayAddress.tryParseEndpointUrl("speeddial+relay://v2/$pubB64"))
        assertNull(RelayAddress.tryParseEndpointUrl("speeddial+relay://v1/too-short"))
        assertNull(
            RelayAddress.tryParseEndpointUrl(
                "speeddial+relay://v1/$pubB64?relay=https%3A%2F%2Fnot-ws.example.com",
            ),
        )
        assertFalse(DaemonRpcClient.isSupportedEndpointUrl("https://example.com"))
        assertTrue(DaemonRpcClient.isSupportedEndpointUrl("speeddial+relay://v1/$pubB64"))
    }

    @Test
    fun daemonRpcClientSendsEncryptedReplyOverNoiseRelay() {
        val daemonStatic = NoiseKeyPair.generate()
        val pubB64 = RelayAddress.encodeBase64UrlNoPad(daemonStatic.publicKey)
        val expectedRoomId = RelayAddress.deriveRoomId(daemonStatic.publicKey)

        val seenPath = AtomicReference<String?>(null)
        val receivedRpcs = CopyOnWriteArrayList<JSONObject>()

        val server = LocalWsTestServer { path, conn ->
            seenPath.set(path)
            val responder = TestNoiseNkResponder(daemonStatic)
            val msg1 = conn.readBinaryFrame()
            val useZlib = parseNoiseRelayCapabilities(responder.readMessage1(msg1))
            val (msg2, transport) = responder.writeMessage2(
                encodeNoiseRelayCapabilities(zlib = useZlib),
            )
            transport.compressionEnabled = useZlib
            conn.sendBinaryFrame(msg2)

            // Also send a relay keepalive text ping to verify it is ignored cleanly.
            conn.sendTextFrame("ping")

            while (true) {
                val frame = conn.readNextFrame() ?: break
                if (frame.opcode == 0x1) continue // text "pong"
                if (frame.opcode != 0x2) continue
                val text = transport.decryptPacket(frame.payload) ?: continue
                val rpc = JSONObject(text)
                receivedRpcs.add(rpc)
                val id = rpc.getInt("id")
                val method = rpc.getString("method")
                val response = when (method) {
                    "auth.authenticate" -> {
                        val tok = rpc.getJSONObject("params").getString("token")
                        if (tok == "secret-relay-token") {
                            JSONObject().put("jsonrpc", "2.0").put("id", id)
                                .put("result", JSONObject().put("ok", true))
                        } else {
                            JSONObject().put("jsonrpc", "2.0").put("id", id).put(
                                "error",
                                JSONObject().put("code", -32001).put("message", "invalid token"),
                            )
                        }
                    }
                    "sessions.send" -> {
                        // Return a >512-byte response so zlib compression path is exercised too.
                        JSONObject().put("jsonrpc", "2.0").put("id", id).put(
                            "result",
                            JSONObject().put("queued", JSONObject().put("padding", "x".repeat(800))),
                        )
                    }
                    else -> JSONObject().put("jsonrpc", "2.0").put("id", id).put(
                        "error",
                        JSONObject().put("code", -32002).put("message", "not found"),
                    )
                }
                for (pkt in transport.encryptTextFrame(response.toString(), compress = true)) {
                    conn.sendBinaryFrame(pkt)
                }
            }
        }
        server.start()
        try {
            val relayParam = java.net.URLEncoder.encode(
                "ws://127.0.0.1:${server.port}/api/relay/v1",
                "UTF-8",
            )
            val endpoint = DaemonRpcClient.SavedEndpoint(
                id = "d-relay",
                name = "Relayed Box",
                url = "speeddial+relay://v1/$pubB64?relay=$relayParam",
                token = "secret-relay-token",
            )
            val result = DaemonRpcClient.callAcrossEndpointList(
                allEndpoints = listOf(endpoint),
                method = "sessions.send",
                params = JSONObject().apply {
                    put("sessionId", "sess_123")
                    put("text", "Ship it!")
                    put("queue", true)
                },
                timeoutSeconds = 5L,
            )
            assertTrue("Expected Success, got $result", result is DaemonRpcClient.RpcResult.Success)
            assertEquals("/api/relay/v1/$expectedRoomId?role=client", seenPath.get())
            assertEquals(2, receivedRpcs.size)
            assertEquals("auth.authenticate", receivedRpcs[0].getString("method"))
            assertEquals("sessions.send", receivedRpcs[1].getString("method"))
            assertEquals(
                "Ship it!",
                receivedRpcs[1].getJSONObject("params").getString("text"),
            )
        } finally {
            server.close()
        }
    }

    @Test
    fun daemonRpcClientReportsDaemonOfflineImmediatelyAndPrioritizesOverNotFound() {
        val offlineKey = NoiseKeyPair.generate()
        val offlinePub = RelayAddress.encodeBase64UrlNoPad(offlineKey.publicKey)

        val offlineRelay = LocalWsTestServer { _, conn ->
            // Read msg1 then immediately close with 4404 (daemon offline).
            conn.readBinaryFrame()
            conn.sendClose(RelayAddress.CLOSE_DAEMON_OFFLINE, "")
        }
        val otherDirect = LocalWsTestServer { _, conn ->
            val frame = conn.readNextFrame() ?: return@LocalWsTestServer
            val rpc = JSONObject(String(frame.payload, StandardCharsets.UTF_8))
            val errResp = JSONObject()
                .put("jsonrpc", "2.0")
                .put("id", rpc.getInt("id"))
                .put("error", JSONObject().put("code", -32002).put("message", "session not found"))
            conn.sendTextFrame(errResp.toString())
        }
        offlineRelay.start()
        otherDirect.start()
        try {
            val relayParam = java.net.URLEncoder.encode(
                "ws://127.0.0.1:${offlineRelay.port}/api/relay/v1",
                "UTF-8",
            )
            val startMs = System.currentTimeMillis()
            val result = DaemonRpcClient.callAcrossEndpointList(
                allEndpoints = listOf(
                    DaemonRpcClient.SavedEndpoint(
                        id = "d-other",
                        name = "Other",
                        url = "ws://127.0.0.1:${otherDirect.port}/ws",
                        token = "",
                    ),
                    DaemonRpcClient.SavedEndpoint(
                        id = "d-offline",
                        name = "Offline Relayed",
                        url = "speeddial+relay://v1/$offlinePub?relay=$relayParam",
                        token = "",
                    ),
                ),
                method = "sessions.send",
                params = JSONObject().put("sessionId", "s1").put("text", "hi"),
                timeoutSeconds = 5L,
            )
            val elapsedMs = System.currentTimeMillis() - startMs
            assertTrue("Expected Failure, got $result", result is DaemonRpcClient.RpcResult.Failure)
            assertEquals("Daemon offline", (result as DaemonRpcClient.RpcResult.Failure).message)
            assertTrue("Should fail fast on 4404 close (took ${elapsedMs}ms)", elapsedMs < 3000)
        } finally {
            offlineRelay.close()
            otherDirect.close()
        }
    }

    /** Minimal Noise_NK responder for unit-testing the initiator end-to-end. */
    private class TestNoiseNkResponder(private val localStatic: NoiseKeyPair) {
        private val symmetric = NoiseSymmetricState(NoiseConstants.PROTOCOL_NAME).apply {
            mixHash(NoiseConstants.PROLOGUE.toByteArray(StandardCharsets.UTF_8))
            mixHash(localStatic.publicKey)
        }
        private var remoteEphemeral: ByteArray? = null

        fun readMessage1(message: ByteArray): ByteArray {
            val re = message.copyOfRange(0, NoiseConstants.KEY_LENGTH)
            symmetric.mixHash(re)
            val es = X25519.dh(localStatic.privateKey, re)
            symmetric.mixKey(es)
            remoteEphemeral = re
            return symmetric.decryptAndHash(
                message.copyOfRange(NoiseConstants.KEY_LENGTH, message.size),
            )
        }

        fun writeMessage2(payload: ByteArray = ByteArray(0)): Pair<ByteArray, NoiseTransport> {
            val e = NoiseKeyPair.generate()
            symmetric.mixHash(e.publicKey)
            val ee = X25519.dh(e.privateKey, remoteEphemeral!!)
            symmetric.mixKey(ee)
            val enc = symmetric.encryptAndHash(payload)
            val out = ByteArray(e.publicKey.size + enc.size)
            System.arraycopy(e.publicKey, 0, out, 0, e.publicKey.size)
            System.arraycopy(enc, 0, out, e.publicKey.size, enc.size)
            val (recvCipher, sendCipher) = symmetric.split()
            return out to NoiseTransport(
                sendCipher = sendCipher,
                recvCipher = recvCipher,
                handshakeHash = symmetric.handshakeHash,
            )
        }
    }

    /** Minimal zero-dependency RFC 6455 loopback WebSocket test server. */
    private class LocalWsTestServer(
        private val handler: (String, WsConn) -> Unit,
    ) {
        private val serverSocket = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val port: Int get() = serverSocket.localPort
        @Volatile private var closed = false

        fun start() {
            thread(isDaemon = true, name = "test-ws-accept") {
                while (!closed) {
                    val socket = try {
                        serverSocket.accept()
                    } catch (_: Exception) {
                        break
                    }
                    thread(isDaemon = true, name = "test-ws-conn") {
                        socket.use { s ->
                            try {
                                handleClient(s)
                            } catch (_: Exception) {
                                // Client disconnected.
                            }
                        }
                    }
                }
            }
        }

        fun close() {
            closed = true
            try {
                serverSocket.close()
            } catch (_: Exception) {
            }
        }

        private fun handleClient(socket: Socket) {
            val input = DataInputStream(BufferedInputStream(socket.getInputStream()))
            val output = BufferedOutputStream(socket.getOutputStream())
            val requestLine = readHttpLine(input) ?: return
            val path = requestLine.split(' ').getOrNull(1) ?: "/"
            var wsKey: String? = null
            while (true) {
                val line = readHttpLine(input) ?: return
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon > 0 && line.substring(0, colon).equals("Sec-WebSocket-Key", true)) {
                    wsKey = line.substring(colon + 1).trim()
                }
            }
            val accept = Base64.getEncoder().encodeToString(
                MessageDigest.getInstance("SHA-1").digest(
                    ("${wsKey ?: ""}258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                        .toByteArray(StandardCharsets.US_ASCII),
                ),
            )
            val response = (
                "HTTP/1.1 101 Switching Protocols\r\n" +
                    "Upgrade: websocket\r\n" +
                    "Connection: Upgrade\r\n" +
                    "Sec-WebSocket-Accept: $accept\r\n\r\n"
                ).toByteArray(StandardCharsets.US_ASCII)
            output.write(response)
            output.flush()
            handler(path, WsConn(input, output))
        }

        private fun readHttpLine(input: DataInputStream): String? {
            val sb = StringBuilder()
            while (true) {
                val b = input.read()
                if (b == -1) return null
                if (b == '\n'.code) {
                    if (sb.isNotEmpty() && sb[sb.length - 1] == '\r') {
                        sb.setLength(sb.length - 1)
                    }
                    return sb.toString()
                }
                sb.append(b.toChar())
            }
        }
    }

    private data class WsFrame(val opcode: Int, val payload: ByteArray)

    private class WsConn(
        private val input: DataInputStream,
        private val output: BufferedOutputStream,
    ) {
        fun readBinaryFrame(): ByteArray {
            while (true) {
                val frame = readNextFrame() ?: error("EOF waiting for binary frame")
                if (frame.opcode == 0x2) return frame.payload
            }
        }

        fun readNextFrame(): WsFrame? {
            val b0 = input.read()
            if (b0 == -1) return null
            val b1 = input.read()
            if (b1 == -1) return null
            val opcode = b0 and 0x0f
            val masked = (b1 and 0x80) != 0
            var len = (b1 and 0x7f).toLong()
            if (len == 126L) {
                len = input.readUnsignedShort().toLong()
            } else if (len == 127L) {
                len = input.readLong()
            }
            val mask = if (masked) ByteArray(4).also { input.readFully(it) } else null
            val payload = ByteArray(len.toInt())
            input.readFully(payload)
            if (mask != null) {
                for (i in payload.indices) {
                    payload[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()
                }
            }
            if (opcode == 0x8) return null
            return WsFrame(opcode, payload)
        }

        @Synchronized
        fun sendBinaryFrame(payload: ByteArray) = writeFrame(0x2, payload)

        @Synchronized
        fun sendTextFrame(text: String) = writeFrame(0x1, text.toByteArray(StandardCharsets.UTF_8))

        @Synchronized
        fun sendClose(code: Int, reason: String) {
            val reasonBytes = reason.toByteArray(StandardCharsets.UTF_8)
            val payload = ByteArray(2 + reasonBytes.size)
            payload[0] = ((code ushr 8) and 0xff).toByte()
            payload[1] = (code and 0xff).toByte()
            System.arraycopy(reasonBytes, 0, payload, 2, reasonBytes.size)
            writeFrame(0x8, payload)
        }

        private fun writeFrame(opcode: Int, payload: ByteArray) {
            output.write(0x80 or (opcode and 0x0f))
            when {
                payload.size < 126 -> output.write(payload.size)
                payload.size <= 0xffff -> {
                    output.write(126)
                    output.write((payload.size ushr 8) and 0xff)
                    output.write(payload.size and 0xff)
                }
                else -> {
                    output.write(127)
                    val len = payload.size.toLong()
                    for (shift in 56 downTo 0 step 8) {
                        output.write(((len ushr shift) and 0xffL).toInt())
                    }
                }
            }
            output.write(payload)
            output.flush()
        }
    }

    companion object {
        private fun hexToBytes(hex: String): ByteArray {
            val out = ByteArray(hex.length / 2)
            for (i in out.indices) {
                out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
            return out
        }

        private fun bytesToHex(bytes: ByteArray): String =
            bytes.joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }
}
