package sh.speeddial.speeddial_app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.app.RemoteInput
import androidx.core.content.ContextCompat
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.ColorUtils
import androidx.core.graphics.drawable.IconCompat
import org.json.JSONArray
import org.json.JSONObject

/**
 * Builds modern Android chat-style (`MessagingStyle`) notifications with
 * conversation shortcuts, per-thread message history, inline `RemoteInput`
 * direct reply, one-tap permission approve/reject, Continue, and Mark as read.
 */
object ChatNotificationManager {
    const val KEY_REPLY_TEXT = "reply_text"

    const val ACTION_REPLY = "sh.speeddial.action.NOTIFICATION_REPLY"
    const val ACTION_PERMISSION = "sh.speeddial.action.NOTIFICATION_PERMISSION"
    const val ACTION_CONTINUE = "sh.speeddial.action.NOTIFICATION_CONTINUE"
    const val ACTION_MARK_READ = "sh.speeddial.action.NOTIFICATION_MARK_READ"
    const val ACTION_CLEAR_HISTORY = "sh.speeddial.action.NOTIFICATION_CLEAR"
    const val ACTION_OPEN_NOTIFICATION = "sh.speeddial.action.OPEN_NOTIFICATION"

    const val EXTRA_CONV_KEY = "conv_key"
    const val EXTRA_EVENT = "event"
    const val EXTRA_TITLE = "title"
    const val EXTRA_SENDER_NAME = "sender_name"
    const val EXTRA_SESSION_ID = "session_id"
    const val EXTRA_PROJECT_ID = "project_id"
    const val EXTRA_BUDDY_ID = "buddy_id"
    const val EXTRA_BUDDY_COLOR = "buddy_color"
    const val EXTRA_REQUEST_ID = "request_id"
    const val EXTRA_OPTION_ID = "option_id"
    const val EXTRA_OPTION_LABEL = "option_label"
    const val EXTRA_COMPLETION_REVISION = "completion_revision"

    private const val CHANNEL_ATTENTION = "speeddial_attention"
    private const val CHANNEL_TURNS = "speeddial_turns"
    private const val CHANNEL_BUDDY = "speeddial_buddy"
    private const val CHANNEL_GENERAL = "speeddial_general"

    private const val GROUP_KEY = "sh.speeddial.CONVERSATIONS"
    private const val SUMMARY_NOTIFICATION_ID = 7330
    private const val TEST_NOTIFICATION_ID = 7331
    private const val EMBER_COLOR = 0xFFE85D2A.toInt()
    private const val AMBER_COLOR = 0xFFD97706.toInt()
    private const val ERROR_COLOR = 0xFFDC2626.toInt()

    private const val THREAD_PREFS = "speeddial_chat_threads"
    private const val MAX_THREAD_MESSAGES = 8

    data class ThreadMessage(
        val senderName: String,
        val text: String,
        val timestamp: Long,
        val isUser: Boolean,
    )

    data class ConversationMeta(
        val convKey: String,
        val event: String,
        val title: String,
        val senderName: String,
        val sessionId: String? = null,
        val projectId: String? = null,
        val buddyId: String? = null,
        val buddyColor: String? = null,
        val requestId: String? = null,
        val allowOptionId: String? = null,
        val rejectOptionId: String? = null,
        val completionRevision: Int? = null,
    )

