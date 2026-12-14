package sh.speeddial.speeddial_app

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * Receives data-only FCM messages from the centralized SpeedDial push relay
 * and delegates display to [ChatNotificationManager].
 */
class SpeedDialMessagingService : FirebaseMessagingService() {

    override fun onNewToken(token: String) {
        super.onNewToken(token)
        PushBridge.notifyTokenRefresh(token)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        ChatNotificationManager.postIncoming(this, message.data)
    }
}
