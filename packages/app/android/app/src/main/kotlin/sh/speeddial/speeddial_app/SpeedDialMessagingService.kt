package sh.speeddial.speeddial_app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * Receives data-only FCM messages from the centralized SpeedDial push relay,
 * suppresses alerts for the currently visible foreground conversation, and
 * posts native Android notifications that deep-link straight to the session
 * or Buddy.
 */
class SpeedDialMessagingService : FirebaseMessagingService() {

    override fun onNewToken(token: String) {
        super.onNewToken(token)
        PushBridge.notifyTokenRefresh(token)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        val data = message.data
        if (data.isEmpty()) return

        val event = data["event"] ?: "general"
        val title = data["title"]?.takeIf { it.isNotBlank() } ?: "SpeedDial"
        val body = data["body"] ?: ""
        val sessionId = data["sessionId"]?.takeIf { it.isNotBlank() }
        val projectId = data["projectId"]?.takeIf { it.isNotBlank() }
        val buddyId = data["buddyId"]?.takeIf { it.isNotBlank() }

        // Suppress notifications when the user is already looking at this exact
        // session or Buddy in the foreground (always deliver explicit tests).
        if (event != "test" && PushBridge.isAppForeground) {
            if (sessionId != null && sessionId == PushBridge.activeSessionId) return
            if (buddyId != null && buddyId == PushBridge.activeBuddyId) return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }

        ensureChannels()

        val channelId = when (event) {
            "permission_request", "session_error" -> CHANNEL_ATTENTION
            "turn_complete" -> CHANNEL_TURNS
            "buddy_reply" -> CHANNEL_BUDDY
            else -> CHANNEL_GENERAL
        }
        val priority = when (event) {
            "permission_request", "session_error" -> NotificationCompat.PRIORITY_HIGH
            else -> NotificationCompat.PRIORITY_DEFAULT
        }

        val deepLink = buildDeepLink(
            sessionId = sessionId,
            projectId = projectId,
            buddyId = buddyId,
        )
        val tapIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (deepLink != null) {
                putExtra(PushBridge.EXTRA_NOTIFICATION_LINK, deepLink)
            }
        }
        val notificationId = notificationIdFor(
            event = event,
            sessionId = sessionId,
            buddyId = buddyId,
        )
        val pendingIntent = PendingIntent.getActivity(
            this,
            notificationId,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = NotificationCompat.Builder(this, channelId)
            .setSmallIcon(R.drawable.ic_stat_speeddial)
            .setColor(EMBER_COLOR)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(priority)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)

        NotificationManagerCompat.from(this).notify(notificationId, builder.build())
    }

    private fun buildDeepLink(
        sessionId: String?,
        projectId: String?,
        buddyId: String?,
    ): String? {
        if (sessionId != null && projectId != null) {
            return Uri.Builder()
                .scheme("speeddial")
                .authority("session")
                .appendQueryParameter("sessionId", sessionId)
                .appendQueryParameter("projectId", projectId)
                .build()
                .toString()
        }
        if (buddyId != null) {
            return Uri.Builder()
                .scheme("speeddial")
                .authority("buddy")
                .appendQueryParameter("buddyId", buddyId)
                .build()
                .toString()
        }
        return null
    }

    private fun notificationIdFor(
        event: String,
        sessionId: String?,
        buddyId: String?,
    ): Int {
        if (event == "test") return TEST_NOTIFICATION_ID
        val key = when {
            sessionId != null -> "session:$sessionId"
            buddyId != null -> "buddy:$buddyId"
            else -> "general:$event"
        }
        return (key.hashCode() and 0x7fffffff).coerceAtLeast(100)
    }

    private fun ensureChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channels = listOf(
            NotificationChannel(
                CHANNEL_ATTENTION,
                "Needs attention",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Permission approvals, clarifying questions, and session errors"
            },
            NotificationChannel(
                CHANNEL_TURNS,
                "Turn completed",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Completed agent replies"
            },
            NotificationChannel(
                CHANNEL_BUDDY,
                "Buddy",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Proactive Buddy messages"
            },
            NotificationChannel(
                CHANNEL_GENERAL,
                "General",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Test and general SpeedDial notifications"
            },
        )
        manager.createNotificationChannels(channels)
    }

    companion object {
        private const val CHANNEL_ATTENTION = "speeddial_attention"
        private const val CHANNEL_TURNS = "speeddial_turns"
        private const val CHANNEL_BUDDY = "speeddial_buddy"
        private const val CHANNEL_GENERAL = "speeddial_general"
        private const val TEST_NOTIFICATION_ID = 7331
        private const val EMBER_COLOR = 0xFFE85D2A.toInt()
    }
}