    fun postIncoming(context: Context, data: Map<String, String>) {
        if (data.isEmpty()) return

        val event = data["event"] ?: "general"
        val title = data["title"]?.takeIf { it.isNotBlank() } ?: "SpeedDial"
        val body = data["body"] ?: ""
        val sessionId = data["sessionId"]?.takeIf { it.isNotBlank() }
        val projectId = data["projectId"]?.takeIf { it.isNotBlank() }
        val buddyId = data["buddyId"]?.takeIf { it.isNotBlank() }
        val buddyColor = normalizeHexColor(data["buddyColor"])
        val requestId = data["requestId"]?.takeIf { it.isNotBlank() }
        val allowOptionId = data["allowOptionId"]?.takeIf { it.isNotBlank() }
        val rejectOptionId = data["rejectOptionId"]?.takeIf { it.isNotBlank() }
        val completionRevision = data["completionRevision"]?.toIntOrNull()
        val senderName = data["senderName"]?.takeIf { it.isNotBlank() }
            ?: if (buddyId != null) title else "Agent"

        // Suppress notifications when the user is already viewing this exact
        // session or Buddy in the foreground (always deliver explicit tests).
        if (event != "test" && PushBridge.isAppForeground) {
            if (sessionId != null && sessionId == PushBridge.activeSessionId) return
            if (buddyId != null && buddyId == PushBridge.activeBuddyId) return
        }

        if (!hasNotificationPermission(context)) return
        ensureChannels(context)

        if (event == "test" || (sessionId == null && buddyId == null)) {
            postSimpleNotification(context, event, title, body)
            return
        }

        val convKey = conversationKey(sessionId, buddyId) ?: return
        val meta = ConversationMeta(
            convKey = convKey,
            event = event,
            title = title,
            senderName = senderName,
            sessionId = sessionId,
            projectId = projectId,
            buddyId = buddyId,
            buddyColor = buddyColor,
            requestId = requestId,
            allowOptionId = allowOptionId,
            rejectOptionId = rejectOptionId,
            completionRevision = completionRevision,
        )

        val displayBody = body.ifBlank {
            when (event) {
                "permission_request" -> "Approval needed"
                "session_error" -> "Encountered an error"
                else -> "Finished"
            }
        }
        val messages = appendMessage(
            context,
            convKey,
            ThreadMessage(
                senderName = senderName,
                text = displayBody,
                timestamp = System.currentTimeMillis(),
                isUser = false,
            ),
        )
        postChatNotification(context, meta, messages, silent = false)
    }

    fun appendLocalMessageAndRepost(
        context: Context,
        meta: ConversationMeta,
        text: String,
        isUser: Boolean,
        includeQuickActions: Boolean = true,
    ) {
        if (!hasNotificationPermission(context)) return
        ensureChannels(context)
        val messages = appendMessage(
            context,
            meta.convKey,
            ThreadMessage(
                senderName = if (isUser) "You" else meta.senderName,
                text = text,
                timestamp = System.currentTimeMillis(),
                isUser = isUser,
            ),
        )
        val updatedMeta = if (includeQuickActions) {
            meta
        } else {
            meta.copy(
                requestId = null,
                allowOptionId = null,
                rejectOptionId = null,
            )
        }
        postChatNotification(context, updatedMeta, messages, silent = true)
    }

    fun clearConversation(
        context: Context,
        sessionId: String?,
        buddyId: String?,
    ) {
        val convKey = conversationKey(sessionId, buddyId) ?: return
        clearThread(context, convKey)
        NotificationManagerCompat.from(context).cancel(notificationIdForKey(convKey))
        updateSummaryIfNeeded(context)
    }

    fun dismissAndClear(context: Context, convKey: String) {
        clearThread(context, convKey)
        NotificationManagerCompat.from(context).cancel(notificationIdForKey(convKey))
        updateSummaryIfNeeded(context)
    }

    fun clearThread(context: Context, convKey: String) {
        synchronized(this) {
            context.getSharedPreferences(THREAD_PREFS, Context.MODE_PRIVATE)
                .edit()
                .remove(convKey)
                .apply()
        }
    }

