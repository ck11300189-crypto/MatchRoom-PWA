package com.matchroom.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.os.Build
import android.app.RemoteInput
import android.speech.tts.TextToSpeech
import org.json.JSONObject
import java.util.Locale
import java.util.concurrent.Executors

/**
 * System notifications + TTS for use while the game is in the foreground.
 *
 * Heads-up display relies on a high-importance channel; there is no
 * full-screen intent (restricted to calls/alarms on Android 14+ and would
 * yank the user out of the game). If the user lowers the channel importance,
 * enables DND / game-mode suppression, or denies POST_NOTIFICATIONS, the
 * notification still lands in the shade and TTS can still speak.
 *
 * The pairing-code notification uses RemoteInput so the code can be typed
 * from the notification shade while the system pairing dialog stays open
 * (switching to MatchRoom would dismiss/rotate the code).
 */
class NotifyBridge private constructor(context: Context) {

    private val appContext = context.applicationContext
    private val manager = appContext.getSystemService(NotificationManager::class.java)

    // ------------------------------------------------------------------ TTS

    @Volatile private var tts: TextToSpeech? = null
    @Volatile private var ttsReady = false
    @Volatile private var ttsLanguageOk = false
    private val pendingUtterances = mutableListOf<String>()

    private fun ensureTts() {
        if (tts != null) return
        synchronized(this) {
            if (tts != null) return
            tts = TextToSpeech(appContext) { status ->
                if (status == TextToSpeech.SUCCESS) {
                    val engine = tts ?: return@TextToSpeech
                    val result = engine.setLanguage(Locale.TAIWAN)
                    ttsLanguageOk = result != TextToSpeech.LANG_MISSING_DATA &&
                        result != TextToSpeech.LANG_NOT_SUPPORTED
                    if (!ttsLanguageOk) {
                        val zh = engine.setLanguage(Locale.CHINESE)
                        ttsLanguageOk = zh != TextToSpeech.LANG_MISSING_DATA &&
                            zh != TextToSpeech.LANG_NOT_SUPPORTED
                    }
                    engine.setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    )
                    ttsReady = true
                    synchronized(pendingUtterances) {
                        pendingUtterances.forEach { speakNow(it.removePrefix("\u0001"), it.startsWith("\u0001")) }
                        pendingUtterances.clear()
                    }
                }
            }
        }
    }

    fun speak(text: String, queen: Boolean = false) {
        if (text.isBlank()) return
        ensureTts()
        if (!ttsReady) {
            synchronized(pendingUtterances) {
                if (pendingUtterances.size < 3) pendingUtterances += (if (queen) "\u0001" else "") + text
            }
            return
        }
        speakNow(text, queen)
    }

    private fun speakNow(text: String, queen: Boolean = false) {
        try {
            val engine = tts ?: return
            if (queen) {
                // 冰之女皇：挑中文女聲、音調略低、語速略慢，整句一次播報不逐字
                val female = engine.voices?.firstOrNull { v ->
                    (v.locale.language == "zh" || v.locale.language == "cmn") &&
                    v.features?.contains("female") == true
                } ?: engine.voices?.firstOrNull { v ->
                    (v.locale.language == "zh" || v.locale.language == "cmn") &&
                    Regex("female|woman|mei|yating|hsiao", RegexOption.IGNORE_CASE).containsMatchIn(v.name)
                }
                if (female != null) engine.voice = female
                engine.setPitch(0.82f); engine.setSpeechRate(0.92f)
            } else { engine.setPitch(1.0f); engine.setSpeechRate(1.0f) }
            engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "matchroom-${System.currentTimeMillis()}")
        } catch (_: Throwable) { }
    }

    fun stopSpeaking() {
        try { tts?.stop() } catch (_: Throwable) { }
    }

    fun shutdownTts() {
        try { tts?.shutdown() } catch (_: Throwable) { }
        tts = null
        ttsReady = false
    }

    fun ttsStateJson(): JSONObject = JSONObject().apply {
        put("initialised", tts != null)
        put("ready", ttsReady)
        put("languageOk", ttsLanguageOk)
    }

    // ---------------------------------------------------------- notifications

    fun createChannels() {
        if (Build.VERSION.SDK_INT < 26) return
        // Reuses the existing 1.3.0 channel id so the user's channel setting
        // carries over; creating an existing channel is a no-op.
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_RACE, "MatchRoom 選圖通知", NotificationManager.IMPORTANCE_HIGH)
                .apply { description = "房間選圖完成時通知" }
        )
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_SCORE, "MatchRoom 成績偵測", NotificationManager.IMPORTANCE_HIGH)
                .apply { description = "自動偵測到成績時通知" }
        )
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_SESSION, "MatchRoom 比賽進行中", NotificationManager.IMPORTANCE_LOW)
                .apply { description = "比賽期間保持連線與自動偵測成績" }
        )
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_PAIRING, "MatchRoom 無線偵錯配對", NotificationManager.IMPORTANCE_HIGH)
                .apply { description = "輸入無線偵錯配對碼" }
        )
    }

    fun notificationsEnabled(): Boolean =
        if (Build.VERSION.SDK_INT >= 24) manager.areNotificationsEnabled() else true

    private fun openAppIntent(requestCode: Int): PendingIntent {
        val intent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            appContext, requestCode, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun builder(channelId: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= 26) Notification.Builder(appContext, channelId)
        else Notification.Builder(appContext)

    /**
     * Next-race announcement. Title/body/speakText are composed by JS so
     * wording follows the app language and includes map + team/own scores.
     */
    fun notifyNextRace(
        title: String,
        body: String,
        speakText: String?,
        ttsEnabled: Boolean,
        notificationId: Int = ID_NEXT_RACE
    ) {
        createChannels()
        val notification = builder(CHANNEL_RACE)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(openAppIntent(2001))
            .setAutoCancel(true)
            .setOnlyAlertOnce(false)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .apply {
                if (Build.VERSION.SDK_INT < 26) {
                    @Suppress("DEPRECATION")
                    setPriority(Notification.PRIORITY_HIGH)
                    setDefaults(Notification.DEFAULT_ALL)
                }
            }
            .build()
        manager.cancel(notificationId); manager.notify(notificationId, notification)
        if (ttsEnabled && !speakText.isNullOrBlank()) speak(speakText)
    }

    fun notifyScoreDetected(title: String, body: String, speakText: String?, ttsEnabled: Boolean) {
        createChannels()
        val notification = builder(CHANNEL_SCORE)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(openAppIntent(2002))
            .setAutoCancel(true)
            .setOnlyAlertOnce(false)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .apply {
                if (Build.VERSION.SDK_INT < 26) {
                    @Suppress("DEPRECATION")
                    setPriority(Notification.PRIORITY_HIGH)
                    setDefaults(Notification.DEFAULT_ALL)
                }
            }
            .build()
        manager.cancel(ID_SCORE); manager.notify(ID_SCORE, notification)
        if (ttsEnabled && !speakText.isNullOrBlank()) speak(speakText)
    }

    fun notifySimple(title: String, body: String, id: Int = ID_SIMPLE) {
        createChannels()
        val notification = builder(CHANNEL_SCORE)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(openAppIntent(2003))
            .setAutoCancel(true)
            .build()
        manager.cancel(id); manager.notify(id, notification)
    }

    /** Persistent low-importance notification for the foreground service. */
    fun sessionNotification(title: String, body: String, stopAction: PendingIntent?): Notification {
        createChannels()
        return builder(CHANNEL_SESSION)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle(title)
            .setContentText(body)
            .setContentIntent(openAppIntent(2004))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .apply {
                if (stopAction != null) {
                    addAction(android.R.drawable.ic_menu_close_clear_cancel, "停止", stopAction)
                }
            }
            .build()
    }

    // --------------------------------------------------------------- pairing

    /**
     * Post a notification with a RemoteInput reply field for the 6-digit
     * pairing code. The user opens Developer options > Wireless debugging >
     * Pair device with pairing code, pulls down the shade, and types the code
     * here without leaving the system dialog.
     */
    fun startPairingNotification() {
        createChannels()
        val remoteInput = RemoteInput.Builder(KEY_PAIRING_CODE)
            .setLabel("6 位數配對碼")
            .build()
        val replyIntent = Intent(appContext, PairingCodeReceiver::class.java)
            .setAction(ACTION_PAIRING_CODE)
        // RemoteInput requires a mutable PendingIntent.
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
        val replyPendingIntent = PendingIntent.getBroadcast(appContext, 3001, replyIntent, flags)
        val action = Notification.Action.Builder(
            android.R.drawable.ic_dialog_info, "輸入配對碼", replyPendingIntent
        ).addRemoteInput(remoteInput).build()
        val notification = builder(CHANNEL_PAIRING)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("MatchRoom 無線偵錯配對")
            .setContentText("開啟「開發人員選項 > 無線偵錯 > 使用配對碼配對裝置」，再從這裡輸入 6 位數配對碼")
            .setStyle(
                Notification.BigTextStyle().bigText(
                    "開啟「開發人員選項 > 無線偵錯 > 使用配對碼配對裝置」，" +
                        "保持配對對話框開啟，拉下通知欄點「輸入配對碼」輸入 6 位數配對碼。"
                )
            )
            .setContentIntent(openAppIntent(2005))
            .setOngoing(true)
            .addAction(action)
            .build()
        manager.notify(ID_PAIRING, notification)
    }

    fun cancelPairingNotification() = manager.cancel(ID_PAIRING)

    companion object {
        const val CHANNEL_RACE = "matchroom_map_updates" // existing 1.3.0 channel
        const val CHANNEL_SCORE = "matchroom_score"
        const val CHANNEL_SESSION = "matchroom_session"
        const val CHANNEL_PAIRING = "matchroom_pairing"

        const val ID_NEXT_RACE = 4101
        const val ID_SCORE = 4102
        const val ID_SIMPLE = 4103
        const val ID_PAIRING = 4104
        const val ID_SESSION = 4105

        const val ACTION_PAIRING_CODE = "com.matchroom.app.test.ACTION_PAIRING_CODE"
        const val KEY_PAIRING_CODE = "pairing_code"

        @Volatile private var instance: NotifyBridge? = null
        fun get(context: Context): NotifyBridge =
            instance ?: synchronized(this) {
                instance ?: NotifyBridge(context.applicationContext).also { instance = it }
            }
    }
}

