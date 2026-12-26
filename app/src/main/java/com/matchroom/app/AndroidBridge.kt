package com.matchroom.app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.os.Build
import android.provider.Settings
import android.webkit.JavascriptInterface
import android.webkit.WebView
import org.json.JSONObject
import java.lang.ref.WeakReference
import java.util.concurrent.Executors

/**
 * JS bridge exposed as `window.AndroidBridge` (see docs/android-native-1.4.0.md
 * for the full API contract).
 *
 * Synchronous getters return JSON strings. Anything slow (pairing, connect,
 * one-shot capture) runs on a background executor and reports back through
 * `window.MRNative.onEvent(type, jsonString)`; score results are also stored
 * natively so JS can fetch them on resume via getPendingScoreResult().
 */
class AndroidBridge(activity: Activity, webView: WebView) {

    private val activityRef = WeakReference(activity)
    private val appContext = activity.applicationContext
    private val executor = Executors.newCachedThreadPool()
    private val adb get() = AdbBridge.get(appContext)
    private val shizuku get() = ShizukuBridge.get(appContext)
    private val notify get() = NotifyBridge.get(appContext)

    init {
        webViewRef = WeakReference(webView)
        notify.createChannels()
    }

    // ------------------------------------------------------------- capability

    @JavascriptInterface
    fun getCapabilities(): String = JSONObject().apply {
        put("platform", "android")
        put("sdkInt", Build.VERSION.SDK_INT)
        put("wirelessDebuggingSupported", adb.supported)
        put("notificationsEnabled", notify.notificationsEnabled())
        put("notificationPermissionGranted", notificationPermissionGranted())
        put("adb", adb.stateJson())
        put("shizuku", shizuku.stateJson())
        put("tts", notify.ttsStateJson())
    }.toString()

    @JavascriptInterface
    fun getAdbState(): String = adb.stateJson().toString()

    @JavascriptInterface
    fun getShizukuState(): String = shizuku.stateJson().toString()

    /**
     * Notification permission state for the settings UI. JS should explain
     * the purpose first, then call requestNotificationPermission(); if the
     * user declines, offer openAppNotificationSettings() as the re-enable
     * entry point (the system dialog may not be shown again).
     */
    @JavascriptInterface
    fun getNotificationPermissionState(): String = JSONObject().apply {
        put("sdkInt", Build.VERSION.SDK_INT)
        put("runtimePermissionRequired", Build.VERSION.SDK_INT >= 33)
        put("granted", notificationPermissionGranted())
        put("notificationsEnabled", notify.notificationsEnabled())
        put(
            "shouldShowRationale",
            if (Build.VERSION.SDK_INT >= 33) {
                activityRef.get()?.shouldShowRequestPermissionRationale(
                    Manifest.permission.POST_NOTIFICATIONS
                ) ?: false
            } else false
        )
    }.toString()

    private fun notificationPermissionGranted(): Boolean =
        Build.VERSION.SDK_INT < 33 ||
            appContext.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED

    @JavascriptInterface
    fun requestNotificationPermission() {
        val activity = activityRef.get() ?: return
        if (Build.VERSION.SDK_INT >= 33 && !notificationPermissionGranted()) {
            activity.runOnUiThread {
                activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1002)
            }
        }
    }

    @JavascriptInterface
    fun openAppNotificationSettings() {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, appContext.packageName)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try { appContext.startActivity(intent) } catch (_: Exception) { }
    }

    @JavascriptInterface
    fun openWirelessDebuggingSettings() {
        // No public intent targets the wireless-debugging page directly;
        // this opens Developer options (user taps 無線偵錯 there).
        try { appContext.startActivity(adb.developerOptionsIntent()) } catch (_: Exception) { }
    }

    // ------------------------------------------------------------------- ADB

    /** Async: emits adbPairResult. Keep the system pairing dialog open. */
    @JavascriptInterface
    fun pairWithCode(code: String) {
        executor.execute {
            val result = adb.pairWithCode(code)
            if (result.isSuccess) notify.cancelPairingNotification()
            emitEvent(
                "adbPairResult",
                JSONObject().apply {
                    put("ok", result.isSuccess)
                    put("error", result.exceptionOrNull()?.message ?: JSONObject.NULL)
                    put("adb", adb.stateJson())
                }
            )
        }
    }

    /** Async manual fallback: emits adbPairResult. */
    @JavascriptInterface
    fun pairManual(host: String, port: Int, code: String) {
        executor.execute {
            val result = adb.pairManual(host, port, code)
            emitEvent(
                "adbPairResult",
                JSONObject().apply {
                    put("ok", result.isSuccess)
                    put("error", result.exceptionOrNull()?.message ?: JSONObject.NULL)
                    put("adb", adb.stateJson())
                }
            )
        }
    }

    /**
     * Recommended pairing UX: posts a notification with a code input field,
     * so the user can type the code from the shade while the system pairing
     * dialog stays open. Emits adbPairResult when done.
     */
    @JavascriptInterface
    fun startPairingNotification() = notify.startPairingNotification()

    @JavascriptInterface
    fun cancelPairingNotification() = notify.cancelPairingNotification()

    /**
     * Async: emits adbConnectResult. [address] is the user-entered
     * "host:port" from settings (may be empty for mDNS auto-connect).
     * Previously the address typed in settings was saved by JS but never
     * passed here, so manual connect silently did an mDNS attempt instead.
     */
    @JavascriptInterface
    fun connectAdb(address: String) {
        executor.execute {
            val parts = address.trim().split(":")
            val port = parts.getOrNull(1)?.toIntOrNull() ?: -1
            val state = if (parts.size == 2 && port in 1..65535) {
                adb.connectManual(parts[0], port)
            } else {
                adb.connect(8_000)
            }
            emitEvent(
                "adbConnectResult",
                JSONObject().apply {
                    put("ok", state == AdbBridge.State.READY)
                    put("error", if (state == AdbBridge.State.READY) JSONObject.NULL
                        else adb.lastError ?: state.name)
                    put("adb", adb.stateJson())
                }
            )
        }
    }

    /**
     * Async: make sure the chosen capture route is usable again after an
     * app restart. ADB: reconnect with the stored pairing (mDNS, then the
     * saved manual address). Shizuku: only report running/permission state
     * (permission must be granted by the user in Shizuku's dialog).
     * Emits detectReadyResult {ok, method, adb, shizuku, error}.
     * JS calls this on app start (settings init), entering a room and at
     * race start whenever auto-detect is on, so a restart no longer leaves
     * detection silently dead while the toggle still shows on.
     */
    @JavascriptInterface
    fun ensureDetectReady(method: String) {
        executor.execute {
            val useShizuku = method == ScreenshotCapture.SOURCE_SHIZUKU ||
                (method == ScreenshotCapture.SOURCE_AUTO &&
                    shizuku.isRunning() && shizuku.permissionGranted())
            val ok: Boolean
            val error: String?
            if (useShizuku) {
                ok = shizuku.isRunning() && shizuku.permissionGranted()
                error = when {
                    ok -> null
                    !shizuku.isRunning() -> "Shizuku 未啟動，請先啟動 Shizuku（重開機後需重新啟動）"
                    else -> "Shizuku 未授權，請按「向 Shizuku 請求授權」"
                }
            } else {
                val state = adb.connect(8_000)
                ok = state == AdbBridge.State.READY
                error = if (ok) null else when {
                    // Auto route: neither ready. Name both fixes; on the
                    // beta (separate package) neither the production
                    // Shizuku grant nor its ADB pairing carries over.
                    method == ScreenshotCapture.SOURCE_AUTO && shizuku.isRunning() ->
                        "Shizuku 未授權給這個 App，請按「向 Shizuku 請求授權」；或完成無線偵錯配對"
                    state == AdbBridge.State.NEEDS_PAIRING -> "需要重新配對無線偵錯（設定 → 自動偵測），或啟動 Shizuku 並授權"
                    else -> adb.lastError ?: "ADB 連不上，請確認無線偵錯與 Wi-Fi 已開啟，或啟動 Shizuku 並授權"
                }
            }
            emitEvent(
                "detectReadyResult",
                JSONObject().apply {
                    put("ok", ok)
                    put("method", if (useShizuku) "shizuku" else "adb")
                    put("error", error ?: JSONObject.NULL)
                    put("adb", adb.stateJson())
                    put("shizuku", shizuku.stateJson())
                }
            )
        }
    }

    @JavascriptInterface
    fun disconnectAdb() {
        executor.execute { adb.disconnect() }
    }

    // ---------------------------------------------------------------- Shizuku

    /**
     * Async: shows Shizuku's own permission dialog, then emits
     * shizukuPermissionResult {granted, shizuku}.
     */
    @JavascriptInterface
    fun requestShizukuPermission() {
        shizuku.requestPermission { granted ->
            emitEvent(
                "shizukuPermissionResult",
                JSONObject().apply {
                    put("granted", granted)
                    put("shizuku", shizuku.stateJson())
                }
            )
        }
    }

    /** Open the Shizuku app (to start it / grant permission there). */
    @JavascriptInterface
    fun openShizukuApp(): Boolean = shizuku.openShizukuApp()

    // ------------------------------------------------------------ score watch

    /**
     * Start polling screencap+OCR in the foreground service.
     * configJson: see ScoreWatchConfig / docs. Call while MatchRoom is in
     * the foreground, before switching to the game.
     */
    @JavascriptInterface
    fun startScoreWatch(configJson: String) {
        MatchForegroundService.startWatch(appContext, configJson)
    }

    @JavascriptInterface
