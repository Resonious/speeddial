package sh.speeddial.speeddial_app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.view.View
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import kotlin.concurrent.thread

/** Renders local cached or SAF-saved HTML documents in a sandboxed Android WebView. */
class HtmlWebViewFactory(
    private val activity: Activity,
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val params = args as? Map<*, *>
        val path = params?.get("path") as? String
        val uri = params?.get("uri") as? String
        return HtmlWebViewPlatformView(activity, messenger, viewId, path, uri)
    }

    companion object {
        const val VIEW_TYPE = "sh.speeddial/html_view"
    }
}

private class HtmlWebViewPlatformView(
    private val activity: Activity,
    messenger: BinaryMessenger,
    viewId: Int,
    path: String?,
    uri: String?,
) : PlatformView {
    private val channel = MethodChannel(messenger, "${HtmlWebViewFactory.VIEW_TYPE}_$viewId")
    private val webView = WebView(activity)

    @Volatile
    private var disposed = false

    @Volatile
    private var contentLoaded = false

    init {
        webView.setBackgroundColor(Color.TRANSPARENT)
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = false
            allowFileAccess = false
            allowContentAccess = false
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
            setSupportZoom(true)
        }
        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView?,
                request: WebResourceRequest?,
            ): Boolean {
                val url = request?.url ?: return true
                val raw = url.toString()
                if (raw == "about:blank" || raw.startsWith("about:blank#")) {
                    return false
                }
                if (url.scheme in EXTERNAL_SCHEMES) {
                    try {
                        activity.startActivity(Intent(Intent.ACTION_VIEW, url))
                    } catch (_: ActivityNotFoundException) {
                        // Ignore links with no installed handler.
                    }
                    return true
                }
                return true
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                if (!disposed && contentLoaded) {
                    channel.invokeMethod("onLoaded", null)
                }
            }
        }
        loadAsync(path, uri)
    }

    private fun loadAsync(path: String?, uri: String?) {
        thread(name = "speeddial-html-read") {
            try {
                val html = readHtml(path, uri)
                if (disposed) return@thread
                activity.runOnUiThread {
                    if (disposed) return@runOnUiThread
                    contentLoaded = true
                    webView.loadDataWithBaseURL(null, html, "text/html", "UTF-8", null)
                }
            } catch (error: Exception) {
                if (disposed) return@thread
                val message = error.message ?: "Could not load HTML document"
                activity.runOnUiThread {
                    if (disposed) return@runOnUiThread
                    channel.invokeMethod("onError", message)
                }
            }
        }
    }

    private fun readHtml(path: String?, uri: String?): String {
        val stream: InputStream = when {
            !path.isNullOrBlank() -> {
                val file = File(path).canonicalFile
                val cacheRoot = activity.cacheDir.canonicalPath + File.separator
                require(file.isFile && file.path.startsWith(cacheRoot)) {
                    "Invalid cached HTML file"
                }
                file.inputStream()
            }
            !uri.isNullOrBlank() -> {
                val parsed = Uri.parse(uri)
                require(parsed.scheme == "content") { "Unsupported file URI scheme" }
                activity.contentResolver.openInputStream(parsed)
                    ?: throw IllegalStateException("Could not open the saved HTML file")
            }
            else -> throw IllegalArgumentException("Missing HTML source")
        }
        return stream.use { input ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > MAX_HTML_BYTES) {
                    throw IllegalStateException(
                        "This HTML file is too large to preview inline.",
                    )
                }
                output.write(buffer, 0, read)
            }
            output.toString(Charsets.UTF_8.name())
        }
    }

    override fun getView(): View = webView

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        webView.stopLoading()
        webView.webViewClient = WebViewClient()
        webView.loadUrl("about:blank")
        webView.destroy()
    }

    companion object {
        private const val MAX_HTML_BYTES = 16 * 1024 * 1024
        private val EXTERNAL_SCHEMES = setOf("http", "https", "mailto", "tel")
    }
}