    private fun postChatNotification(
        context: Context,
        meta: ConversationMeta,
        messages: List<ThreadMessage>,
        silent: Boolean,
    ) {
        val channelId = when (meta.event) {
            "permission_request", "session_error" -> CHANNEL_ATTENTION
            "turn_complete" -> CHANNEL_TURNS
            "buddy_reply" -> CHANNEL_BUDDY
            else -> CHANNEL_GENERAL
        }
        val priority = when (meta.event) {
            "permission_request", "session_error" -> NotificationCompat.PRIORITY_HIGH
            else -> NotificationCompat.PRIORITY_DEFAULT
        }
        val isBuddy = meta.buddyId != null
        val parsedBuddyColor = parseHexColorInt(meta.buddyColor)
        val buddyAccent = parsedBuddyColor ?: EMBER_COLOR
        val accentColor = when {
            isBuddy -> buddyAccent
            meta.event == "permission_request" -> AMBER_COLOR
            meta.event == "session_error" -> ERROR_COLOR
            else -> EMBER_COLOR
        }

        val avatarIcon = if (isBuddy) {
            createBuddyAvatarIcon(
                baseColor = buddyAccent,
                upset = meta.event == "session_error",
            )
        } else {
            createAvatarIcon(
                label = meta.title,
                backgroundColor = accentColor,
            )
        }
        val senderPerson = Person.Builder()
            .setKey(if (isBuddy) "buddy:${meta.buddyId}" else "agent:${meta.senderName}")
            .setName(meta.senderName)
            .setIcon(avatarIcon)
            .build()
        val mePerson = Person.Builder()
            .setKey("speeddial_me")
            .setName("You")
            .build()

        val style = NotificationCompat.MessagingStyle(mePerson)
            .setGroupConversation(!isBuddy)
        if (!isBuddy) {
            style.setConversationTitle(meta.title)
        }
        for (msg in messages) {
            if (msg.isUser) {
                style.addMessage(msg.text, msg.timestamp, null as Person?)
            } else {
                val person = if (msg.senderName == meta.senderName) {
                    senderPerson
                } else {
                    Person.Builder()
                        .setKey("sender:${msg.senderName}")
                        .setName(msg.senderName)
                        .setIcon(avatarIcon)
                        .build()
                }
                style.addMessage(msg.text, msg.timestamp, person)
            }
        }

        val notificationId = notificationIdForKey(meta.convKey)
        val deepLink = buildDeepLink(meta.sessionId, meta.projectId, meta.buddyId)
        val tapIntent = Intent(context, MainActivity::class.java).apply {
            action = ACTION_OPEN_NOTIFICATION
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (deepLink != null) {
                data = Uri.parse(deepLink)
                putExtra(PushBridge.EXTRA_NOTIFICATION_LINK, deepLink)
            }
        }
        val contentIntent = PendingIntent.getActivity(
            context,
            notificationId,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val deleteIntent = PendingIntent.getBroadcast(
            context,
            notificationId + 1,
            Intent(context, NotificationActionReceiver::class.java).apply {
                action = ACTION_CLEAR_HISTORY
                putExtra(EXTRA_CONV_KEY, meta.convKey)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val shortcut = publishConversationShortcut(
            context = context,
            meta = meta,
            person = senderPerson,
            avatar = avatarIcon,
            tapIntent = tapIntent,
        )

        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_stat_speeddial)
            .setColor(accentColor)
            .setStyle(style)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(priority)
            .setAutoCancel(true)
            .setOnlyAlertOnce(silent)
            .setSilent(silent)
            .setGroup(GROUP_KEY)
            .setContentIntent(contentIntent)
            .setDeleteIntent(deleteIntent)

        if (shortcut != null) {
            builder.setShortcutInfo(shortcut)
        }

        // Action 1: Permission quick buttons (Allow / Reject) when a non-question
        // permission request is parked.
        if (meta.event == "permission_request" &&
            meta.sessionId != null &&
            meta.requestId != null &&
            (meta.allowOptionId != null || meta.rejectOptionId != null)
        ) {
            if (meta.allowOptionId != null) {
                builder.addAction(
                    buildPermissionAction(
                        context = context,
                        meta = meta,
                        optionId = meta.allowOptionId,
                        label = "Allow",
                        requestCodeOffset = 2,
                    ),
                )
            }
            if (meta.rejectOptionId != null) {
                builder.addAction(
                    buildPermissionAction(
                        context = context,
                        meta = meta,
                        optionId = meta.rejectOptionId,
                        label = "Reject",
                        requestCodeOffset = 3,
                    ),
                )
            }
        } else {
            // Inline direct reply action (sessions + Buddies).
            builder.addAction(buildReplyAction(context, meta, notificationId))

            if (meta.event == "session_error" && meta.sessionId != null) {
                builder.addAction(buildContinueAction(context, meta, notificationId))
            } else if (meta.event == "turn_complete" || meta.event == "buddy_reply") {
                builder.addAction(buildMarkReadAction(context, meta, notificationId))
            }
        }

        NotificationManagerCompat.from(context).notify(notificationId, builder.build())
        updateSummaryIfNeeded(context)
    }

    private fun buildReplyAction(
        context: Context,
        meta: ConversationMeta,
        notificationId: Int,
    ): NotificationCompat.Action {
        val remoteInput = RemoteInput.Builder(KEY_REPLY_TEXT)
            .setLabel("Reply to ${meta.title.take(28)}…")
            .build()
        val intent = baseActionIntent(context, ACTION_REPLY, meta)
        // Android 12+ requires FLAG_MUTABLE for RemoteInput PendingIntents, and
        // Android 14+ requires an explicit component Intent (set above).
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            notificationId + 10,
            intent,
            flags,
        )
        return NotificationCompat.Action.Builder(
            R.drawable.ic_stat_speeddial,
            "Reply",
            pendingIntent,
        )
            .addRemoteInput(remoteInput)
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
            .setShowsUserInterface(false)
            .build()
    }

    private fun buildPermissionAction(
        context: Context,
        meta: ConversationMeta,
        optionId: String,
        label: String,
        requestCodeOffset: Int,
    ): NotificationCompat.Action {
        val intent = baseActionIntent(context, ACTION_PERMISSION, meta).apply {
            putExtra(EXTRA_REQUEST_ID, meta.requestId)
            putExtra(EXTRA_OPTION_ID, optionId)
            putExtra(EXTRA_OPTION_LABEL, label)
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            notificationIdForKey(meta.convKey) + requestCodeOffset,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Action.Builder(0, label, pendingIntent)
            .setShowsUserInterface(false)
            .build()
    }

    private fun buildContinueAction(
        context: Context,
        meta: ConversationMeta,
        notificationId: Int,
    ): NotificationCompat.Action {
        val intent = baseActionIntent(context, ACTION_CONTINUE, meta)
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            notificationId + 20,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Action.Builder(0, "Continue", pendingIntent)
            .setShowsUserInterface(false)
            .build()
    }

    private fun buildMarkReadAction(
        context: Context,
        meta: ConversationMeta,
        notificationId: Int,
    ): NotificationCompat.Action {
        val intent = baseActionIntent(context, ACTION_MARK_READ, meta).apply {
            meta.completionRevision?.let { putExtra(EXTRA_COMPLETION_REVISION, it) }
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            notificationId + 30,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Action.Builder(0, "Mark as read", pendingIntent)
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_MARK_AS_READ)
            .setShowsUserInterface(false)
            .build()
    }

    private fun baseActionIntent(
        context: Context,
        action: String,
        meta: ConversationMeta,
    ): Intent = Intent(context, NotificationActionReceiver::class.java).apply {
        this.action = action
        putExtra(EXTRA_CONV_KEY, meta.convKey)
        putExtra(EXTRA_EVENT, meta.event)
        putExtra(EXTRA_TITLE, meta.title)
        putExtra(EXTRA_SENDER_NAME, meta.senderName)
        meta.sessionId?.let { putExtra(EXTRA_SESSION_ID, it) }
        meta.projectId?.let { putExtra(EXTRA_PROJECT_ID, it) }
        meta.buddyId?.let { putExtra(EXTRA_BUDDY_ID, it) }
        meta.buddyColor?.let { putExtra(EXTRA_BUDDY_COLOR, it) }
    }

    private fun publishConversationShortcut(
        context: Context,
        meta: ConversationMeta,
        person: Person,
        avatar: IconCompat,
        tapIntent: Intent,
    ): ShortcutInfoCompat? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        return try {
            val shortcutId = "conv_${meta.convKey.replace(':', '_')}"
            val launchIntent = Intent(tapIntent).apply {
                action = Intent.ACTION_VIEW
            }
            val shortcut = ShortcutInfoCompat.Builder(context, shortcutId)
                .setShortLabel(meta.title.take(40))
                .setLongLabel(meta.title)
                .setIcon(avatar)
                .setPerson(person)
                .setLongLived(true)
                .setIntent(launchIntent)
                .build()
            ShortcutManagerCompat.pushDynamicShortcut(context, shortcut)
            shortcut
        } catch (_: Throwable) {
            null
        }
    }

    private fun postSimpleNotification(
        context: Context,
        event: String,
        title: String,
        body: String,
    ) {
        val tapIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            TEST_NOTIFICATION_ID,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(context, CHANNEL_GENERAL)
            .setSmallIcon(R.drawable.ic_stat_speeddial)
            .setColor(EMBER_COLOR)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)

        val id = if (event == "test") TEST_NOTIFICATION_ID else notificationIdForKey("general:$event")
        NotificationManagerCompat.from(context).notify(id, builder.build())
    }

