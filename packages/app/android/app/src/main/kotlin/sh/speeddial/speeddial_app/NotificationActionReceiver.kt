package sh.speeddial.speeddial_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.RemoteInput
import kotlin.concurrent.thread
import org.json.JSONObject

/**
 * Handles inline notification actions (direct reply, permission Allow/Reject,
 * Continue, Mark as read, and swipe dismissal) directly against saved daemons
 * via [DaemonRpcClient], even when the Flutter UI is not running.
 */
class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val convKey = intent.getStringExtra(ChatNotificationManager.EXTRA_CONV_KEY) ?: return

        if (action == ChatNotificationManager.ACTION_CLEAR_HISTORY) {
            ChatNotificationManager.clearThread(context, convKey)
            return
        }

        val meta = ChatNotificationManager.ConversationMeta(
            convKey = convKey,
            event = intent.getStringExtra(ChatNotificationManager.EXTRA_EVENT) ?: "turn_complete",
            title = intent.getStringExtra(ChatNotificationManager.EXTRA_TITLE) ?: "SpeedDial",
            senderName = intent.getStringExtra(ChatNotificationManager.EXTRA_SENDER_NAME) ?: "Agent",
            sessionId = intent.getStringExtra(ChatNotificationManager.EXTRA_SESSION_ID),
            projectId = intent.getStringExtra(ChatNotificationManager.EXTRA_PROJECT_ID),
            buddyId = intent.getStringExtra(ChatNotificationManager.EXTRA_BUDDY_ID),
            buddyColor = intent.getStringExtra(ChatNotificationManager.EXTRA_BUDDY_COLOR),
            completionRevision = if (intent.hasExtra(ChatNotificationManager.EXTRA_COMPLETION_REVISION)) {
                intent.getIntExtra(ChatNotificationManager.EXTRA_COMPLETION_REVISION, -1)
                    .takeIf { it >= 0 }
            } else {
                null
            },
        )

        val pendingResult = goAsync()
        val appContext = context.applicationContext
        thread(name = "speeddial-notif-action") {
            try {
                when (action) {
                    ChatNotificationManager.ACTION_REPLY -> handleReply(appContext, intent, meta)
                    ChatNotificationManager.ACTION_PERMISSION -> handlePermission(appContext, intent, meta)
                    ChatNotificationManager.ACTION_CONTINUE -> handleContinue(appContext, meta)
                    ChatNotificationManager.ACTION_MARK_READ -> handleMarkRead(appContext, meta)
                }
            } finally {
                pendingResult.finish()
            }
        }
    }

    private fun handleReply(
        context: Context,
        intent: Intent,
        meta: ChatNotificationManager.ConversationMeta,
    ) {
        val replyText = RemoteInput.getResultsFromIntent(intent)
            ?.getCharSequence(ChatNotificationManager.KEY_REPLY_TEXT)
            ?.toString()
            ?.trim()
        if (replyText.isNullOrEmpty()) return

        // Show the user's reply immediately in the chat bubble so Android's
        // inline spinner clears smoothly.
        ChatNotificationManager.appendLocalMessageAndRepost(
            context = context,
            meta = meta,
            text = replyText,
            isUser = true,
        )

        val result = when {
            meta.buddyId != null -> DaemonRpcClient.callAcrossEndpoints(
                context = context,
                method = "buddies.send",
                params = JSONObject().apply {
                    put("buddyId", meta.buddyId)
                    put("text", replyText)
                },
            )
            meta.sessionId != null -> DaemonRpcClient.callAcrossEndpoints(
                context = context,
                method = "sessions.send",
                params = JSONObject().apply {
                    put("sessionId", meta.sessionId)
                    put("text", replyText)
                    put("queue", true)
                },
            )
            else -> DaemonRpcClient.RpcResult.Failure("Missing conversation target")
        }

        if (result is DaemonRpcClient.RpcResult.Failure) {
            ChatNotificationManager.appendLocalMessageAndRepost(
                context = context,
                meta = meta,
                text = "Could not send (${result.message}) — tap to open SpeedDial.",
                isUser = false,
            )
        }
    }

    private fun handlePermission(
        context: Context,
        intent: Intent,
        meta: ChatNotificationManager.ConversationMeta,
    ) {
        val sessionId = meta.sessionId ?: return
        val requestId = intent.getStringExtra(ChatNotificationManager.EXTRA_REQUEST_ID) ?: return
        val optionId = intent.getStringExtra(ChatNotificationManager.EXTRA_OPTION_ID) ?: return
        val label = intent.getStringExtra(ChatNotificationManager.EXTRA_OPTION_LABEL) ?: "Responded"

        val result = DaemonRpcClient.callAcrossEndpoints(
            context = context,
            method = "sessions.respondPermission",
            params = JSONObject().apply {
                put("sessionId", sessionId)
                put("requestId", requestId)
                put("optionId", optionId)
            },
        )
        when (result) {
            is DaemonRpcClient.RpcResult.Success -> {
                ChatNotificationManager.appendLocalMessageAndRepost(
                    context = context,
                    meta = meta.copy(event = "turn_complete"),
                    text = label,
                    isUser = true,
                    includeQuickActions = false,
                )
            }
            is DaemonRpcClient.RpcResult.Failure -> {
                ChatNotificationManager.appendLocalMessageAndRepost(
                    context = context,
                    meta = meta,
                    text = "Could not respond (${result.message}) — tap to open SpeedDial.",
                    isUser = false,
                    includeQuickActions = false,
                )
            }
        }
    }

    private fun handleContinue(
        context: Context,
        meta: ChatNotificationManager.ConversationMeta,
    ) {
        val sessionId = meta.sessionId ?: return
        ChatNotificationManager.appendLocalMessageAndRepost(
            context = context,
            meta = meta.copy(event = "turn_complete"),
            text = "Keep going",
            isUser = true,
        )
        val result = DaemonRpcClient.callAcrossEndpoints(
            context = context,
            method = "sessions.send",
            params = JSONObject().apply {
                put("sessionId", sessionId)
                put("text", "Keep going")
                put("queue", true)
            },
        )
        if (result is DaemonRpcClient.RpcResult.Failure) {
            ChatNotificationManager.appendLocalMessageAndRepost(
                context = context,
                meta = meta,
                text = "Could not send (${result.message}) — tap to open SpeedDial.",
                isUser = false,
            )
        }
    }

    private fun handleMarkRead(
        context: Context,
        meta: ChatNotificationManager.ConversationMeta,
    ) {
        ChatNotificationManager.dismissAndClear(context, meta.convKey)
        when {
            meta.buddyId != null -> {
                DaemonRpcClient.callAcrossEndpoints(
                    context = context,
                    method = "buddies.markRead",
                    params = JSONObject().put("buddyId", meta.buddyId),
                )
            }
            meta.sessionId != null && meta.completionRevision != null -> {
                DaemonRpcClient.callAcrossEndpoints(
                    context = context,
                    method = "sessions.acknowledgeCompletion",
                    params = JSONObject().apply {
                        put("sessionId", meta.sessionId)
                        put("completionRevision", meta.completionRevision)
                    },
                )
            }
        }
    }
}