fun stopScoreWatch() = MatchForegroundService.stopWatch(appContext)

    @JavascriptInterface
    fun getDetectDiag(): String = MatchForegroundService.peekDetectDiag(appContext) ?: "{}"

    /** Keep the process alive during a match for notifications/TTS. */
    @JavascriptInterface
    fun startMatchSession() = MatchForegroundService.startSession(appContext)

    @JavascriptInterface
    fun stopMatchSession() = MatchForegroundService.stopSession(appContext)

    /** Stored score result JSON, or "" if none. Does not clear it. */
    @JavascriptInterface
    fun getPendingScoreResult(): String =
        MatchForegroundService.peekPendingResult(appContext) ?: ""

    @JavascriptInterface
    fun clearPendingScoreResult() = MatchForegroundService.clearPendingResult(appContext)

    /**
     * One-shot capture+recognise (test button / split-screen use).
     * Async: emits scoreResult or scoreWatchError. Note the screenshot is of
     * whatever is on screen, so from full-screen MatchRoom it captures
     * MatchRoom itself.
     */
    @JavascriptInterface
    fun captureAndRecognize(configJson: String) {
        executor.execute {
            try {
                val config = ScoreWatchConfig.fromJson(configJson)
                val png = ScreenshotCapture.capture(appContext, config.captureSource)
                val bitmap = BitmapFactory.decodeByteArray(png, 0, png.size)
                    ?: throw IllegalStateException("screenshot decode failed")
                val result = try {
                    ScoreOcr.get().recognize(bitmap, config)
                } finally {
                    bitmap.recycle()
                }
                if (result.screen != ScoreScreen.UNKNOWN) {
                    MatchForegroundService.storePendingResult(appContext, result.toJson().toString())
                }
                emitEvent("scoreResult", result.toJson())
            } catch (e: Exception) {
                emitEvent(
                    "scoreWatchError",
                    JSONObject()
                        .put("error", e.message ?: e.javaClass.simpleName)
                        .put("adb", adb.stateJson())
                )
            }
        }
    }

    // ------------------------------------------------------- notify / TTS

    /**
     * payloadJson: {title, body, speakText, ttsEnabled, notificationId?}
     * JS composes the text (next map + team scores + own score, app language).
     */
    @JavascriptInterface
    fun notifyNextRace(payloadJson: String) {
        val o = try { JSONObject(payloadJson) } catch (_: Exception) { return }
        notify.notifyNextRace(
            title = o.optString("title", "MatchRoom"),
            body = o.optString("body"),
            speakText = o.optString("speakText").takeIf { it.isNotBlank() },
            ttsEnabled = o.optBoolean("ttsEnabled", true),
            notificationId = o.optInt("notificationId", NotifyBridge.ID_NEXT_RACE)
        )
    }

    @JavascriptInterface
    fun speak(text: String, style: String) = notify.speak(text, style == "queen")
    @JavascriptInterface fun speak(text: String) = notify.speak(text)

    @JavascriptInterface
    fun stopSpeaking() = notify.stopSpeaking()

    /** Call from MainActivity.onDestroy(). */
    fun destroy() {
        executor.shutdownNow()
        // TTS is shared with the foreground service; only stop speech here.
        notify.stopSpeaking()
    }

    companion object {
        @Volatile private var webViewRef: WeakReference<WebView>? = null

        /** Deliver an event to JS if the WebView is alive. */
        fun emitEvent(type: String, payload: JSONObject) {
            val webView = webViewRef?.get() ?: return
            val js = "window.MRNative && window.MRNative.onEvent(" +
                "${JSONObject.quote(type)}, ${JSONObject.quote(payload.toString())})"
            webView.post { webView.evaluateJavascript(js, null) }
        }
    }
}
