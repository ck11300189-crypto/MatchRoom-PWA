package com.matchroom.app

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Notification
import android.os.Build
import android.os.Bundle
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
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                dispatchPendingAuth()
            }
        }
        web.settings.mediaPlaybackRequiresUserGesture = false
        web.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(request: PermissionRequest) {
                // 麥克風（WebRTC 語音）：先確認 App 層 RECORD_AUDIO 權限
                val wantsAudio = request.resources.contains(PermissionRequest.RESOURCE_AUDIO_CAPTURE)
                if (wantsAudio && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                    requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1002)
                    // 授權結果回來前先拒絕本次；使用者再長按開麥會重新請求
                    request.deny()
                } else {
                    request.grant(request.resources)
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

    inner class AndroidAuthBridge {
        @JavascriptInterface
        fun openUrl(url: String) {
            runOnUiThread {
                try { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                catch (_: Exception) { }
            }
        }
        @JavascriptInterface
        fun consumePendingCallback(): String = ""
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
        androidBridge?.destroy()
        super.onDestroy()
    }

    override fun onBackPressed() {
        val web = (window.decorView.findViewById<View>(android.R.id.content) as? android.view.ViewGroup)
        val w = web?.getChildAt(0) as? WebView
        if (w?.canGoBack() == true) w.goBack() else super.onBackPressed()
    }
}
