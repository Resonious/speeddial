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
import org.json.JSONArray
import org.json.JSONObject

/**
 * Lightweight native JSON-RPC client over OkHttp WebSocket for executing
 * notification inline replies and quick actions while the Flutter UI is asleep.
 */
object DaemonRpcClient {
    private const val LOG_TAG = "SpeedDialPushRpc"
    private const val PREFS_NAME = "speeddial_push_endpoints"
    private const val KEY_ENDPOINTS = "endpoints_json"
    private const val RPC_TIMEOUT_SECONDS = 12L

    data class SavedEndpoint(
        val id: String,
        val name: String,
        val url: String,
        val token: String,
    )

    sealed class RpcResult {
        data object Success : RpcResult()
        data class Failure(val message: String) : RpcResult()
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
            .readTimeout(10, TimeUnit.SECONDS)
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
        val raw = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_ENDPOINTS, null) ?: return emptyList()
        return try {
            val array = JSONArray(raw)
            buildList {
                for (i in 0 until array.length()) {
                    val obj = array.optJSONObject(i) ?: continue
                    val url = obj.optString("url").trim()
                    if (url.isEmpty()) continue
                    add(
                        SavedEndpoint(
                            id = obj.optString("id"),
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
    ): RpcResult {
        val endpoints = loadEndpoints(context).filter {
            it.url.startsWith("ws://") || it.url.startsWith("wss://")
        }
        if (endpoints.isEmpty()) {
            return RpcResult.Failure("No direct daemons available for background reply")
        }

        val succeeded = AtomicBoolean(false)
        val lastError = AtomicReference<String>("Daemon unreachable")
        val doneLatch = CountDownLatch(1)
        val remaining = CountDownLatch(endpoints.size)

        for (endpoint in endpoints) {
            executor.execute {
                try {
                    val result = callSingle(endpoint, method, params)
                    when (result) {
                        is RpcResult.Success -> {
                            if (succeeded.compareAndSet(false, true)) {
                                doneLatch.countDown()
                            }
                        }
                        is RpcResult.Failure -> {
                            lastError.set(result.message)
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

        doneLatch.await(RPC_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        return if (succeeded.get()) {
            RpcResult.Success
        } else {
            RpcResult.Failure(lastError.get())
        }
    }

    private fun callSingle(
        endpoint: SavedEndpoint,
        method: String,
        params: JSONObject,
    ): RpcResult {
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

        val request = try {
            Request.Builder().url(endpoint.url).build()
        } catch (error: Exception) {
            return RpcResult.Failure("Invalid daemon URL")
        }

        val socket = httpClient.newWebSocket(
            request,
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    if (needsAuth) {
                        val authMsg = JSONObject().apply {
                            put("jsonrpc", "2.0")
                            put("id", 1)
                            put("method", "auth.authenticate")
                            put("params", JSONObject().put("token", endpoint.token))
                        }
                        webSocket.send(authMsg.toString())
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
                    webSocket.send(rpcMsg.toString())
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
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
                            finish(
                                RpcResult.Failure(
                                    err.optString("message", "Request failed"),
                                ),
                                webSocket,
                            )
                        } else {
                            finish(RpcResult.Success, webSocket)
                        }
                    }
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
                        RpcResult.Failure(reason.ifEmpty { "Connection closed" }),
                        null,
                    )
                }
            },
        )

        val completed = latch.await(RPC_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        if (!completed) {
            socket.cancel()
            return RpcResult.Failure("Timed out contacting daemon")
        }
        return outcome.get() ?: RpcResult.Failure("Daemon request failed")
    }
}
