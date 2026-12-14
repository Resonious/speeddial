package sh.speeddial.speeddial_app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

/** Exports staged files and opens saved downloads without copying bytes across Flutter channels. */
class DownloadSaver(private val activity: Activity) {
    private var pending: MethodChannel.Result? = null
    private var source: File? = null

    fun save(path: String?, name: String?, result: MethodChannel.Result) {
        if (pending != null) {
            result.error("download_busy", "A save picker is already open", null)
            return
        }
        try {
            val file = File(requireNotNull(path)).canonicalFile
            require(file.isFile && file.path.startsWith(activity.cacheDir.canonicalPath + File.separator)) {
                "Invalid temporary download file"
            }
            pending = result
            source = file
            // Keep application/octet-stream so DocumentsUI does not append an
            // unwanted extra extension to filenames like main.dart or notes.md.
            activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/octet-stream"
                putExtra(Intent.EXTRA_TITLE, name ?: file.name)
            }, REQUEST_CODE)
        } catch (error: Exception) {
            pending = null
            source = null
            result.error("download_save", error.message, null)
        }
    }

    fun open(uriString: String?, mimeType: String?, result: MethodChannel.Result) {
        if (uriString.isNullOrBlank()) {
            result.error("invalid_arguments", "Missing file URI", null)
            return
        }
        try {
            val uri = Uri.parse(uriString)
            require(uri.scheme == "content") { "Unsupported file URI scheme" }
            val resolvedType = mimeType
                ?.takeIf { it.isNotBlank() && it != "application/octet-stream" }
                ?: activity.contentResolver.getType(uri)
                    ?.takeIf { it.isNotBlank() && it != "application/octet-stream" }
                ?: "*/*"
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, resolvedType)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                clipData = ClipData.newRawUri(null, uri)
            }
            activity.startActivity(intent)
            result.success(true)
        } catch (_: ActivityNotFoundException) {
            result.error("no_app", "No app is available to open this file", null)
        } catch (error: Exception) {
            result.error("download_open", error.message ?: "Could not open file", null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val result = pending ?: return true
        val file = source
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null || file == null) {
            pending = null
            source = null
            result.success(null)
            return true
        }
        thread(name = "speeddial-download-save") {
            try {
                val output = activity.contentResolver.openOutputStream(uri, "wt")
                    ?: throw IllegalStateException("Could not open the destination")
                output.use { sink -> file.inputStream().use { it.copyTo(sink, 64 * 1024) } }
                activity.runOnUiThread {
                    pending = null
                    source = null
                    result.success(uri.toString())
                }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    pending = null
                    source = null
                    result.error("download_save", error.message, null)
                }
            }
        }
        return true
    }

    companion object {
        private const val REQUEST_CODE = 8401
    }
}
