package sh.speeddial.speeddial_app

import android.content.Context
import android.util.Log
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONArray
import org.json.JSONObject

/**
 * Lightweight native JSON-RPC client over OkHttp WebSocket for executing
 * notification inline replies and quick actions while the Flutter UI is asleep.
 *
 * Supports both direct (`ws://`, `wss://`) and Noise_NK-encrypted anonymous
 * relay (`speeddial+relay://`) daemon endpoints.
 */
object DaemonRpcClient {
    private const val LOG_TAG = "SpeedDialPushRpc"
    private const val PREFS_NAME = "speeddial_push_endpoints"
    private const val KEY_ENDPOINTS = "endpoints_json"
    private const val FLUTTER_PREFS_NAME = "FlutterSharedPreferences"
    private const val FLUTTER_KEY_CONNECTIONS = "flutter.speeddial.connections.v1"
    private const val FLUTTER_KEY_DISABLED = "flutter.speeddial.connections.disabled.v1"
    private const val FLUTTER_JSON_LIST_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu!"
    private const val RPC_TIMEOUT_SECONDS = 15L
    private const val ERR_NOT_FOUND = -32002

    data class SavedEndpoint(
        val id: String,
        val name: String,
        val url: String,
        val token: String,
    )

    sealed class RpcResult {
        data object Success : RpcResult()
        data class Failure(val message: String, val isNotFound: Boolean = false) : RpcResult()
    }