    private fun updateSummaryIfNeeded(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val activeConversations = manager.activeNotifications.count {
            it.notification.group == GROUP_KEY && it.id != SUMMARY_NOTIFICATION_ID
        }
        if (activeConversations >= 2) {
            val summary = NotificationCompat.Builder(context, CHANNEL_TURNS)
                .setSmallIcon(R.drawable.ic_stat_speeddial)
                .setColor(EMBER_COLOR)
                .setContentTitle("SpeedDial")
                .setContentText("$activeConversations active conversations")
                .setGroup(GROUP_KEY)
                .setGroupSummary(true)
                .setAutoCancel(true)
                .setSilent(true)
                .build()
            if (hasNotificationPermission(context)) {
                NotificationManagerCompat.from(context).notify(SUMMARY_NOTIFICATION_ID, summary)
            }
        } else {
            NotificationManagerCompat.from(context).cancel(SUMMARY_NOTIFICATION_ID)
        }
    }

    private fun appendMessage(
        context: Context,
        convKey: String,
        message: ThreadMessage,
    ): List<ThreadMessage> = synchronized(this) {
        val prefs = context.getSharedPreferences(THREAD_PREFS, Context.MODE_PRIVATE)
        val existing = mutableListOf<ThreadMessage>()
        val raw = prefs.getString(convKey, null)
        if (raw != null) {
            try {
                val arr = JSONArray(raw)
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    existing.add(
                        ThreadMessage(
                            senderName = obj.optString("s", "Agent"),
                            text = obj.optString("t", ""),
                            timestamp = obj.optLong("ts", System.currentTimeMillis()),
                            isUser = obj.optBoolean("u", false),
                        ),
                    )
                }
            } catch (_: Exception) {
                existing.clear()
            }
        }
        existing.add(message)
        val trimmed = if (existing.size > MAX_THREAD_MESSAGES) {
            existing.subList(existing.size - MAX_THREAD_MESSAGES, existing.size)
        } else {
            existing
        }
        val out = JSONArray()
        for (item in trimmed) {
            out.put(
                JSONObject().apply {
                    put("s", item.senderName)
                    put("t", item.text)
                    put("ts", item.timestamp)
                    put("u", item.isUser)
                },
            )
        }
        prefs.edit().putString(convKey, out.toString()).apply()
        trimmed.toList()
    }

    private fun createAvatarIcon(label: String, backgroundColor: Int): IconCompat {
        val size = 96
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = backgroundColor
            style = Paint.Style.FILL
        }
        canvas.drawCircle(size / 2f, size / 2f, size / 2f, bgPaint)

        val initial = label.trim().firstOrNull { it.isLetterOrDigit() }
            ?.uppercaseChar()
            ?.toString()
            ?: "S"
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 44f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        val metrics = textPaint.fontMetrics
        val baseline = size / 2f - (metrics.ascent + metrics.descent) / 2f
        canvas.drawText(initial, size / 2f, baseline, textPaint)
        return IconCompat.createWithBitmap(bitmap)
    }

    private fun normalizeHexColor(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        if (trimmed.length != 7 || trimmed[0] != '#') return null
        for (i in 1 until 7) {
            val c = trimmed[i]
            val valid = (c in '0'..'9') || (c in 'a'..'f') || (c in 'A'..'F')
            if (!valid) return null
        }
        return trimmed.uppercase()
    }

    private fun parseHexColorInt(hex: String?): Int? {
        val normalized = normalizeHexColor(hex) ?: return null
        return try {
            Color.parseColor(normalized)
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    /**
     * Paints the Buddy flame character in its configured color inside a dark,
     * color-tinted circular badge for Android chat notifications and shortcuts.
     */
    private fun createBuddyAvatarIcon(baseColor: Int, upset: Boolean): IconCompat {
        val size = 128
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = size / 2f
        val cy = size / 2f

        val hsl = FloatArray(3)
        ColorUtils.colorToHSL(baseColor, hsl)
        val bodyL = hsl[2].coerceIn(0.44f, 0.70f)
        val bodyColor = ColorUtils.HSLToColor(floatArrayOf(hsl[0], hsl[1], bodyL))
        val rootColor = ColorUtils.HSLToColor(
            floatArrayOf(
                hsl[0],
                (hsl[1] * 1.08f).coerceAtMost(1f),
                (bodyL - 0.13f).coerceIn(0.16f, 0.48f),
            ),
        )
        val tipColor = ColorUtils.blendARGB(bodyColor, Color.WHITE, 0.34f)
        val coreColor = ColorUtils.blendARGB(bodyColor, Color.WHITE, 0.80f)
        val inkColor = ColorUtils.blendARGB(rootColor, Color.BLACK, 0.75f)

        // Deep tinted backdrop circle so the Buddy's color reads at a glance.
        val bgColor = ColorUtils.HSLToColor(
            floatArrayOf(hsl[0], hsl[1].coerceIn(0.40f, 0.75f), 0.16f),
        )
        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = bgColor
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy, cx, bgPaint)

        val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = RadialGradient(
                cx,
                cy + size * 0.04f,
                cx,
                intArrayOf(
                    ColorUtils.setAlphaComponent(bodyColor, 95),
                    ColorUtils.setAlphaComponent(bodyColor, 0),
                ),
                floatArrayOf(0f, 1f),
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawCircle(cx, cy, cx, glowPaint)

        val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = ColorUtils.setAlphaComponent(bodyColor, 145)
            style = Paint.Style.STROKE
            strokeWidth = 3.5f
        }
        canvas.drawCircle(cx, cy, cx - 2f, ringPaint)

        // Flame body & teardrop core in the same normalized space as Flame.
        val baseY = size * 0.84f
        val halfWidth = size * 0.28f
        val height = size * 0.68f
        canvas.save()
        canvas.translate(cx, baseY)
        canvas.scale(halfWidth, -height)

        val tipX = 0.10f
        val tipY = 0.96f
        val tongueX = -0.60f
        val tongueY = 0.66f
        val bodyPath = Path().apply {
            moveTo(tipX, tipY)
            cubicTo(tipX + 0.10f, tipY - 0.22f, 0.86f, 0.66f, 0.86f, 0.34f)
            cubicTo(0.86f, 0.13f, 0.50f, 0f, 0f, 0f)
            cubicTo(-0.50f, 0f, -0.86f, 0.13f, -0.86f, 0.34f)
            cubicTo(-0.86f, 0.50f, tongueX - 0.10f, tongueY - 0.22f, tongueX, tongueY)
            cubicTo(
                tongueX + 0.06f,
                tongueY - 0.14f,
                -0.32f,
                tongueY - 0.20f,
                -0.20f,
                tongueY - 0.16f,
            )
            cubicTo(
                -0.20f + (tipX - (-0.20f)) * 0.40f,
                tongueY - 0.08f,
                tipX - 0.03f,
                tipY - 0.25f,
                tipX,
                tipY,
            )
            close()
        }
        val bodyPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f,
                0f,
                0f,
                1f,
                intArrayOf(
                    rootColor,
                    bodyColor,
                    ColorUtils.blendARGB(bodyColor, tipColor, 0.30f),
                ),
                floatArrayOf(0f, 0.50f, 1f),
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawPath(bodyPath, bodyPaint)

        val coreTipX = 0.04f
        val coreTipY = 0.60f
        val corePath = Path().apply {
            moveTo(coreTipX, coreTipY)
            cubicTo(coreTipX + 0.06f, coreTipY - 0.14f, 0.50f, 0.42f, 0.50f, 0.25f)
            cubicTo(0.50f, 0.12f, 0.28f, 0.05f, 0f, 0.05f)
            cubicTo(-0.28f, 0.05f, -0.50f, 0.12f, -0.50f, 0.25f)
            cubicTo(-0.50f, 0.42f, coreTipX - 0.06f, coreTipY - 0.14f, coreTipX, coreTipY)
            close()
        }
        val corePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f,
                0f,
                0f,
                0.66f,
                intArrayOf(coreColor, tipColor),
                null,
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawPath(corePath, corePaint)
        canvas.restore()

        // Buddy face features.
        val unit = halfWidth
        val faceCx = cx + halfWidth * 0.03f
        val faceCy = baseY - height * 0.30f
        val eyeGap = unit * 0.36f
        val eyeW = unit * 0.21f
        val eyeH = unit * 0.29f
        val line = (unit * 0.085f).coerceAtLeast(2.2f)

        val inkPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = inkColor
            style = Paint.Style.FILL
        }
        val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = inkColor
            style = Paint.Style.STROKE
            strokeWidth = line
            strokeCap = Paint.Cap.ROUND
        }
        val lightPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = ColorUtils.setAlphaComponent(coreColor, 230)
            style = Paint.Style.FILL
        }

        if (!upset) {
            val blushPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = ColorUtils.setAlphaComponent(rootColor, 115)
                style = Paint.Style.FILL
            }
            for (side in floatArrayOf(-1f, 1f)) {
                val bx = faceCx + side * unit * 0.60f
                val by = faceCy + unit * 0.20f
                val bw = unit * 0.13f
                val bh = unit * 0.065f
                canvas.drawOval(RectF(bx - bw, by - bh, bx + bw, by + bh), blushPaint)
            }
        }

        for (side in floatArrayOf(-1f, 1f)) {
            val ex = faceCx + side * eyeGap
            val ey = faceCy
            canvas.drawOval(
                RectF(ex - eyeW / 2f, ey - eyeH / 2f, ex + eyeW / 2f, ey + eyeH / 2f),
                inkPaint,
            )
            canvas.drawCircle(
                ex + eyeW * 0.18f,
                ey - eyeH * 0.20f,
                eyeW * 0.20f,
                lightPaint,
            )
        }

        val mouthY = faceCy + unit * 0.27f
        val mw = unit * 0.24f
        val mouthPath = Path()
        if (upset) {
            for (side in floatArrayOf(-1f, 1f)) {
                val bx = faceCx + side * eyeGap
                val by = faceCy - eyeH * 0.95f
                canvas.drawLine(
                    bx - side * eyeW * 0.60f,
                    by - eyeH * 0.25f,
                    bx + side * eyeW * 0.60f,
                    by + eyeH * 0.05f,
                    strokePaint,
                )
            }
            mouthPath.moveTo(faceCx - mw / 2f, mouthY + unit * 0.07f)
            mouthPath.quadTo(faceCx, mouthY - unit * 0.07f, faceCx + mw / 2f, mouthY + unit * 0.07f)
        } else {
            mouthPath.moveTo(faceCx - mw / 2f, mouthY - unit * 0.03f)
            mouthPath.quadTo(faceCx, mouthY + unit * 0.11f, faceCx + mw / 2f, mouthY - unit * 0.03f)
        }
        canvas.drawPath(mouthPath, strokePaint)

        return IconCompat.createWithBitmap(bitmap)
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

    fun conversationKey(sessionId: String?, buddyId: String?): String? = when {
        sessionId != null && sessionId.isNotBlank() -> "session:$sessionId"
        buddyId != null && buddyId.isNotBlank() -> "buddy:$buddyId"
        else -> null
    }

    private fun notificationIdForKey(convKey: String): Int {
        // Reserve wide spacing (step of 64) so per-action request codes
        // (+1, +2, +3, +10, +20, +30) never collide across conversations.
        val bucket = (convKey.hashCode() and 0x003fffff).coerceAtLeast(200)
        return bucket * 64
    }

    private fun hasNotificationPermission(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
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
                description = "Buddy chat messages"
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
}
