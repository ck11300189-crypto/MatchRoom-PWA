package com.matchroom.app

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Notification
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.PermissionRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.view.View
import android.graphics.Color
import android.content.pm.PackageManager
import android.content.Intent
import android.net.Uri
import org.json.JSONObject

class MainActivity : Activity() {
    private val channelId = "matchroom_map_updates"
    private var webView: WebView? = null
    private var pendingAuthUri: String? = null
    private var androidBridge: AndroidBridge? = null
    // 麥克風權限申請中保留 WebView 的 PermissionRequest，
    // 等使用者在系統對話框決定後再 grant/deny，不用再按一次開麥。
    // requestCode 用 1003：1002 已被 AndroidBridge 的通知權限使用。
    private var pendingMicPermissionRequest: PermissionRequest? = null
    private val micPermissionRequestCode = 1003

    @Suppress("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.statusBarColor = Color.rgb(12, 17, 29)
        window.navigationBarColor = Color.rgb(12, 17, 29)
        createNotificationChannel()
        // 通知權限改由前端先說明用途後主動詢問（AndroidBridge.requestNotificationPermission），不在啟動時直接跳系統框。
        pendingAuthUri = intent?.dataString
        val web = WebView(this)
        webView = web
        web.setBackgroundColor(Color.rgb(12, 17, 29))
        web.settings.javaScriptEnabled = true
        web.settings.domStorageEnabled = true
        web.settings.allowFileAccess = true
        web.settings.allowContentAccess = true
        web.webViewClient = object : WebViewClient() {
            // 外部連結（更新下載、Drive 等）一律跳手機預設瀏覽器，
            // 不要在 WebView 內開（Drive 預覽頁的下載按鈕在 WebView 內點不動）。
            override fun shouldOverrideUrlLoading(view: WebView?, request: android.webkit.WebResourceRequest?): Boolean {
                val url = request?.url?.toString() ?: return false
                if (url.startsWith("http://") || url.startsWith("https://")) {
                    openExternal(url)
                    return true
                }
                return false
            }
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                dispatchPendingAuth()
            }
        }
        web.settings.mediaPlaybackRequiresUserGesture = false
        web.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(request: PermissionRequest) {
                // 麥克風（WebRTC 語音）：先確認 App 層 RECORD_AUDIO 權限。
                // 未授權時保留 request、跳系統權限對話框，
                // 結果回來（onRequestPermissionsResult）再 grant/deny，
                // getUserMedia 會直接接著成功/失敗，不用使用者再按一次。
                val wantsAudio = request.resources.contains(PermissionRequest.RESOURCE_AUDIO_CAPTURE)
                if (wantsAudio && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                    pendingMicPermissionRequest?.deny()
                    pendingMicPermissionRequest = request
                    requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), micPermissionRequestCode)
                } else {
                    request.grant(request.resources)
                }
            }

            override fun onPermissionRequestCanceled(request: PermissionRequest) {
                if (pendingMicPermissionRequest === request) {
                    pendingMicPermissionRequest = null
                }
            }
        }
        web.addJavascriptInterface(MapNotificationBridge(), "AndroidNotifications")
        web.addJavascriptInterface(AndroidAuthBridge(), "AndroidAuth")
        val bridge = AndroidBridge(this, web)
        androidBridge = bridge
        web.addJavascriptInterface(bridge, "AndroidBridge")
        web.loadUrl("file:///android_asset/index.html")
        setContentView(web)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != micPermissionRequestCode) return
        val request = pendingMicPermissionRequest ?: return
        pendingMicPermissionRequest = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            request.grant(request.resources)
        } else {
            request.deny()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        pendingAuthUri = intent?.dataString
        dispatchPendingAuth()
    }

    private fun dispatchPendingAuth() {
        val uri = pendingAuthUri ?: return
        val web = webView ?: return
        pendingAuthUri = null
        web.post {
            web.evaluateJavascript("window.MRAuth && window.MRAuth.handleCallback(${JSONObject.quote(uri)})", null)
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            val channel = NotificationChannel(channelId, "MatchRoom 選圖通知", NotificationManager.IMPORTANCE_HIGH)
            channel.description = "房間選圖完成時通知"
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    private fun openExternal(url: String) {
        runOnUiThread {
            try {
                val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                intent.addCategory(Intent.CATEGORY_BROWSABLE)
                startActivity(intent)
            } catch (_: Exception) { }
        }
    }

    override fun onResume() { super.onResume(); OverlayService.dragMode = true; OverlayService.onStyleChanged?.invoke() }
    override fun onPause() { OverlayService.dragMode = false; OverlayService.onStyleChanged?.invoke(); super.onPause() }

    inner class AndroidAuthBridge {
        @JavascriptInterface
        fun openUrl(url: String) = openExternal(url)
        @JavascriptInterface
        fun consumePendingCallback(): String = ""
        @JavascriptInterface
        fun setOverlay(enabled: Boolean, alphaPct: Int, color: String,
                       scalePct: Int, linePct: Int, refreshMs: Int, dragMode: Boolean) {
            OverlayService.alphaPct = alphaPct; OverlayService.colorName = color
            OverlayService.scalePct = scalePct; OverlayService.linePct = linePct
            OverlayService.refreshMs = refreshMs // dragMode 由前台/背景決定，不用設定開關
            OverlayService.onStyleChanged?.invoke()
            runOnUiThread {
                if (enabled) {
                    if (!Settings.canDrawOverlays(this@MainActivity)) {
                        try { startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + packageName))) } catch (_: Exception) {}
                    } else startService(Intent(this@MainActivity, OverlayService::class.java))
                } else stopService(Intent(this@MainActivity, OverlayService::class.java))
            }
        }
        @JavascriptInterface
        fun setOverlayItems(json: String) {
            try {
                val o = org.json.JSONObject(json)
                OverlayService.showScore = o.optBoolean("score", true)
                OverlayService.showFps = o.optBoolean("fps", true)
                OverlayService.showTemp = o.optBoolean("temp", true)
                OverlayService.showRam = o.optBoolean("ram", true)
                OverlayService.showWatts = o.optBoolean("watts", true)
                OverlayService.showGpu = o.optBoolean("gpu", true)
                OverlayService.showSpeaking = o.optBoolean("speaking", true)
                OverlayService.onSpeakingChanged?.invoke()
            } catch (_: Exception) {}
        }
        @JavascriptInterface
        fun getOverlayDiag(): String {
            val adb = AdbBridge.get(this@MainActivity)
            val shizuku = ShizukuBridge.get(this@MainActivity)
            return "ADB 狀態 " + adb.lastState + "／已連線 " + adb.isConnected +
                "／配對過 " + adb.hasPairedBefore() +
                "；Shizuku 運行 " + shizuku.isRunning() + "／已授權 " + shizuku.permissionGranted() +
                "；" + OverlayService.fpsDiag
        }
        @JavascriptInterface
        fun updateOverlay(score: String, speaking: String) {
            OverlayService.scoreLine = score; OverlayService.speakingLine = speaking; OverlayService.onSpeakingChanged?.invoke()
        }
        @JavascriptInterface
        fun shareText(text: String) {
            runOnUiThread {
                try {
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_TEXT, text)
                    }
                    startActivity(Intent.createChooser(intent, "分享房間"))
                } catch (_: Exception) { }
            }
        }
    }

    inner class MapNotificationBridge {
        @JavascriptInterface
        fun notifyMapSelected(map: String, phase: String) {
            runOnUiThread {
                val manager = getSystemService(NotificationManager::class.java)
                val notification = if (Build.VERSION.SDK_INT >= 26) {
                    Notification.Builder(this@MainActivity, channelId)
                        .setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle("MatchRoom 選圖通知")
                        .setContentText("已選定地圖：$map")
                        .setAutoCancel(true).build()
                } else {
                    Notification.Builder(this@MainActivity)
                        .setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle("MatchRoom 選圖通知")
                        .setContentText("已選定地圖：$map")
                        .setAutoCancel(true).build()
                }
                manager.notify((map.hashCode() xor phase.hashCode()), notification)
            }
        }
    }

    override fun onDestroy() {
        pendingMicPermissionRequest?.deny()
        pendingMicPermissionRequest = null
        androidBridge?.destroy()
        super.onDestroy()
    }

    override fun onBackPressed() {
        val web = (window.decorView.findViewById<View>(android.R.id.content) as? android.view.ViewGroup)
        val w = web?.getChildAt(0) as? WebView
        if (w?.canGoBack() == true) w.goBack() else super.onBackPressed()
    }
}