    private val httpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            // Match WearProxyService: avoid permessage-deflate negotiation 1010 closes.
            .addInterceptor { chain ->
                val request = chain.request().newBuilder()
                    .removeHeader("Sec-WebSocket-Extensions")
                    .build()
                chain.proceed(request)
            }
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(10, TimeUnit.SECONDS)
            .build()
    }

    private val executor = Executors.newCachedThreadPool()

    fun saveEndpoints(context: Context, endpoints: List<Map<String, String>>) {
        val array = JSONArray()
        for (item in endpoints) {
            val url = item["url"]?.trim().orEmpty()
            if (url.isEmpty()) continue
            array.put(
                JSONObject().apply {
                    put("id", item["id"].orEmpty())
                    put("name", item["name"].orEmpty())
                    put("url", url)
                    put("token", item["token"].orEmpty())
                },
            )
        }
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_ENDPOINTS, array.toString())
            .apply()
    }

    fun loadEndpoints(context: Context): List<SavedEndpoint> {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_ENDPOINTS, null)
            ?: return loadFallbackFlutterEndpoints(context)
        return parseEndpointArray(raw)
    }

    private fun loadFallbackFlutterEndpoints(context: Context): List<SavedEndpoint> {
        val prefs = context.getSharedPreferences(FLUTTER_PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(FLUTTER_KEY_CONNECTIONS, null) ?: return emptyList()
        val disabledIds = parseFlutterDisabledIds(prefs.getString(FLUTTER_KEY_DISABLED, null))
        return parseEndpointArray(raw, disabledIds = disabledIds, skipEmbedded = true)
    }

    private fun parseFlutterDisabledIds(raw: String?): Set<String> {
        if (raw == null || !raw.startsWith(FLUTTER_JSON_LIST_PREFIX)) return emptySet()
        return try {
            val array = JSONArray(raw.substring(FLUTTER_JSON_LIST_PREFIX.length))
            buildSet {
                for (i in 0 until array.length()) {
                    val value = array.optString(i).trim()
                    if (value.isNotEmpty()) add(value)
                }
            }
        } catch (_: Exception) {
            emptySet()
        }
    }

    private fun parseEndpointArray(
        raw: String,
        disabledIds: Set<String> = emptySet(),
        skipEmbedded: Boolean = false,
    ): List<SavedEndpoint> = try {
        val array = JSONArray(raw)
        buildList {
            for (i in 0 until array.length()) {
                val obj = array.optJSONObject(i) ?: continue
                if (skipEmbedded && obj.optBoolean("embedded", false)) continue
                val id = obj.optString("id")
                if (id.isNotEmpty() && disabledIds.contains(id)) continue
                val url = obj.optString("url").trim()
                if (url.isEmpty()) continue
                add(
                    SavedEndpoint(
                        id = id,
                        name = obj.optString("name"),
                        url = url,
                        token = obj.optString("token"),
                    ),
                )
            }
        }
    } catch (error: Exception) {
        Log.w(LOG_TAG, "Could not parse saved daemon endpoints", error)
        emptyList()
    }

    internal fun isSupportedEndpointUrl(url: String): Boolean {
        val trimmed = url.trim().lowercase()
        return trimmed.startsWith("ws://") ||
            trimmed.startsWith("wss://") ||
            RelayAddress.isRelayEndpointUrl(trimmed)
    }

    /**
     * Executes [method] with [params] across all saved daemon endpoints in
     * parallel, returning [RpcResult.Success] as soon as the owning daemon
     * accepts the request.
     */
    fun callAcrossEndpoints(
        context: Context,
        method: String,
        params: JSONObject,
    ): RpcResult = callAcrossEndpointList(loadEndpoints(context), method, params)

    internal fun callAcrossEndpointList(
        allEndpoints: List<SavedEndpoint>,
        method: String,
        params: JSONObject,
        timeoutSeconds: Long = RPC_TIMEOUT_SECONDS,
    ): RpcResult {
        val endpoints = allEndpoints.filter { isSupportedEndpointUrl(it.url) }
        if (endpoints.isEmpty()) {
            return RpcResult.Failure("No daemons available for background reply")
        }

        val succeeded = AtomicBoolean(false)
        val primaryError = AtomicReference<String?>(null)
        val notFoundError = AtomicReference<String?>(null)
        val doneLatch = CountDownLatch(1)
        val remaining = CountDownLatch(endpoints.size)

        for (endpoint in endpoints) {
            executor.execute {
                try {
                    val result = callSingle(endpoint, method, params, timeoutSeconds)
                    when (result) {
                        is RpcResult.Success -> {
                            if (succeeded.compareAndSet(false, true)) {
                                doneLatch.countDown()
                            }
                        }
                        is RpcResult.Failure -> {
                            if (result.isNotFound) {
                                notFoundError.compareAndSet(null, result.message)
                            } else {
                                primaryError.set(result.message)
                            }
                        }
                    }
                } finally {
                    remaining.countDown()
                    if (remaining.count == 0L) {
                        doneLatch.countDown()
                    }
                }
            }
        }

        doneLatch.await(timeoutSeconds, TimeUnit.SECONDS)
        return if (succeeded.get()) {
            RpcResult.Success
        } else {
            val msg = primaryError.get() ?: notFoundError.get() ?: "Daemon unreachable"
            RpcResult.Failure(msg)
        }
    }

    internal fun callSingle(
        endpoint: SavedEndpoint,
        method: String,
        params: JSONObject,
        timeoutSeconds: Long = RPC_TIMEOUT_SECONDS,
    ): RpcResult {
        val relayAddress = if (RelayAddress.isRelayEndpointUrl(endpoint.url)) {
            RelayAddress.tryParseEndpointUrl(endpoint.url)
                ?: return RpcResult.Failure("Invalid relay daemon URL")
        } else {
            null
        }
        val targetUrl = relayAddress?.clientWebSocketUrl() ?: endpoint.url
        val request = try {
            Request.Builder().url(targetUrl).build()
        } catch (_: Exception) {
            return RpcResult.Failure("Invalid daemon URL")
        }

        val outcome = AtomicReference<RpcResult?>(null)
        val latch = CountDownLatch(1)

        fun finish(result: RpcResult, ws: WebSocket?) {
            if (outcome.compareAndSet(null, result)) {
                latch.countDown()
                ws?.close(1000, "done")
            }
        }

        val needsAuth = endpoint.token.isNotEmpty()
        val callId = if (needsAuth) 2 else 1

        val socket = httpClient.newWebSocket(
            request,
            object : WebSocketListener() {
                private var initiator: NoiseNkInitiator? = null
                private var transport: NoiseTransport? = null

                private fun sendJson(webSocket: WebSocket, json: String): Boolean {
                    val activeTransport = transport
                    if (activeTransport != null) {
                        return try {
                            val packets = activeTransport.encryptTextFrame(json)
                            packets.all { webSocket.send(it.toByteString()) }
                        } catch (error: Exception) {
                            finish(
                                RpcResult.Failure(error.message ?: "Relay encryption failed"),
                                webSocket,
                            )
                            false
                        }
                    }
                    return webSocket.send(json)
                }

                private fun beginRpc(webSocket: WebSocket) {
                    if (needsAuth) {
                        val authMsg = JSONObject().apply {
                            put("jsonrpc", "2.0")
                            put("id", 1)
                            put("method", "auth.authenticate")
                            put("params", JSONObject().put("token", endpoint.token))
                        }
                        if (!sendJson(webSocket, authMsg.toString())) {
                            finish(RpcResult.Failure("Connection closed"), null)
                        }
                    } else {
                        sendCall(webSocket)
                    }
                }

                private fun sendCall(webSocket: WebSocket) {
                    val rpcMsg = JSONObject().apply {
                        put("jsonrpc", "2.0")
                        put("id", callId)
                        put("method", method)
                        put("params", params)
                    }
                    if (!sendJson(webSocket, rpcMsg.toString())) {
                        finish(RpcResult.Failure("Connection closed"), null)
                    }
                }

                private fun handleJsonMessage(webSocket: WebSocket, text: String) {
                    val msg = try {
                        JSONObject(text)
                    } catch (_: Exception) {
                        return
                    }
                    if (!msg.has("id") || msg.isNull("id")) return
                    val id = msg.optInt("id", -1)
                    if (needsAuth && id == 1) {
                        val err = msg.optJSONObject("error")
                        if (err != null) {
                            finish(
                                RpcResult.Failure(
                                    err.optString("message", "Authentication failed"),
                                ),
                                webSocket,
                            )
                        } else {
                            sendCall(webSocket)
                        }
                        return
                    }
                    if (id == callId) {
                        val err = msg.optJSONObject("error")
                        if (err != null) {
                            val code = err.optInt("code", 0)
                            finish(
                                RpcResult.Failure(
                                    message = err.optString("message", "Request failed"),
                                    isNotFound = code == ERR_NOT_FOUND,
                                ),
                                webSocket,
                            )
                        } else {
                            finish(RpcResult.Success, webSocket)
                        }
                    }
                }

                override fun onOpen(webSocket: WebSocket, response: Response) {
                    if (relayAddress != null) {
                        try {
                            val nk = NoiseNkInitiator(
                                remoteStaticPublicKey = relayAddress.publicKey,
                            )
                            initiator = nk
                            val msg1 = nk.writeMessage1(
                                encodeNoiseRelayCapabilities(zlib = true),
                            )
                            if (!webSocket.send(msg1.toByteString())) {
                                finish(RpcResult.Failure("Relay connection closed"), null)
                            }
                        } catch (error: Exception) {
                            finish(
                                RpcResult.Failure(
                                    error.message ?: "Noise handshake initialization failed",
                                ),
                                webSocket,
                            )
                        }
                    } else {
                        beginRpc(webSocket)
                    }
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (relayAddress != null) {
                        // Relay keepalive text frames ("ping" / "pong").
                        if (text == "ping") {
                            webSocket.send("pong")
                        }
                        return
                    }
                    handleJsonMessage(webSocket, text)
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    if (relayAddress == null) return
                    val activeTransport = transport
                    if (activeTransport == null) {
                        val nk = initiator ?: return
                        try {
                            val result = nk.readMessage2(bytes.toByteArray())
                            result.transport.compressionEnabled =
                                parseNoiseRelayCapabilities(result.payload)
                            transport = result.transport
                            beginRpc(webSocket)
                        } catch (error: Exception) {
                            finish(
                                RpcResult.Failure(
                                    error.message ?: "Noise handshake failed",
                                ),
                                webSocket,
                            )
                        }
                        return
                    }
                    try {
                        val textFrame = activeTransport.decryptPacket(bytes.toByteArray())
                            ?: return
                        handleJsonMessage(webSocket, textFrame)
                    } catch (error: Exception) {
                        finish(
                            RpcResult.Failure(error.message ?: "Relay decrypt failed"),
                            webSocket,
                        )
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(code, reason)
                    finish(
                        RpcResult.Failure(describeClose(code, reason, isRelay = relayAddress != null)),
                        null,
                    )
                }

                override fun onFailure(
                    webSocket: WebSocket,
                    t: Throwable,
                    response: Response?,
                ) {
                    finish(
                        RpcResult.Failure(t.message ?: "Connection failed"),
                        null,
                    )
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    finish(
                        RpcResult.Failure(describeClose(code, reason, isRelay = relayAddress != null)),
                        null,
                    )
                }
            },
        )

        val completed = latch.await(timeoutSeconds, TimeUnit.SECONDS)
        if (!completed) {
            socket.cancel()
            return RpcResult.Failure("Timed out contacting daemon")
        }
        return outcome.get() ?: RpcResult.Failure("Daemon request failed")
    }

    private fun describeClose(code: Int, reason: String, isRelay: Boolean): String {
        val clean = reason.trim()
        if (!isRelay) return clean.ifEmpty { "Connection closed" }
        return when (code) {
            RelayAddress.CLOSE_DAEMON_OFFLINE -> clean.ifEmpty { "Daemon offline" }
            RelayAddress.CLOSE_REJECTED -> clean.ifEmpty { "Connection rejected by daemon" }
            RelayAddress.CLOSE_ROOM_FULL -> "Relay room is full"
            RelayAddress.CLOSE_REPLACED -> "Relay connection replaced"
            else -> clean.ifEmpty { "Relay connection closed" }
        }
    }
}
