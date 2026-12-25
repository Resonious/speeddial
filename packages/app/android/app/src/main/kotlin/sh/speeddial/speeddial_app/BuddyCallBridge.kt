package sh.speeddial.speeddial_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Bridges Flutter's `BuddyVoiceTransport` to [BuddyCallService] over
 * `sh.speeddial/buddy_voice` (commands) and `sh.speeddial/buddy_voice_events`
 * (live WebRTC state, DataChannel messages, mute/route changes).
 */
class BuddyCallBridge(private val activity: Activity) {
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    fun attach(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result -> onMethodCall(call, result) }
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL).also { ch ->
            ch.setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                        eventSink = events
                    }

                    override fun onCancel(arguments: Any?) {
                        eventSink = null
                    }
                },
            )
        }
    }

    fun detach() {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        eventSink = null
        pendingPermissionResult?.error("detached", "Activity detached", null)
        pendingPermissionResult = null
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        val result = pendingPermissionResult ?: return true
        pendingPermissionResult = null
        var micGranted = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        for (i in permissions.indices) {
            if (permissions[i] == Manifest.permission.RECORD_AUDIO && i < grantResults.size) {
                micGranted = grantResults[i] == PackageManager.PERMISSION_GRANTED
            }
        }
        if (micGranted) {
            BuddyCallService.prewarmWebRtc(activity.applicationContext)
        }
        result.success(micGranted)
        return true
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> result.success(true)

            "requestPermissions" -> requestCallPermissions(result)

            "startCall" -> {
                val buddyId = call.argument<String>("buddyId").orEmpty()
                val buddyName = call.argument<String>("buddyName") ?: "Buddy"
                val callId = call.argument<String>("callId").orEmpty()
                val webrtcUrl = call.argument<String>("webrtcUrl").orEmpty()
                val authToken = call.argument<String>("authToken").orEmpty()
                if (webrtcUrl.isEmpty() || authToken.isEmpty()) {
                    result.error("invalid_arguments", "Missing webrtcUrl or authToken", null)
                    return
                }
                val intent = Intent(activity, BuddyCallService::class.java).apply {
                    action = BuddyCallService.ACTION_START
                    putExtra(BuddyCallService.EXTRA_BUDDY_ID, buddyId)
                    putExtra(BuddyCallService.EXTRA_BUDDY_NAME, buddyName)
                    putExtra(BuddyCallService.EXTRA_CALL_ID, callId)
                    putExtra(BuddyCallService.EXTRA_WEBRTC_URL, webrtcUrl)
                    putExtra(BuddyCallService.EXTRA_AUTH_TOKEN, authToken)
                }
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        activity.startForegroundService(intent)
                    } else {
                        activity.startService(intent)
                    }
                    result.success(true)
                } catch (error: RuntimeException) {
                    result.error("service_start_failed", error.message, null)
                }
            }

            "reconnect" -> {
                val webrtcUrl = call.argument<String>("webrtcUrl").orEmpty()
                val authToken = call.argument<String>("authToken").orEmpty()
                val service = BuddyCallService.activeService
                if (service == null) {
                    result.error("no_active_call", "BuddyCallService is not running", null)
                    return
                }
                service.reconnect(webrtcUrl, authToken)
                result.success(true)
            }

            "sendEvent" -> {
                val json = call.argument<String>("json").orEmpty()
                val ok = BuddyCallService.activeService?.sendDataChannelEvent(json) ?: false
                result.success(ok)
            }

            "setMuted" -> {
                val muted = call.argument<Boolean>("muted") ?: false
                BuddyCallService.activeService?.setMuted(muted)
                result.success(null)
            }

            "setSpeakerphone" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                BuddyCallService.activeService?.setSpeakerphone(enabled)
                result.success(null)
            }

            "playCue" -> {
                val cue = call.argument<String>("cue").orEmpty()
                BuddyCallService.activeService?.playCue(cue)
                result.success(null)
            }

            "endCall" -> {
                BuddyCallService.activeService?.endCall()
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun requestCallPermissions(result: MethodChannel.Result) {
        val needed = mutableListOf<String>()
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.RECORD_AUDIO)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            ContextCompat.checkSelfPermission(activity, Manifest.permission.BLUETOOTH_CONNECT)
            != PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.BLUETOOTH_CONNECT)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(activity, Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        if (needed.isEmpty()) {
            BuddyCallService.prewarmWebRtc(activity.applicationContext)
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            result.error("in_progress", "Permission request already in progress", null)
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(activity, needed.toTypedArray(), PERMISSION_REQUEST_CODE)
    }

    companion object {
        private const val METHOD_CHANNEL = "sh.speeddial/buddy_voice"
        private const val EVENT_CHANNEL = "sh.speeddial/buddy_voice_events"
        private const val PERMISSION_REQUEST_CODE = 7336

        private val mainHandler = Handler(Looper.getMainLooper())
        @Volatile
        private var eventSink: EventChannel.EventSink? = null

        fun dispatchEvent(event: Map<String, Any?>) {
            mainHandler.post {
                eventSink?.success(event)
            }
        }
    }
}
