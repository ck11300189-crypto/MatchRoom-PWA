package com.matchroom.app

import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.IBinder
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Foreground service that keeps MatchRoom alive while the game is in front:
 *  - session mode: process stays up so WebView realtime events can still
 *    trigger next-race notifications / TTS;
 *  - watch mode: polls screencap + OCR until a finish/settlement screen is
 *    recognised, then (when auto-submit is configured) POSTs the own result
 *    to Supabase directly from the background; otherwise, or on any submit
 *    failure, stores the result for JS confirmation and notifies.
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
    @Volatile private var currentWatchKey = ""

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
                    watchConfig.string(
                        "watchBody",
                        if (watchConfig.canAutoSubmit) "比賽結束後會自動辨識成績並自動填入"
                        else "比賽結束後會自動辨識成績並通知你確認"
                    )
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
        currentWatchKey = ""
        watchRunning.set(false)
        if (!sessionKeepAlive) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else {
            refreshNotification()
        }
    }

    private fun startWatchLoop() {
        val key = watchConfig.watchKey
        // JS re-arms every 30s as a heartbeat. Same key + loop alive =
        // ignore, so the cheap-phase timing is not reset; loop dead or a
        // new round = start fresh. This is what lets a died loop recover
        // within the same round instead of never detecting again.
        if (watchRunning.get() && key.isNotEmpty() && key == currentWatchKey) return
        currentWatchKey = key
        val generation = ++watchGeneration
        watchRunning.set(true)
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
        // User rule (2026-12-26): low polling frequency during the race,
        // high frequency once settlement starts — crossing the finish
        // line (FINISH screen) already counts as settlement starting.
        // Also set when the settlement table appears before the self row
        // is recognised, so that wait polls fast too.
        var settlementPhase = false
        var pairingNotified = false
        var connectFailNotified = false
        var firstConnectFailAt = 0L
        var lastSignature: ByteArray? = null
        var lastOcrAt = 0L
        // Two-phase detection (heat): cheap phase reads the personal-best
        // time top-right + watches for race start; settlement OCR only
        // starts 30s before the estimated finish (best time), or 50s
        // after start when there is no record (best = 0). If the best
        // time cannot be read, fall back to conservative polling.
        var bestMs: Long? = null
        val bestSightings = mutableMapOf<Long, Int>()
        var raceStartAt = 0L
        var activeAt = Long.MAX_VALUE
        var bestPhaseFallback = false
        var lastInGameAt = startedAt
        var missedAlerted = false
        var lastForegroundCheckAt = 0L
        var consecutiveErrors = 0
        var sawGameForeground = false
        var captureCount = 0
        var ocrCount = 0
        var lastScreenName = "none"
        var lastDiagError = ""
        fun logDiag(phase: String) {
            storeDetectDiag(this, JSONObject()
                .put("updatedAt", System.currentTimeMillis())
                .put("phase", phase)
                .put("bestMs", bestMs ?: -1L)
                .put("raceStartOffsetMs", if (raceStartAt > 0) raceStartAt - startedAt else -1L)
                .put("activeOffsetMs", if (activeAt != Long.MAX_VALUE) activeAt - startedAt else -1L)
                .put("fallback", bestPhaseFallback)
                .put("captures", captureCount)
                .put("ocrCalls", ocrCount)
                .put("lastScreen", lastScreenName)
                .put("settlementPhase", settlementPhase)
                .put("sawGame", sawGameForeground)
                .put("error", lastDiagError))
        }
        logDiag("started")

        fun stillCurrent() = watchRunning.get() && generation == watchGeneration

        try {
            while (stillCurrent() && System.currentTimeMillis() < deadline) {
                val loopStart = System.currentTimeMillis()
                try {
                    // Power/heat: if the game has not been in the
                    // foreground for 5 minutes, stop detecting entirely.
                    // Checked at most every 30s via the same ADB/Shizuku
                    // route (dumpsys). Unknown package = no evidence, do
                    // not stop on that alone. Re-entering a race restarts
                    // the watch from JS.
                    if (loopStart - lastForegroundCheckAt >= 30_000) {
                        lastForegroundCheckAt = loopStart
                        val fg = ScreenshotCapture.foregroundPackage(this, config.captureSource)
                        if (fg in ScreenshotCapture.GAME_PACKAGES) {
                            sawGameForeground = true
                            lastInGameAt = loopStart
                        } else if (fg.isNotEmpty() && loopStart - lastInGameAt >= 300_000) {
                            val msg = "已 5 分鐘不在極速領域，自動偵測已暫停省電；回到遊戲開賽會自動再啟動。"
                            if (config.notifyOnResult) {
                                notify.notifySimple("自動偵測已暫停", msg)
                            }
                            AndroidBridge.emitEvent(
                                "detectStopped",
                                JSONObject().put("reason", "not_in_game").put("message", msg)
                            )
                            return
                        }
                    }
                    val shizuku = ShizukuBridge.get(this)
                    val shizukuReady = shizuku.isRunning() && shizuku.permissionGranted()
                    val useShizuku = config.captureSource == ScreenshotCapture.SOURCE_SHIZUKU ||
                        (config.captureSource == ScreenshotCapture.SOURCE_AUTO && shizukuReady)
                    if (useShizuku && !shizukuReady) {
                        // Chosen route is Shizuku but it is not running /
                        // not authorised (common after reboot): say so once
                        // instead of failing captures silently.
                        if (!connectFailNotified) {
                            connectFailNotified = true
                            val msg = if (!shizuku.isRunning())
                                "Shizuku 未啟動，自動偵測無法截圖，本場先手動輸入成績。"
                            else "Shizuku 未授權，自動偵測無法截圖，請回 MatchRoom 設定授權；本場先手動輸入成績。"
                            if (config.notifyOnResult) {
                                notify.notifySimple("自動偵測未就緒", msg)
                            }
                            AndroidBridge.emitEvent(
                                "scoreWatchError",
                                JSONObject().put("error", msg)
                            )
                        }
                        // Do NOT break: user often starts Shizuku and
                        // grants permission after the watch already began
                        // (filming test 2026-12-24: authorised mid-flow,
                        // old loop had exited and never restarted, so the
                        // race was never detected). Keep polling readiness
                        // until the watch deadline.
                        logDiag("waiting_shizuku")
                        sleepInterruptible(config.intervalMs, generation)
                        continue
                    }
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
                        // Same as Shizuku: pairing may complete mid-race.
                        logDiag("waiting_pairing")
                        sleepInterruptible(config.intervalMs, generation)
                        continue
                    }
                    if (state != AdbBridge.State.READY) {
                        // Wireless debugging off / Wi-Fi changed / mDNS not
                        // found after an app restart: keep retrying (user
                        // may turn it back on), but tell the user once it
                        // has been failing for a while instead of staying
                        // silent for the whole race.
                        if (firstConnectFailAt == 0L) firstConnectFailAt = System.currentTimeMillis()
                        if (!connectFailNotified &&
                            System.currentTimeMillis() - firstConnectFailAt >= 30_000) {
                            connectFailNotified = true
                            val msg = "自動偵測連不上無線偵錯（${adb.lastError ?: state.name}），" +
                                "請確認無線偵錯與 Wi-Fi 已開啟；本場可能需手動輸入成績。"
                            if (config.notifyOnResult) {
                                notify.notifySimple("自動偵測未就緒", msg)
                            }
                            AndroidBridge.emitEvent(
                                "scoreWatchError",
                                JSONObject().put("error", msg).put("adb", adb.stateJson())
                            )
                        }
                        sleepInterruptible(config.intervalMs, generation)
                        continue
                    }
                    firstConnectFailAt = 0L

                    val png = ScreenshotCapture.capture(this, config.captureSource)
                    captureCount++
                    val bitmap = BitmapFactory.decodeByteArray(png, 0, png.size)
                        ?: throw IllegalStateException("screenshot decode failed")
                    // Heat control: full-screen OCR every poll for the whole
                    // race made the phone hot. Racing screens move a lot;
                    // finish/settlement screens are near-static. Compare a
                    // tiny grayscale signature with the previous capture and
                    // skip OCR while the scene is clearly still moving
                    // (forced OCR at least every 24s as a safety net, and
                    // always once a finish candidate exists).
                    val signature = screenSignature(bitmap)
                    val motion = lastSignature?.let { signatureDiff(it, signature) } ?: 0.0
                    lastSignature = signature
                    val nowMs = System.currentTimeMillis()
                    // Missed detection must not end silently: past the
                    // estimated finish +60s with no result, sound + notify
                    // once and keep polling until the watch timeout.
                    val bestKnown = bestMs
                    if (!missedAlerted && sawGameForeground && raceStartAt > 0 && bestKnown != null &&
                        bestKnown > 0 && nowMs > raceStartAt + bestKnown + 60_000) {
                        missedAlerted = true
                        if (config.notifyOnResult) {
                            notify.notifySimple(
                                "未偵測到成績",
                                "自動偵測還沒抓到成績，請回 MatchRoom 手動輸入。"
                            )
                            if (config.ttsEnabled) {
                                notify.speak("未偵測到成績，請手動輸入")
                            }
                        }
                        AndroidBridge.emitEvent(
                            "scoreWatchError",
                            JSONObject().put("error", "missed_detection")
                        )
                    }
                    if (!bestPhaseFallback && finishCandidate == null && nowMs < activeAt) {
                        if (raceStartAt == 0L && motion > MOTION_SKIP_THRESHOLD) {
                            raceStartAt = nowMs
                        }
                        if (bestMs == null) {
                            val read = ocr.recognizeBestTimeMs(bitmap)
                            if (read != null) {
                                val seen = (bestSightings[read] ?: 0) + 1
                                bestSightings[read] = seen
                                // Same value twice = static best time, not
                                // the running timer (which keeps changing).
                                if (seen >= 2) bestMs = read
                            }
                        }
                        val best = bestMs
                        if (raceStartAt > 0 && best != null) {
                            // Reliability first (1.4.8): start settlement OCR
                            // 45s before estimated finish, and NEVER let the
                            // cheap-phase gate run past start+150s. A misread
                            // best time (static HUD element read as a large
                            // plausible time) previously pushed activeAt
                            // minutes past the real finish and the result
                            // was never OCR'd at all.
                            val rawActive = raceStartAt +
                                if (best > 0) (best - 45_000).coerceAtLeast(15_000)
                                else 40_000
                            activeAt = minOf(rawActive, startedAt + 150_000)
                        }
                        if ((nowMs - startedAt >= 90_000 && (bestMs == null || raceStartAt == 0L)) ||
                            nowMs - startedAt >= 150_000) {
                            // Best/start never read, or gate cap reached:
                            // conservative full polling from here.
                            bestPhaseFallback = true
                        } else if (nowMs < activeAt) {
                            logDiag("cheap")
                            bitmap.recycle()
                            seenNonResultScreen = true
                            val spentWait = System.currentTimeMillis() - loopStart
                            sleepInterruptible(
                                ((config.slowIntervalMs ?: config.intervalMs) - spentWait)
                                    .coerceAtLeast(400), generation
                            )
                            continue
                        }
                    }
                    // Reliability first (1.4.8): no motion-skip in the
                    // active phase. Finish/settlement screens have
                    // animations and moving backgrounds, so the old
                    // thumbnail-motion gate skipped OCR for up to 24s
                    // stretches and could miss the whole settlement
                    // window. Downscaled crop OCR every poll is cheap
                    // enough; heat is controlled by the cheap phase.
                    lastOcrAt = nowMs
                    ocrCount++
                    // OCR on a downscaled copy: relative coordinates are
                    // unaffected, ML Kit cost drops a lot vs 2780px wide.
                    val ocrBitmap = downscaleForOcr(bitmap)
                    val result = try {
                        ocr.recognize(ocrBitmap, config)
                    } finally {
                        if (ocrBitmap !== bitmap) ocrBitmap.recycle()
                        bitmap.recycle()
                    }
                    consecutiveErrors = 0
                    lastScreenName = result.screen.name
                    logDiag("active")
                    val elapsed = System.currentTimeMillis() - startedAt
                    val freshEnough = seenNonResultScreen || elapsed >= config.minRaceMs

                    when (result.screen) {
                        ScoreScreen.SETTLEMENT -> {
                            // Settlement table is up: switch to fast polling
                            // even if the self row is not recognised yet.
                            if (freshEnough) settlementPhase = true
                            // Only own score matters: keep polling until the
                            // self row (nickname match) is recognised.
                            if (freshEnough && result.hasSelfResult) {
                                deliver(result, config)
                                return
                            }
                        }
                        ScoreScreen.FINISH -> {
                            // Crossed the finish line = settlement has
                            // started: fast polling from here, even before
                            // the self result is confirmed.
                            if (freshEnough) settlementPhase = true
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
                    lastDiagError = e.message ?: e.javaClass.simpleName
                    logDiag("error")
                    if (consecutiveErrors == 5) {
                        AndroidBridge.emitEvent(
                            "scoreWatchError",
                            JSONObject()
                                .put("error", e.message ?: e.javaClass.simpleName)
                                .put("adb", adb.stateJson())
                        )
                    }
                    if (consecutiveErrors >= 20) {
                        // Tell JS the loop died so its heartbeat re-arms
                        // instead of assuming detection is still running.
                        AndroidBridge.emitEvent(
                            "scoreWatchTimeout",
                            JSONObject().put("error", lastDiagError)
                        )
                        break
                    }
                }
                // Screenshot + OCR time counts toward the interval, so the
                // effective period stays ~intervalMs instead of intervalMs
                // plus capture time. Frequency rule: low while racing
                // (cheap phase slowIntervalMs, active phase intervalMs),
                // high once settlement starts — FINISH (crossed the line)
                // or SETTLEMENT screen seen — at fastIntervalMs.
                val effectiveIntervalMs = when {
                    finishCandidate != null || settlementPhase ->
                        config.fastIntervalMs ?: 1_200
                    else -> config.intervalMs
                }
                val spent = System.currentTimeMillis() - loopStart
                sleepInterruptible((effectiveIntervalMs - spent).coerceAtLeast(400), generation)
            }

            if (stillCurrent()) {
                val candidate = finishCandidate
                if (candidate != null) {
                    deliver(candidate, config)
                } else {
                    logDiag("timeout")
                    // Only shout "未偵測到成績" when a race really ran:
                    // auto-detect was on (watch only starts then), the game
                    // was seen in the foreground and a start was detected.
                    // Picking the last map without Shizuku/ADB ready, or
                    // never switching to the game, must stay silent.
                    if (sawGameForeground && raceStartAt > 0) OverlayService.showResult(this, false)
                    if (config.notifyOnResult && sawGameForeground && raceStartAt > 0) {
                        notify.notifySimple(
                            config.string("watchTimeoutTitle", "未偵測到成績"),
                            config.string("watchTimeoutBody", "自動偵測逾時，請回 MatchRoom 手動輸入成績。")
                        )
                        if (config.ttsEnabled) {
                            notify.speak("未偵測到成績，請手動輸入")
                        }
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

    /**
     * Runs on the watch-loop thread; deliver() is terminal (the loop returns
     * right after), so the bounded network call below only delays service
     * teardown, never polling.
     */
    private fun deliver(result: ScoreResult, config: ScoreWatchConfig) {
        val json = result.toJson()
        // Store first so the result survives process death during submit;
        // the stored copy is updated with autoSubmitted once known.
        storePendingResult(this, json.toString())
        val self = result.self
        val timeLabel = when {
            self == null -> "請確認自己的成績"
            self.dnf -> "未完成（DNF）"
            self.timeText != null -> self.timeText
            else -> "請確認自己的成績"
        }
        val rankLabel = self?.rank?.let { "第 $it 名，" } ?: ""
        fun fill(template: String, error: String = "") = template
            .replace("{rank}", rankLabel).replace("{time}", timeLabel)
            .replace("{error}", error)

        val submitTimeMs = when {
            self == null -> null
            self.dnf -> ScoreOcr.DNF_TIME_MS
            self.timeMs != null && self.timeMs > 0 -> self.timeMs
            else -> null
        }
        var autoSubmitError: String? = null
        if (config.canAutoSubmit && submitTimeMs != null) {
            autoSubmitError = tryAutoSubmit(config, submitTimeMs)
            if (autoSubmitError == null) {
                json.put("autoSubmitted", true)
                json.put("needsConfirmation", false)
                storePendingResult(this, json.toString())
                if (config.notifyOnResult) {
                    NotifyBridge.get(this).notifyScoreDetected(
                        config.string("autoSubmittedTitle", "已自動填入成績"),
                        fill(config.string(
                            "autoSubmittedBody",
                            "{rank}{time}，已自動填入，不用回 MatchRoom 確認"
                        )),
                        fill(config.string(
                            "autoSubmittedSpeak",
                            "已自動填入成績，{rank}{time}"
                        )),
                        config.ttsEnabled
                    )
                }
                OverlayService.showResult(this, true)
                AndroidBridge.emitEvent("scoreResult", json)
                return
            }
            // Fall through to the confirmation flow, with the reason shown.
            OverlayService.showResult(this, false)
            json.put("autoSubmitted", false)
            json.put("autoSubmitError", autoSubmitError)
            storePendingResult(this, json.toString())
        }

        if (config.notifyOnResult) {
            val error = autoSubmitError
            NotifyBridge.get(this).notifyScoreDetected(
                config.string("scoreDetectedTitle", "偵測到成績"),
                if (error != null) fill(
                    config.string(
                        "autoSubmitFailedBody",
                        "{rank}{time}，自動送出失敗（{error}），點通知回 MatchRoom 確認後送出"
                    ), error
                ) else fill(
                    config.string("scoreDetectedBody", "{rank}{time}，點通知回 MatchRoom 確認後送出")
                ),
                if (error != null) fill(
                    config.string(
                        "autoSubmitFailedSpeak",
                        "偵測到成績，{rank}{time}，自動送出失敗，請回 MatchRoom 確認"
                    ), error
                ) else fill(
                    config.string("scoreDetectedSpeak", "偵測到成績，{rank}{time}，請回 MatchRoom 確認")
                ),
                config.ttsEnabled
            )
        }
        AndroidBridge.emitEvent("scoreResult", json)
    }

    /**
     * POST submit_match_result with up to 2 retries (2s apart). Only
     * transient failures (network exception, HTTP 5xx) are retried; a 4xx
     * (bad token / room state) would fail identically, so fall back at once.
     * Returns null on success, otherwise a short error summary safe to show
     * in a notification (never contains the key or player token).
     */
    private fun tryAutoSubmit(config: ScoreWatchConfig, timeMs: Long): String? {
        val base = config.supabaseUrl!!.trim().trimEnd('/')
        if (!base.startsWith("https://", ignoreCase = true)) {
            return "supabaseUrl 不是 https"
        }
        val body = JSONObject()
            .put("p_code", config.roomCode)
            .put("p_token", config.playerToken)
            .put("p_time_ms", timeMs)
            .toString()
        var lastError = "未知錯誤"
        for (attempt in 0..AUTO_SUBMIT_MAX_RETRIES) {
            if (attempt > 0) {
                try {
                    Thread.sleep(AUTO_SUBMIT_RETRY_DELAY_MS)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return lastError
                }
            }
            try {
                val (status, summary) = postSubmitResult(base, config.supabaseKey!!, body)
                if (status in 200..299) return null
                lastError = summary
                if (status < 500) return lastError
            } catch (e: Exception) {
                lastError = "${e.javaClass.simpleName}: ${e.message ?: ""}".trim().take(80)
            }
        }
        return lastError
    }

    /** Returns (HTTP status, error summary); summary is "" on 2xx. */
    private fun postSubmitResult(base: String, key: String, body: String): Pair<Int, String> {
        val conn = URL("$base/rest/v1/rpc/submit_match_result")
            .openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.connectTimeout = 10_000
            conn.readTimeout = 10_000
            conn.doOutput = true
            conn.setRequestProperty("apikey", key)
            conn.setRequestProperty("Authorization", "Bearer $key")
            conn.setRequestProperty("Content-Type", "application/json")
            conn.setRequestProperty("Accept", "application/json")
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            val status = conn.responseCode
            val stream = if (status in 200..299) conn.inputStream else conn.errorStream
            val responseText = try {
                stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
            } catch (_: IOException) {
                ""
            }
            if (status in 200..299) return status to ""
            // PostgREST errors are JSON with a "message" field; surface it
            // (truncated) so the fallback notification says why it failed.
            val message = try {
                JSONObject(responseText).optString("message")
            } catch (_: Exception) {
                ""
            }
            val summary = if (message.isNotBlank()) "HTTP $status：${message.take(60)}"
            else "HTTP $status"
            return status to summary
        } finally {
            conn.disconnect()
        }
    }

    /** 64x36 grayscale thumbnail signature for cheap motion detection. */
    private fun screenSignature(bitmap: Bitmap): ByteArray {
        val thumb = Bitmap.createScaledBitmap(bitmap, 64, 36, true)
        try {
            val pixels = IntArray(64 * 36)
            thumb.getPixels(pixels, 0, 64, 0, 0, 64, 36)
            return ByteArray(pixels.size) { i ->
                val c = pixels[i]
                val gray = (android.graphics.Color.red(c) * 3 +
                    android.graphics.Color.green(c) * 6 +
                    android.graphics.Color.blue(c)) / 10
                gray.toByte()
            }
        } finally {
            if (thumb !== bitmap) thumb.recycle()
        }
    }

    /** Mean absolute per-pixel difference, 0..255. */
    private fun signatureDiff(a: ByteArray, b: ByteArray): Double {
        if (a.size != b.size || a.isEmpty()) return 255.0
        var sum = 0L
        for (i in a.indices) {
            sum += kotlin.math.abs((a[i].toInt() and 0xFF) - (b[i].toInt() and 0xFF))
        }
        return sum.toDouble() / a.size
    }

    private fun downscaleForOcr(bitmap: Bitmap): Bitmap {
        if (bitmap.width <= OCR_MAX_WIDTH) return bitmap
        val scale = OCR_MAX_WIDTH.toFloat() / bitmap.width
        return Bitmap.createScaledBitmap(
            bitmap, OCR_MAX_WIDTH, (bitmap.height * scale).toInt().coerceAtLeast(1), true
        )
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
        const val ACTION_START_SESSION = "com.matchroom.app.test.START_SESSION"
        const val ACTION_START_WATCH = "com.matchroom.app.test.START_WATCH"
        const val ACTION_STOP_WATCH = "com.matchroom.app.test.STOP_WATCH"
        const val ACTION_STOP_SESSION = "com.matchroom.app.test.STOP_SESSION"
        const val ACTION_STOP_ALL = "com.matchroom.app.test.STOP_ALL"
        const val EXTRA_CONFIG_JSON = "config_json"

        private const val PREFS = "matchroom_native"
        private const val KEY_PENDING_RESULT = "pending_score_result"

        /** Mean thumbnail diff above this = scene still moving, skip OCR. */
        private const val MOTION_SKIP_THRESHOLD = 6.0
        private const val OCR_MAX_WIDTH = 1920
        private const val AUTO_SUBMIT_MAX_RETRIES = 2
        private const val AUTO_SUBMIT_RETRY_DELAY_MS = 2_000L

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

        private const val KEY_DETECT_DIAG = "detect_diag"

        fun storeDetectDiag(context: Context, json: JSONObject) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().putString(KEY_DETECT_DIAG, json.toString()).apply()
        }

        fun peekDetectDiag(context: Context): String? =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_DETECT_DIAG, null)

        fun clearPendingResult(context: Context) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().remove(KEY_PENDING_RESULT).apply()
        }
    }
}
