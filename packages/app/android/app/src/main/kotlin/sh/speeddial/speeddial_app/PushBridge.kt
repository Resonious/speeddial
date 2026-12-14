package sh.speeddial.speeddial_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Bridges native Android Firebase Cloud Messaging and notification permission
 * state to Flutter over `sh.speeddial/push`. Tolerates builds without
 * `google-services.json` by reporting `configured = false` instead of throwing.
 */
class PushBridge(private val activity: Activity) {
    private var channel: MethodChannel? = null
    private var ready = false
    private var pendingLink: String? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    fun attach(messenger: BinaryMessenger) {
        val methodChannel = MethodChannel(messenger, CHANNEL_NAME)
        channel = methodChannel
        activeInstance = this
        methodChannel.setMethodCallHandler { call, result ->
            onMethodCall(call, result)
        }
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        ready = false
        if (activeInstance === this) {
            activeInstance = null
        }
        pendingPermissionResult?.error("detached", "Activity detached", null)
        pendingPermissionResult = null
    }

    fun onForegroundChanged(foreground: Boolean) {
        isAppForeground = foreground
    }

    fun readNotificationIntent(intent: Intent?) {
        if (intent == null) return
        val link = intent.getStringExtra(EXTRA_NOTIFICATION_LINK)
            ?: intent.dataString?.takeIf {
                it.startsWith("speeddial://session") ||
                    it.startsWith("speeddial://buddy") ||
                    it.startsWith("speeddial://relay")
            }
            ?: return
        intent.removeExtra(EXTRA_NOTIFICATION_LINK)
        if (intent.action == ChatNotificationManager.ACTION_OPEN_NOTIFICATION) {
            intent.data = null
        }
        if (ready) {
            channel?.invokeMethod("onNotificationLink", link)
        } else {
            pendingLink = link
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        val result = pendingPermissionResult ?: return true
        pendingPermissionResult = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        markPermissionRequested()
        result.success(if (granted) "granted" else "denied")
        return true
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> fetchStatus(result)
            "requestPermission" -> requestNotificationPermission(result)
            "setActiveTarget" -> {
                val sessionId = call.argument<String>("sessionId")
                val buddyId = call.argument<String>("buddyId")
                activeSessionId = sessionId
                activeBuddyId = buddyId
                ChatNotificationManager.clearConversation(activity, sessionId, buddyId)
                result.success(null)
            }
            "syncEndpoints" -> {
                @Suppress("UNCHECKED_CAST")
                val endpoints = call.argument<List<Map<String, String>>>("endpoints")
                    ?: emptyList()
                DaemonRpcClient.saveEndpoints(activity, endpoints)
                result.success(null)
            }
            "takeInitialLink" -> {
                ready = true
                result.success(pendingLink)
                pendingLink = null
            }
            else -> result.notImplemented()
        }
    }

    private fun isFirebaseConfigured(): Boolean {
        return try {
            FirebaseApp.getApps(activity).isNotEmpty()
        } catch (_: Throwable) {
            false
        }
    }

    private fun permissionStatus(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return if (NotificationManagerCompat.from(activity).areNotificationsEnabled()) {
                "granted"
            } else {
                "denied"
            }
        }
        val granted = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) return "granted"
        return if (hasRequestedPermission()) "denied" else "notDetermined"
    }

    private fun fetchStatus(result: MethodChannel.Result) {
        val configured = isFirebaseConfigured()
        val permission = permissionStatus()
        val name = deviceDisplayName()
        if (!configured) {
            result.success(
                mapOf(
                    "configured" to false,
                    "permission" to permission,
                    "token" to null,
                    "deviceName" to name,
                ),
            )
            return
        }
        try {
            FirebaseMessaging.getInstance().token
                .addOnSuccessListener { token ->
                    result.success(
                        mapOf(
                            "configured" to true,
                            "permission" to permission,
                            "token" to token,
                            "deviceName" to name,
                        ),
                    )
                }
                .addOnFailureListener {
                    result.success(
                        mapOf(
                            "configured" to true,
                            "permission" to permission,
                            "token" to null,
                            "deviceName" to name,
                        ),
                    )
                }
        } catch (_: Throwable) {
            result.success(
                mapOf(
                    "configured" to false,
                    "permission" to permission,
                    "token" to null,
                    "deviceName" to name,
                ),
            )
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(permissionStatus())
            return
        }
        if (ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success("granted")
            return
        }
        if (pendingPermissionResult != null) {
            result.error("in_progress", "Permission request already in progress", null)
            return
        }
        pendingPermissionResult = result
        markPermissionRequested()
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            PERMISSION_REQUEST_CODE,
        )
    }

    private fun hasRequestedPermission(): Boolean {
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_PERMISSION_REQUESTED, false)
    }

    private fun markPermissionRequested() {
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_PERMISSION_REQUESTED, true).apply()
    }

    private fun deviceDisplayName(): String {
        val manufacturer = (Build.MANUFACTURER ?: "").trim()
        val model = (Build.MODEL ?: "").trim()
        if (model.isEmpty()) return "Android device"
        if (manufacturer.isEmpty() ||
            model.lowercase().startsWith(manufacturer.lowercase())
        ) {
            return model
        }
        val capitalized = manufacturer.replaceFirstChar { it.uppercase() }
        return "$capitalized $model"
    }

    companion object {
        const val CHANNEL_NAME = "sh.speeddial/push"
        const val EXTRA_NOTIFICATION_LINK = "sh.speeddial.EXTRA_NOTIFICATION_LINK"
        private const val PERMISSION_REQUEST_CODE = 7332
        private const val PREFS_NAME = "speeddial_push"
        private const val KEY_PERMISSION_REQUESTED = "permission_requested"

        private val mainHandler = Handler(Looper.getMainLooper())

        @Volatile
        private var activeInstance: PushBridge? = null

        @Volatile
        var isAppForeground: Boolean = false
            private set

        @Volatile
        var activeSessionId: String? = null
            private set

        @Volatile
        var activeBuddyId: String? = null
            private set

        fun notifyTokenRefresh(token: String) {
            mainHandler.post {
                activeInstance?.channel?.invokeMethod("onTokenRefresh", token)
            }
        }
    }
}