/**
 * Receives the pairing code typed into the notification RemoteInput and runs
 * the (blocking) pairing handshake off the main thread.
 */
class PairingCodeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != NotifyBridge.ACTION_PAIRING_CODE) return
        val code = RemoteInput.getResultsFromIntent(intent)
            ?.getCharSequence(NotifyBridge.KEY_PAIRING_CODE)?.toString()?.trim().orEmpty()
        val notify = NotifyBridge.get(context)
        if (code.isEmpty()) {
            notify.notifySimple("配對失敗", "沒有收到配對碼，請重新輸入", NotifyBridge.ID_PAIRING)
            return
        }
        val pending = goAsync()
        val appContext = context.applicationContext
        Executors.newSingleThreadExecutor().execute {
            try {
                val result = AdbBridge.get(appContext).pairWithCode(code)
                if (result.isSuccess) {
                    notify.cancelPairingNotification()
                    notify.notifySimple("配對成功", "無線偵錯已配對，之後會自動連線截圖辨識成績")
                } else {
                    notify.notifySimple(
                        "配對失敗",
                        result.exceptionOrNull()?.message ?: "請確認配對對話框仍開啟、配對碼未過期後再試一次",
                        NotifyBridge.ID_PAIRING
                    )
                    // Re-post the input notification so the user can retry
                    // without going back into MatchRoom.
                    notify.startPairingNotification()
                }
                AndroidBridge.emitEvent(
                    "adbPairResult",
                    JSONObject().apply {
                        put("ok", result.isSuccess)
                        put("error", result.exceptionOrNull()?.message ?: JSONObject.NULL)
                        put("adb", AdbBridge.get(appContext).stateJson())
                    }
                )
            } finally {
                pending.finish()
            }
        }
    }
}
