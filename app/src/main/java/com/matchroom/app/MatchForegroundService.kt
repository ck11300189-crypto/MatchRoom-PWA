package com.matchroom.app

import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.BitmapFactory
import android.os.Build
import android.os.IBinder
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Foreground service that keeps MatchRoom alive while the game is in front:
 *  - session mode: process stays up so WebView realtime events can still
 *    trigger next-race notifications / TTS;
 *  - watch mode: polls screencap + OCR until a finish/settlement screen is
 *    recognised, then stores the result for JS confirmation and notifies.
 *
 * No overlay / floating ball is used. Must be started while MatchRoom is in
 * the foreground (Android 12+ background FGS start restrictions); JS starts
 * it when entering a match / when a race begins, before switching to the game.
 */
class MatchForegroundService : Service() {

    private val executor = Executors.newSingleThreadExecutor()
    private val watchRunning = AtomicBoolean(false)
    @Volatile private var sessionKeepAlive = false
    @Volatile private var watchConfig: ScoreWatchConfig = ScoreWatchConfig()
    @Volatile private var watchGeneration = 0

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START_SESSION -> {
                sessionKeepAlive = true
                startForegroundWith(sessionTitle(), sessionBody())
            }
            ACTION_START_WATCH -> {
                watchConfig = ScoreWatchConfig.fromJson(intent.getStringExtra(EXTRA_CONFIG_JSON))
                startForegroundWith(
                    watchConfig.string("watchTitle", "MatchRoom 自動偵測成績中"),
                    watchConfig.string("watchBody", "比賽結束後會自動辨識成績並通知你確認")
                )
                startWatchLoop()
            }
            ACTION_STOP_WATCH -> stopWatch()
            ACTION_STOP_SESSION -> {
                sessionKeepAlive = false
                stopWatch()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
            ACTION_STOP_ALL -> {
                sessionKeepAlive = false
                stopWatch()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        watchRunning.set(false)
        executor.shutdownNow()
        super.onDestroy()
    }

    private fun sessionTitle() = "MatchRoom 比賽進行中"
    private fun sessionBody() =
        if (watchRunning.get()) "自動偵測成績中" else "保持連線，選圖完成會通知你"

    private fun startForegroundWith(title: String, body: String) {
        val stopIntent = Intent(this, MatchForegroundService::class.java).setAction(ACTION_STOP_ALL)
        val stopPending = PendingIntent.getService(
            this, 4001, stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotifyBridge.get(this).sessionNotification(title, body, stopPending)
        if (Build.VERSION.SDK_INT >= 34) {
            // Must match android:foregroundServiceType="specialUse" in the
            // manifest plus the PROPERTY_SPECIAL_USE_FGS_SUBTYPE property.
            startForeground(
                NotifyBridge.ID_SESSION, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            @Suppress("DEPRECATION")
            startForeground(NotifyBridge.ID_SESSION, notification)
        }
    }

    private fun refreshNotification() {
        if (sessionKeepAlive || watchRunning.get()) {
            startForegroundWith(sessionTitle(), sessionBody())
        }
    }

    private fun stopWatch() {
        watchGeneration++
        watchRunning.set(false)
        if (!sessionKeepAlive) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else {
            refreshNotification()
        }
    }

    private fun startWatchLoop() {
        val generation = ++watchGeneration
        if (!watchRunning.compareAndSet(false, true)) {
            // A loop is already running; it picks up the new config/generation.
            watchRunning.set(true)
        }
        executor.execute { runWatchLoop(generation) }
    }

    private fun runWatchLoop(generation: Int) {
        val config = watchConfig
        val adb = AdbBridge.get(this)
        val ocr = ScoreOcr.get()
        val notify = NotifyBridge.get(this)
        val startedAt = System.currentTimeMillis()
        val deadline = startedAt + config.timeoutMs
        var seenNonResultScreen = false
        var finishCandidate: ScoreResult? = null
        var finishCandidateAt = 0L
        var pairingNotified = false
        var consecutiveErrors = 0

        fun stillCurrent() = watchRunning.get() && generation == watchGeneration

        try {
            while (stillCurrent() && System.currentTimeMillis() < deadline) {
                val loopStart = System.currentTimeMillis()
                try {
                    val useShizuku = config.captureSource == ScreenshotCapture.SOURCE_SHIZUKU ||
                        (config.captureSource == ScreenshotCapture.SOURCE_AUTO &&
                            ShizukuBridge.get(this).let { it.isRunning() && it.permissionGranted() })
                    val state = if (useShizuku) AdbBridge.State.READY else adb.connect(6_000)
                    if (state == AdbBridge.State.NEEDS_PAIRING) {
                        if (!pairingNotified) {
                            pairingNotified = true
                            if (config.notifyOnResult) {
                                notify.notifySimple(
                                    config.string("pairingNeededTitle", "需要重新配對無線偵錯"),
                                    config.string(
                                        "pairingNeededBody",
                                        "自動偵測成績需要先完成無線偵錯配對，請回 MatchRoom 設定完成配對；本場先手動輸入成績。"
                                    )
                                )
                            }
                            AndroidBridge.emitEvent(
                                "scoreWatchError",
                                JSONObject().put("error", "needs_pairing").put("adb", adb.stateJson())
                            )
                        }
                        break
                    }
                    if (state != AdbBridge.State.READY) {
                        // Wireless debugging off / Wi-Fi changed: keep retrying
                        // until timeout; user may turn it back on.
                        sleepInterruptible(config.intervalMs, generation)
                        continue
                    }

                    val png = ScreenshotCapture.capture(this, config.captureSource)
                    val bitmap = BitmapFactory.decodeByteArray(png, 0, png.size)
                        ?: throw IllegalStateException("screenshot decode failed")
                    val result = try {
                        ocr.recognize(bitmap, config)
                    } finally {
                        bitmap.recycle()
                    }
                    consecutiveErrors = 0
                    val elapsed = System.currentTimeMillis() - startedAt
                    val freshEnough = seenNonResultScreen || elapsed >= config.minRaceMs

                    when (result.screen) {
                        ScoreScreen.SETTLEMENT -> {
                            if (freshEnough && result.rows.isNotEmpty()) {
                                deliver(result, config)
                                return
                            }
                        }
                        ScoreScreen.FINISH -> {
                            if (freshEnough && result.hasSelfResult) {
                                if (finishCandidate == null) {
                                    finishCandidate = result
                                    finishCandidateAt = System.currentTimeMillis()
                                }
                                // Prefer the settlement table (all rows incl.
                                // DNF); deliver the finish result if it does
                                // not appear within the wait window.
                                if (System.currentTimeMillis() - finishCandidateAt >= config.preferSettlementWaitMs) {
                                    deliver(finishCandidate!!, config)
                                    return
                                }
                            }
                        }
                        ScoreScreen.UNKNOWN -> {
                            seenNonResultScreen = true
                            val candidate = finishCandidate
                            if (candidate != null &&
                                System.currentTimeMillis() - finishCandidateAt >= 3_000
                            ) {
                                // Left the finish screen without a settlement
                                // table (e.g. user tapped return): use it.
                                deliver(candidate, config)
                                return
                            }
                        }
                    }
                } catch (e: Exception) {
                    consecutiveErrors++
                    if (consecutiveErrors == 5) {
                        AndroidBridge.emitEvent(
                            "scoreWatchError",
                            JSONObject()
                                .put("error", e.message ?: e.javaClass.simpleName)
                                .put("adb", adb.stateJson())
                        )
                    }
                    if (consecutiveErrors >= 20) break
                }
                val spent = System.currentTimeMillis() - loopStart
                sleepInterruptible((config.intervalMs - spent).coerceAtLeast(400), generation)
            }

            if (stillCurrent()) {
                val candidate = finishCandidate
                if (candidate != null) {
                    deliver(candidate, config)
                } else {
                    if (config.notifyOnResult) {
                        notify.notifySimple(
                            config.string("watchTimeoutTitle", "未偵測到成績"),
                            config.string("watchTimeoutBody", "自動偵測逾時，請回 MatchRoom 手動輸入成績。")
                        )
                    }
                    AndroidBridge.emitEvent(
                        "scoreWatchTimeout",
                        JSONObject().put("adb", adb.stateJson())
                    )
                }
            }
        } finally {
            if (generation == watchGeneration) {
                watchRunning.set(false)
                if (sessionKeepAlive) refreshNotification()
                else {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }
            }
        }
    }

    private fun deliver(result: ScoreResult, config: ScoreWatchConfig) {
        val json = result.toJson()
        storePendingResult(this, json.toString())
        val self = result.self
        val timeLabel = when {
            self == null -> "請確認自己的成績"
            self.dnf -> "未完成（DNF）"
            self.timeText != null -> self.timeText
            else -> "請確認自己的成績"
        }
        val rankLabel = self?.rank?.let { "第 $it 名，" } ?: ""
        if (config.notifyOnResult) {
            NotifyBridge.get(this).notifyScoreDetected(
                config.string("scoreDetectedTitle", "偵測到成績"),
                config.string("scoreDetectedBody", "{rank}{time}，點通知回 MatchRoom 確認後送出")
                    .replace("{rank}", rankLabel).replace("{time}", timeLabel),
                config.string("scoreDetectedSpeak", "偵測到成績，{rank}{time}，請回 MatchRoom 確認")
                    .replace("{rank}", rankLabel).replace("{time}", timeLabel),
                config.ttsEnabled
            )
        }
        AndroidBridge.emitEvent("scoreResult", json)
    }

    private fun sleepInterruptible(ms: Long, generation: Int) {
        var remaining = ms
        while (remaining > 0 && watchRunning.get() && generation == watchGeneration) {
            val chunk = minOf(remaining, 250L)
            try {
                Thread.sleep(chunk)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return
            }
            remaining -= chunk
        }
    }

    companion object {
        const val ACTION_START_SESSION = "com.matchroom.app.START_SESSION"
        const val ACTION_START_WATCH = "com.matchroom.app.START_WATCH"
        const val ACTION_STOP_WATCH = "com.matchroom.app.STOP_WATCH"
        const val ACTION_STOP_SESSION = "com.matchroom.app.STOP_SESSION"
        const val ACTION_STOP_ALL = "com.matchroom.app.STOP_ALL"
        const val EXTRA_CONFIG_JSON = "config_json"

        private const val PREFS = "matchroom_native"
        private const val KEY_PENDING_RESULT = "pending_score_result"

        fun startSession(context: Context) = start(context, ACTION_START_SESSION, null)
        fun startWatch(context: Context, configJson: String) =
            start(context, ACTION_START_WATCH, configJson)

        fun stopWatch(context: Context) {
            context.startService(Intent(context, MatchForegroundService::class.java).setAction(ACTION_STOP_WATCH))
        }

        fun stopSession(context: Context) {
            context.startService(Intent(context, MatchForegroundService::class.java).setAction(ACTION_STOP_SESSION))
        }

        private fun start(context: Context, action: String, configJson: String?) {
            val intent = Intent(context, MatchForegroundService::class.java).setAction(action)
            if (configJson != null) intent.putExtra(EXTRA_CONFIG_JSON, configJson)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
        }

        fun storePendingResult(context: Context, json: String) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().putString(KEY_PENDING_RESULT, json).apply()
        }

        fun peekPendingResult(context: Context): String? =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_PENDING_RESULT, null)

        fun clearPendingResult(context: Context) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().remove(KEY_PENDING_RESULT).apply()
        }
    }
}
