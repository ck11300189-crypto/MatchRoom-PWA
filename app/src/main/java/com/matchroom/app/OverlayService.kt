package com.matchroom.app

import android.app.*
import android.content.*
import android.graphics.*
import android.os.*
import android.view.*
import android.widget.TextView
import kotlin.math.max

/** 小條狀浮窗：比分/幀數/溫度/RAM/瓦數/講話者。背景幾乎全透明只留文字，
 *  可拖移、拖右下角等比縮放（文字一併縮放），記住大小位置與透明度。 */
class OverlayService : Service() {
    companion object {
        @Volatile var scoreLine: String = ""
        @Volatile var speakingLine: String = ""
        @Volatile var alphaPct: Int = 15
    }
    private lateinit var wm: WindowManager
    private var view: TextView? = null
    private var params: WindowManager.LayoutParams? = null
    private val handler = Handler(Looper.getMainLooper())
    private var frames = 0; private var fps = 0; private var lastFpsAt = SystemClock.elapsedRealtime()
    private val frameCb = object : Choreographer.FrameCallback {
        override fun doFrame(t: Long) {
            frames++
            val now = SystemClock.elapsedRealtime()
            if (now - lastFpsAt >= 1000) { fps = frames; frames = 0; lastFpsAt = now }
            Choreographer.getInstance().postFrameCallback(this)
        }
    }
    private val tick = object : Runnable {
        override fun run() { updateText(); handler.postDelayed(this, 1000) }
    }
    override fun onBind(intent: Intent?) = null
    override fun onCreate() {
        super.onCreate()
        wm = getSystemService(WINDOW_SERVICE) as WindowManager
        val prefs = getSharedPreferences("overlay", MODE_PRIVATE)
        val tv = TextView(this).apply {
            setTextColor(Color.WHITE)
            setShadowLayer(4f, 1f, 1f, Color.BLACK)
            typeface = Typeface.MONOSPACE
            setPadding(16, 10, 16, 10)
        }
        view = tv
        val w = prefs.getInt("w", 520); val h = prefs.getInt("h", 150)
        params = WindowManager.LayoutParams(w, h,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            x = prefs.getInt("x", 24); y = prefs.getInt("y", 120)
        }
        applyScale()
        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0; var startW = 0; var startH = 0; var resizing = false
        tv.setOnTouchListener { v, e ->
            val p = params ?: return@setOnTouchListener false
            when (e.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY; startX = p.x; startY = p.y; startW = p.width; startH = p.height
                    resizing = e.x > v.width - 70 && e.y > v.height - 70
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (resizing) {
                        p.width = max(260, startW + (e.rawX - downX).toInt())
                        p.height = max(90, startH + (e.rawY - downY).toInt())
                        applyScale()
                    } else { p.x = startX + (e.rawX - downX).toInt(); p.y = startY + (e.rawY - downY).toInt() }
                    try { wm.updateViewLayout(tv, p) } catch (_: Exception) {}
                    true
                }
                MotionEvent.ACTION_UP -> {
                    prefs.edit().putInt("x", p.x).putInt("y", p.y).putInt("w", p.width).putInt("h", p.height).apply()
                    true
                }
                else -> false
            }
        }
        try { wm.addView(tv, params) } catch (_: Exception) { stopSelf(); return }
        Choreographer.getInstance().postFrameCallback(frameCb)
        handler.post(tick)
    }
    private fun applyScale() {
        val p = params ?: return; val tv = view ?: return
        val scale = p.width / 520f
        tv.textSize = 13f * scale
        val a = (alphaPct.coerceIn(0, 80) * 255 / 100)
        tv.setBackgroundColor(Color.argb(a, 10, 14, 24))
    }
    private fun updateText() {
        val tv = view ?: return
        applyScale()
        val bm = getSystemService(BATTERY_SERVICE) as BatteryManager
        val sticky = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val temp = (sticky?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0) ?: 0) / 10f
        val volt = (sticky?.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0) ?: 0) / 1000f
        val curUa = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW)
        val watts = if (curUa != Int.MIN_VALUE && volt > 0) kotlin.math.abs(curUa) / 1e6f * volt else 0f
        val am = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        val mi = ActivityManager.MemoryInfo(); am.getMemoryInfo(mi)
        val ramPct = if (mi.totalMem > 0) (100 - mi.availMem * 100 / mi.totalMem) else 0
        tv.text = listOf(
            scoreLine.ifEmpty { "MatchRoom" },
            "%dfps  %.1f°C  RAM %d%%  %.1fW".format(fps, temp, ramPct, watts),
            speakingLine.ifEmpty { "🎤 —" }
        ).joinToString("\n")
    }
    override fun onDestroy() {
        handler.removeCallbacks(tick)
        Choreographer.getInstance().removeFrameCallback(frameCb)
        view?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        super.onDestroy()
    }
}
