package sh.speeddial.speeddial_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaRecorder
import android.media.ToneGenerator
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.audio.JavaAudioDeviceModule

/**
 * Foreground service owning an active screen-off Gemini Live WebRTC voice call
 * with a SpeedDial Buddy.
 *
 * Keeps microphone capture, Opus RTP audio, Bluetooth earbud routing, wake lock,
 * and the `"events"` DataChannel alive while the phone screen is off, and exposes
 * ongoing lock-screen Mute / End Call notification controls.
 */
class BuddyCallService : Service() {
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "speeddial-buddy-call").apply { isDaemon = true }
    }
    private val httpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .build()
    }

    private var audioManager: AudioManager? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var previousAudioMode: Int = AudioManager.MODE_NORMAL
    private var wakeLock: PowerManager.WakeLock? = null
    private var noisyReceiverRegistered = false
    private var audioDeviceCallback: AudioDeviceCallback? = null

    private var peerConnectionFactory: PeerConnectionFactory? = null
    private var audioDeviceModule: JavaAudioDeviceModule? = null
    private var audioSource: AudioSource? = null
    private var localAudioTrack: AudioTrack? = null
    private var peerConnection: PeerConnection? = null
    private var eventsChannel: DataChannel? = null

    @Volatile private var activeBuddyId: String = ""
    @Volatile private var activeBuddyName: String = "Buddy"
    @Volatile private var activeCallId: String = ""
    @Volatile private var startedAtMs: Long = 0L
    @Volatile private var muted: Boolean = false
    @Volatile private var speakerphone: Boolean = false
    @Volatile private var currentRoute: String = "earpiece"
    @Volatile private var connectionStatusText: String = "Connecting…"
    private val tearingDown = AtomicBoolean(false)

    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                // Incoming cellular phone call or another app grabbed exclusive audio:
                // auto-mute so we don't leak conversation into Gemini while paused.
                if (!muted) {
                    setMutedInternal(true, notifyFlutter = true)
                    emitEvent(
                        mapOf(
                            "type" to "audioFocusLost",
                            "transient" to (change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT),
                        ),
                    )
                }
            }
        }
    }

    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                // Earbuds disconnected while walking: auto-mute so the phone in
                // your pocket doesn't accidentally stream ambient noise.
                setMutedInternal(true, notifyFlutter = true)
                refreshAudioRouting()
                emitEvent(mapOf("type" to "earbudsDisconnected"))
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        activeService = this
        audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        when (action) {
            ACTION_START -> {
                val buddyId = intent.getStringExtra(EXTRA_BUDDY_ID).orEmpty()
                val buddyName = intent.getStringExtra(EXTRA_BUDDY_NAME) ?: "Buddy"
                val callId = intent.getStringExtra(EXTRA_CALL_ID).orEmpty()
                val webrtcUrl = intent.getStringExtra(EXTRA_WEBRTC_URL).orEmpty()
                val authToken = intent.getStringExtra(EXTRA_AUTH_TOKEN).orEmpty()
                if (webrtcUrl.isEmpty() || authToken.isEmpty()) {
                    emitError("Missing WebRTC URL or ephemeral auth token")
                    stopSelf()
                    return START_NOT_STICKY
                }
                tearingDown.set(false)
                activeBuddyId = buddyId
                activeBuddyName = buddyName
                activeCallId = callId
                startedAtMs = System.currentTimeMillis()
                muted = false
                speakerphone = false
                connectionStatusText = "Connecting…"

                if (!promoteForeground()) {
                    emitError("Android denied microphone foreground service promotion")
                    stopSelf()
                    return START_NOT_STICKY
                }
                executor.execute {
                    startCallInternal(webrtcUrl, authToken)
                }
            }

            ACTION_TOGGLE_MUTE -> {
                executor.execute {
                    setMutedInternal(!muted, notifyFlutter = true)
                }
            }

            ACTION_END -> {
                emitEvent(mapOf("type" to "notificationEndRequested"))
                executor.execute {
                    teardownAndStop(sendComplete = true)
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        if (activeService === this) {
            activeService = null
        }
        teardownSync(sendComplete = false)
        executor.shutdownNow()
        super.onDestroy()
    }

    // -------------------------------------------------------------------------
    // Public commands invoked from BuddyCallBridge
    // -------------------------------------------------------------------------

    fun reconnect(webrtcUrl: String, authToken: String) {
        executor.execute {
            if (tearingDown.get()) return@execute
            connectionStatusText = "Reconnecting…"
            updateNotification()
            emitConnectionState("reconnecting")
            playCueInternal("reconnecting")
            closePeerOnly(sendComplete = false)
            if (!connectPeerInternal(webrtcUrl, authToken)) {
                emitConnectionState("failed")
            }
        }
    }

    fun sendDataChannelEvent(json: String): Boolean {
        val channel = eventsChannel
        if (channel == null || channel.state() != DataChannel.State.OPEN) {
            return false
        }
        val bytes = json.toByteArray(StandardCharsets.UTF_8)
        return channel.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))
    }

    fun setMuted(value: Boolean) {
        executor.execute {
            setMutedInternal(value, notifyFlutter = true)
        }
    }

    fun setSpeakerphone(enabled: Boolean) {
        executor.execute {
            speakerphone = enabled
            refreshAudioRouting()
            updateNotification()
        }
    }

    fun playCue(cue: String) {
        executor.execute {
            playCueInternal(cue)
        }
    }

    fun endCall() {
        executor.execute {
            teardownAndStop(sendComplete = true)
        }
    }

    // -------------------------------------------------------------------------
    // Foreground, WakeLock, Audio routing
    // -------------------------------------------------------------------------

    private fun promoteForeground(): Boolean {
        return try {
            val notification = buildNotification()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (error: RuntimeException) {
            Log.e(LOG_TAG, "Failed to start microphone foreground service", error)
            false
        }
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(POWER_SERVICE) as? PowerManager ?: return
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "speeddial:buddy_call").apply {
            setReferenceCounted(false)
            // Safety ceiling of 4 hours; always released in teardown.
            acquire(TimeUnit.HOURS.toMillis(4))
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: RuntimeException) {
            // Best effort.
        }
        wakeLock = null
    }

    private fun configureAudioSession() {
        val am = audioManager ?: return
        previousAudioMode = am.mode

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            val focusReq = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(attrs)
                .setAcceptsDelayedFocusGain(false)
                .setOnAudioFocusChangeListener(audioFocusListener)
                .build()
            audioFocusRequest = focusReq
            am.requestAudioFocus(focusReq)
        } else {
            @Suppress("DEPRECATION")
            am.requestAudioFocus(
                audioFocusListener,
                AudioManager.STREAM_VOICE_CALL,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
            )
        }

        am.mode = AudioManager.MODE_IN_COMMUNICATION

        if (!noisyReceiverRegistered) {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(noisyReceiver, filter, RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(noisyReceiver, filter)
            }
            noisyReceiverRegistered = true
        }

        if (audioDeviceCallback == null) {
            val callback = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
                    executor.execute { refreshAudioRouting() }
                }

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
                    executor.execute { refreshAudioRouting() }
                }
            }
            audioDeviceCallback = callback
            am.registerAudioDeviceCallback(callback, null)
        }

        refreshAudioRouting()
    }

    private fun refreshAudioRouting() {
        val am = audioManager ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val devices = am.availableCommunicationDevices
                val preferred = if (speakerphone) {
                    devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                } else {
                    devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLE_HEADSET }
                        ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
                        ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
                        ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET }
                        ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
                }
                if (preferred != null) {
                    am.setCommunicationDevice(preferred)
                    currentRoute = when (preferred.type) {
                        AudioDeviceInfo.TYPE_BLE_HEADSET,
                        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth"
                        AudioDeviceInfo.TYPE_USB_HEADSET,
                        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired"
                        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
                        else -> "earpiece"
                    }
                }
            } else {
                @Suppress("DEPRECATION")
                if (speakerphone) {
                    am.stopBluetoothSco()
                    am.isBluetoothScoOn = false
                    am.isSpeakerphoneOn = true
                    currentRoute = "speaker"
                } else {
                    am.isSpeakerphoneOn = false
                    if (am.isBluetoothScoAvailableOffCall) {
                        am.startBluetoothSco()
                        am.isBluetoothScoOn = true
                        currentRoute = "bluetooth"
                    } else {
                        currentRoute = "earpiece"
                    }
                }
            }
        } catch (error: Throwable) {
            Log.w(LOG_TAG, "Failed to update communication audio route", error)
        }
        emitEvent(
            mapOf(
                "type" to "audioRouteChanged",
                "route" to currentRoute,
                "speakerphone" to speakerphone,
            ),
        )
    }

    private fun releaseAudioSession() {
        val am = audioManager ?: return
        if (noisyReceiverRegistered) {
            try {
                unregisterReceiver(noisyReceiver)
            } catch (_: RuntimeException) {
                // Already unregistered.
            }
            noisyReceiverRegistered = false
        }
        audioDeviceCallback?.let { cb ->
            try {
                am.unregisterAudioDeviceCallback(cb)
            } catch (_: RuntimeException) {
                // Best effort.
            }
        }
        audioDeviceCallback = null

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                am.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                am.stopBluetoothSco()
                @Suppress("DEPRECATION")
                am.isBluetoothScoOn = false
                @Suppress("DEPRECATION")
                am.isSpeakerphoneOn = false
            }
            am.mode = previousAudioMode
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let { am.abandonAudioFocusRequest(it) }
                audioFocusRequest = null
            } else {
                @Suppress("DEPRECATION")
                am.abandonAudioFocus(audioFocusListener)
            }
        } catch (error: RuntimeException) {
            Log.w(LOG_TAG, "Error releasing audio session", error)
        }
    }

    private fun setMutedInternal(value: Boolean, notifyFlutter: Boolean) {
        muted = value
        localAudioTrack?.setEnabled(!value)
        audioDeviceModule?.setMicrophoneMute(value)
        updateNotification()
        if (notifyFlutter) {
            emitEvent(mapOf("type" to "muteChanged", "muted" to value))
        }
    }

    // -------------------------------------------------------------------------
    // WebRTC setup, SDP handshake, DataChannel
    // -------------------------------------------------------------------------

    private fun startCallInternal(webrtcUrl: String, authToken: String) {
        try {
            acquireWakeLock()
            configureAudioSession()
            ensureWebRtcInitialized()
            if (!connectPeerInternal(webrtcUrl, authToken)) {
                teardownAndStop(sendComplete = false)
            }
        } catch (error: Throwable) {
            Log.e(LOG_TAG, "Buddy voice call startup failed", error)
            emitError(error.message ?: error.javaClass.simpleName)
            teardownAndStop(sendComplete = false)
        }
    }

    private fun ensureWebRtcInitialized() {
        if (peerConnectionFactory != null) return
        ensureWebRtcGlobals(applicationContext)
        val adm = JavaAudioDeviceModule.builder(applicationContext)
            .setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setUseHardwareAcousticEchoCanceler(true)
            .setUseHardwareNoiseSuppressor(true)
            .createAudioDeviceModule()
        audioDeviceModule = adm

        peerConnectionFactory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(adm)
            .createPeerConnectionFactory()

        val audioConstraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("googEchoCancellation", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("googHighpassFilter", "true"))
        }
        audioSource = peerConnectionFactory!!.createAudioSource(audioConstraints)
        localAudioTrack = peerConnectionFactory!!.createAudioTrack("speeddial_mic", audioSource).apply {
            setEnabled(!muted)
        }
    }

    private fun connectPeerInternal(webrtcUrl: String, authToken: String): Boolean {
        val factory = peerConnectionFactory
        val micTrack = localAudioTrack
        if (factory == null || micTrack == null) {
            emitError("WebRTC audio stack not initialized")
            return false
        }

        val iceServers = listOf(
            PeerConnection.IceServer.builder("stun:stun.l.google.com:19302").createIceServer(),
        )
        val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }

        val iceCompleteLatch = CountDownLatch(1)
        val hasCandidate = AtomicBoolean(false)

        val pc = factory.createPeerConnection(
            rtcConfig,
            object : PeerConnection.Observer {
                override fun onSignalingChange(state: PeerConnection.SignalingState?) {}

                override fun onIceConnectionChange(state: PeerConnection.IceConnectionState?) {
                    try {
                        Log.d(LOG_TAG, "ICE connection state: $state")
                        when (state) {
                            PeerConnection.IceConnectionState.CONNECTED,
                            PeerConnection.IceConnectionState.COMPLETED -> {
                                connectionStatusText = "On call"
                                emitConnectionState("connected")
                                executor.execute {
                                    updateNotification()
                                    playCueInternal("connected")
                                }
                            }
                            PeerConnection.IceConnectionState.DISCONNECTED -> {
                                connectionStatusText = "Reconnecting…"
                                emitConnectionState("disconnected")
                                executor.execute {
                                    updateNotification()
                                    playCueInternal("reconnecting")
                                }
                            }
                            PeerConnection.IceConnectionState.FAILED -> {
                                connectionStatusText = "Connection lost"
                                emitConnectionState("failed")
                                executor.execute {
                                    updateNotification()
                                    playCueInternal("error")
                                }
                            }
                            else -> {}
                        }
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in onIceConnectionChange", error)
                    }
                }

                override fun onIceConnectionReceivingChange(receiving: Boolean) {}

                override fun onIceGatheringChange(state: PeerConnection.IceGatheringState?) {
                    try {
                        if (state == PeerConnection.IceGatheringState.COMPLETE) {
                            iceCompleteLatch.countDown()
                        }
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in onIceGatheringChange", error)
                    }
                }

                override fun onIceCandidate(candidate: IceCandidate?) {
                    hasCandidate.set(true)
                    // Server-reflexive / relay candidates are enough for the
                    // single-POST SDP offer to Google's ICE-lite edge; don't
                    // stall waiting for slow IPv6/secondary interface timeouts.
                    val sdp = candidate?.sdp.orEmpty()
                    if (sdp.contains(" typ srflx") || sdp.contains(" typ relay")) {
                        iceCompleteLatch.countDown()
                    }
                }

                override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>?) {}

                override fun onAddStream(stream: MediaStream?) {}

                override fun onRemoveStream(stream: MediaStream?) {}

                override fun onDataChannel(channel: DataChannel?) {
                    try {
                        if (channel != null && channel.label() == "events") {
                            attachDataChannel(channel)
                        }
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in onDataChannel", error)
                    }
                }

                override fun onRenegotiationNeeded() {}

                override fun onAddTrack(
                    receiver: RtpReceiver?,
                    streams: Array<out MediaStream>?,
                ) {
                    try {
                        val track = receiver?.track()
                        if (track is AudioTrack) {
                            track.setEnabled(true)
                        }
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in onAddTrack", error)
                    }
                }
            },
        )
        if (pc == null) {
            emitError("Could not create WebRTC PeerConnection")
            return false
        }
        peerConnection = pc

        // Add local microphone track and negotiate the `"events"` DataChannel
        // before creating the SDP offer (matches Google Live Interactions WebRTC spec).
        pc.addTrack(micTrack, listOf("speeddial_stream"))
        val dcInit = DataChannel.Init().apply { ordered = true }
        val dc = pc.createDataChannel("events", dcInit)
        attachDataChannel(dc)

        val offerConstraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveVideo", "false"))
        }
        val offerSdp = awaitSdpOffer(pc, offerConstraints) ?: run {
            emitError("Failed to create WebRTC SDP offer")
            return false
        }
        if (!awaitSetLocalDescription(pc, offerSdp)) {
            emitError("Failed to set local WebRTC SDP description")
            return false
        }

        // Wait briefly for initial ICE candidates (capped at 350 ms; releases
        // early as soon as a server-reflexive candidate or COMPLETE arrives).
        iceCompleteLatch.await(350, TimeUnit.MILLISECONDS)
        val gatheredSdp = pc.localDescription?.description ?: offerSdp.description

        val answerSdpText = exchangeSdpOffer(webrtcUrl, authToken, gatheredSdp) ?: return false
        val answerDesc = SessionDescription(SessionDescription.Type.ANSWER, answerSdpText)
        if (!awaitSetRemoteDescription(pc, answerDesc)) {
            emitError("Failed to apply remote WebRTC SDP answer")
            return false
        }
        return true
    }

    private fun attachDataChannel(channel: DataChannel) {
        eventsChannel = channel
        channel.registerObserver(
            object : DataChannel.Observer {
                override fun onBufferedAmountChange(previousAmount: Long) {}

                override fun onStateChange() {
                    try {
                        val state = channel.state()
                        Log.d(LOG_TAG, "DataChannel events state: $state")
                        if (state == DataChannel.State.OPEN) {
                            emitEvent(mapOf("type" to "dataChannelOpen"))
                        } else if (state == DataChannel.State.CLOSED) {
                            emitEvent(mapOf("type" to "dataChannelClosed"))
                        }
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in DataChannel.onStateChange", error)
                    }
                }

                override fun onMessage(buffer: DataChannel.Buffer?) {
                    try {
                        if (buffer == null) return
                        val data = buffer.data
                        val bytes = ByteArray(data.remaining())
                        data.get(bytes)
                        val payload = String(bytes, StandardCharsets.UTF_8)
                        emitEvent(
                            mapOf(
                                "type" to "dataChannelMessage",
                                "payload" to payload,
                            ),
                        )
                    } catch (error: Throwable) {
                        Log.e(LOG_TAG, "Error in DataChannel.onMessage", error)
                    }
                }
            },
        )
    }

    private fun exchangeSdpOffer(
        webrtcUrl: String,
        authToken: String,
        sdpOffer: String,
    ): String? {
        // Matches googleapis/js-genai InteractionWebRTCTransport:
        // POST /v1beta/interactions/{id}:webrtc
        // x-goog-api-key: <auth_token>
        // Content-Type: application/json
        // {"offer_sdp": "..."} -> {"answer_sdp": "..."}
        val payload = JSONObject().put("offer_sdp", sdpOffer).toString()
        val request = Request.Builder()
            .url(webrtcUrl)
            .header("Content-Type", "application/json")
            .header("x-goog-api-key", authToken)
            .post(payload.toRequestBody("application/json".toMediaType()))
            .build()
        return try {
            httpClient.newCall(request).execute().use { response ->
                val rawBody = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    val snippet = extractErrorSnippet(rawBody)
                    Log.e(LOG_TAG, "Gemini WebRTC handshake HTTP ${response.code}: $snippet")
                    emitError("Gemini WebRTC handshake failed (HTTP ${response.code}): $snippet")
                    return null
                }
                val answer = parseAnswerSdp(rawBody)
                if (answer.isBlank()) {
                    emitError("Gemini WebRTC handshake returned an empty SDP answer")
                    return null
                }
                answer
            }
        } catch (error: Exception) {
            Log.e(LOG_TAG, "Gemini WebRTC handshake exception", error)
            emitError("Gemini WebRTC handshake error: ${error.message}")
            null
        }
    }

    private fun extractErrorSnippet(rawBody: String): String {
        val trimmed = rawBody.trim()
        if (trimmed.startsWith("{")) {
            try {
                val json = JSONObject(trimmed)
                val nested = json.optJSONObject("error")?.optString("message").orEmpty()
                if (nested.isNotEmpty()) return nested.take(280)
                val msg = json.optString("message").orEmpty()
                if (msg.isNotEmpty()) return msg.take(280)
            } catch (_: Exception) {
            }
        }
        return trimmed.take(280)
    }

    private fun parseAnswerSdp(rawBody: String): String {
        val trimmed = rawBody.trim()
        if (trimmed.startsWith("{")) {
            try {
                val json = JSONObject(trimmed)
                val sdp = json.optString("answer_sdp")
                    .ifEmpty { json.optString("sdp") }
                if (sdp.isNotEmpty()) return sdp
            } catch (_: Exception) {
                // Fall back to raw SDP body.
            }
        }
        return rawBody
    }

    private fun awaitSdpOffer(
        pc: PeerConnection,
        constraints: MediaConstraints,
    ): SessionDescription? {
        val latch = CountDownLatch(1)
        val out = AtomicReference<SessionDescription?>(null)
        pc.createOffer(
            object : SdpObserver {
                override fun onCreateSuccess(desc: SessionDescription?) {
                    out.set(desc)
                    latch.countDown()
                }
                override fun onSetSuccess() {}
                override fun onCreateFailure(error: String?) {
                    Log.e(LOG_TAG, "createOffer failed: $error")
                    latch.countDown()
                }
                override fun onSetFailure(error: String?) {}
            },
            constraints,
        )
        latch.await(10, TimeUnit.SECONDS)
        return out.get()
    }

    private fun awaitSetLocalDescription(
        pc: PeerConnection,
        desc: SessionDescription,
    ): Boolean {
        val latch = CountDownLatch(1)
        val ok = AtomicBoolean(false)
        pc.setLocalDescription(
            object : SdpObserver {
                override fun onCreateSuccess(sdp: SessionDescription?) {}
                override fun onSetSuccess() {
                    ok.set(true)
                    latch.countDown()
                }
                override fun onCreateFailure(error: String?) {}
                override fun onSetFailure(error: String?) {
                    Log.e(LOG_TAG, "setLocalDescription failed: $error")
                    latch.countDown()
                }
            },
            desc,
        )
        latch.await(10, TimeUnit.SECONDS)
        return ok.get()
    }

    private fun awaitSetRemoteDescription(
        pc: PeerConnection,
        desc: SessionDescription,
    ): Boolean {
        val latch = CountDownLatch(1)
        val ok = AtomicBoolean(false)
        pc.setRemoteDescription(
            object : SdpObserver {
                override fun onCreateSuccess(sdp: SessionDescription?) {}
                override fun onSetSuccess() {
                    ok.set(true)
                    latch.countDown()
                }
                override fun onCreateFailure(error: String?) {}
                override fun onSetFailure(error: String?) {
                    Log.e(LOG_TAG, "setRemoteDescription failed: $error")
                    latch.countDown()
                }
            },
            desc,
        )
        latch.await(10, TimeUnit.SECONDS)
        return ok.get()
    }

    private fun closePeerOnly(sendComplete: Boolean) {
        if (sendComplete) {
            try {
                if (sendDataChannelEvent("""{"event_type":"interaction.complete"}""")) {
                    // Brief pause so the SCTP frame flushes before closing the peer.
                    Thread.sleep(120)
                }
            } catch (_: Throwable) {
                // Best effort.
            }
        }
        try {
            eventsChannel?.unregisterObserver()
            eventsChannel?.close()
        } catch (_: Throwable) {
        }
        eventsChannel = null

        try {
            peerConnection?.close()
            peerConnection?.dispose()
        } catch (_: Throwable) {
        }
        peerConnection = null
    }

    private fun teardownSync(sendComplete: Boolean) {
        if (!tearingDown.compareAndSet(false, true)) return
        closePeerOnly(sendComplete = sendComplete)
        try {
            localAudioTrack?.dispose()
        } catch (_: Throwable) {
        }
        localAudioTrack = null
        try {
            audioSource?.dispose()
        } catch (_: Throwable) {
        }
        audioSource = null
        try {
            peerConnectionFactory?.dispose()
        } catch (_: Throwable) {
        }
        peerConnectionFactory = null
        try {
            audioDeviceModule?.release()
        } catch (_: Throwable) {
        }
        audioDeviceModule = null
        releaseAudioSession()
        releaseWakeLock()
    }

    private fun teardownAndStop(sendComplete: Boolean) {
        playCueInternal("ended")
        teardownSync(sendComplete = sendComplete)
        emitConnectionState("ended")
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    // -------------------------------------------------------------------------
    // Local earbud cues (earcons) & ongoing lock-screen call notification
    // -------------------------------------------------------------------------

    private fun playCueInternal(cue: String) {
        val toneType = when (cue) {
            "connected" -> ToneGenerator.TONE_PROP_ACK
            "reconnecting" -> ToneGenerator.TONE_PROP_BEEP2
            "sub_session_done" -> ToneGenerator.TONE_PROP_BEEP
            "ended" -> ToneGenerator.TONE_PROP_PROMPT
            "error" -> ToneGenerator.TONE_PROP_NACK
            else -> return
        }
        try {
            val gen = ToneGenerator(AudioManager.STREAM_VOICE_CALL, 45)
            gen.startTone(toneType, 160)
            Thread.sleep(190)
            gen.release()
        } catch (_: Throwable) {
            // Audio cues are strictly best-effort.
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Buddy voice calls",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Keeps Buddy voice calls active with the screen off"
            setSound(null, null)
            enableVibration(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            data = Uri.parse("speeddial://buddy?buddyId=${Uri.encode(activeBuddyId)}")
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPending = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val muteIntent = Intent(this, BuddyCallService::class.java).apply {
            action = ACTION_TOGGLE_MUTE
        }
        val mutePending = PendingIntent.getService(
            this,
            1,
            muteIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val endIntent = Intent(this, BuddyCallService::class.java).apply {
            action = ACTION_END
        }
        val endPending = PendingIntent.getService(
            this,
            2,
            endIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val routeBadge = when (currentRoute) {
            "bluetooth" -> "Earbuds"
            "speaker" -> "Speaker"
            "wired" -> "Headset"
            else -> "Phone"
        }
        val subtitle = buildString {
            append(connectionStatusText)
            append(" · ")
            append(routeBadge)
            if (muted) append(" · Muted")
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_speeddial)
            .setColor(0xFFE85D2A.toInt())
            .setContentTitle("Calling $activeBuddyName")
            .setContentText(subtitle)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setUsesChronometer(true)
            .setWhen(if (startedAtMs > 0L) startedAtMs else System.currentTimeMillis())
            .setContentIntent(openPending)
            .addAction(
                0,
                if (muted) "Unmute" else "Mute",
                mutePending,
            )
            .addAction(0, "End call", endPending)
            .build()
    }

    private fun updateNotification() {
        if (tearingDown.get()) return
        try {
            val manager = getSystemService(NotificationManager::class.java) ?: return
            manager.notify(NOTIFICATION_ID, buildNotification())
        } catch (error: RuntimeException) {
            Log.w(LOG_TAG, "Failed to update Buddy call notification", error)
        }
    }

    private fun emitConnectionState(state: String) {
        emitEvent(mapOf("type" to "connectionState", "state" to state))
    }

    private fun emitError(message: String) {
        emitEvent(mapOf("type" to "error", "message" to message))
    }

    private fun emitEvent(event: Map<String, Any?>) {
        BuddyCallBridge.dispatchEvent(event)
    }

    companion object {
        private const val LOG_TAG = "SpeedDialBuddyCall"
        private const val CHANNEL_ID = "speeddial_buddy_call"
        private const val NOTIFICATION_ID = 7335

        const val ACTION_START = "sh.speeddial.buddy_call.START"
        const val ACTION_TOGGLE_MUTE = "sh.speeddial.buddy_call.TOGGLE_MUTE"
        const val ACTION_END = "sh.speeddial.buddy_call.END"

        const val EXTRA_BUDDY_ID = "buddyId"
        const val EXTRA_BUDDY_NAME = "buddyName"
        const val EXTRA_CALL_ID = "callId"
        const val EXTRA_WEBRTC_URL = "webrtcUrl"
        const val EXTRA_AUTH_TOKEN = "authToken"

        private val webrtcGlobalInitDone = AtomicBoolean(false)
        private val webrtcInitLock = Any()
        @Volatile
        var activeService: BuddyCallService? = null

        private fun ensureWebRtcGlobals(appContext: Context) {
            if (webrtcGlobalInitDone.get()) return
            synchronized(webrtcInitLock) {
                if (webrtcGlobalInitDone.get()) return
                PeerConnectionFactory.initialize(
                    PeerConnectionFactory.InitializationOptions.builder(appContext)
                        .createInitializationOptions(),
                )
                webrtcGlobalInitDone.set(true)
            }
        }

        /**
         * Pre-loads `libjingle_peerconnection_so.so` on a background thread
         * while the daemon prepares the Gemini Live interaction, hiding native
         * WebRTC initialization behind the network round-trip.
         */
        fun prewarmWebRtc(appContext: Context) {
            if (webrtcGlobalInitDone.get()) return
            val ctx = appContext.applicationContext
            Thread(
                {
                    try {
                        ensureWebRtcGlobals(ctx)
                    } catch (error: Throwable) {
                        Log.w(LOG_TAG, "WebRTC prewarm failed", error)
                    }
                },
                "speeddial-webrtc-prewarm",
            ).apply {
                isDaemon = true
                start()
            }
        }
    }
}
