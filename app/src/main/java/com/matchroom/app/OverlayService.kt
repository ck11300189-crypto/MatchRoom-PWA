package com.matchroom.app

import android.app.*
import android.content.*
import android.graphics.*
import android.os.*
import android.view.*
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min

/** 浮窗：文字層完全穿透觸控（點得到後面的東西），只留兩個小把手：
 *  左上 ⠿ 拖移、右下 ⤡ 拖拉縮放（文字等比）。文字描邊、顏色可選、
 *  寬高 wrap 不切字。幀數需 ADB 連線（gfxinfo 遊戲總幀差），
 *  無連線顯示 --fps，不給假數字；溫度/瓦數/RAM 即時讀。 */
class OverlayService : Service() {
    companion object {
        @Volatile var scoreLine: String = ""
        @Volatile var speakingLine: String = ""
        @Volatile var onSpeakingChanged: (() -> Unit)? = null
        @Volatile var alphaPct: Int = 15
        @Volatile var colorName: String = "white"
        @Volatile var showScore = true
        @Volatile var showFps = true
        @Volatile var showTemp = true
        @Volatile var showRam = true
        @Volatile var showWatts = true
        @Volatile var showGpu = true
        @Volatile var showSpeaking = true
    }
    private lateinit var wm: WindowManager
    private var tv: OutlineTextView? = null
    private var moveHandle: TextView? = null
    private var sizeHandle: TextView? = null
    private var params: WindowManager.LayoutParams? = null
    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var gameFps: Int = -1
    @Volatile private var gpuPct: Int = -1
    @Volatile private var running = true
    private val tick = object : Runnable {
        override fun run() { updateText(); handler.postDelayed(this, 1000) }
    }

    class OutlineTextView(c: Context) : TextView(c) {
        var fillColor: Int = Color.WHITE
        override fun onDraw(canvas: Canvas) {
            val p = paint
            val orig = p.color
            p.style = Paint.Style.STROKE
            p.strokeWidth = textSize / 4.5f
            p.color = Color.argb(220, 0, 0, 0)
            super.onDraw(canvas)
            p.style = Paint.Style.FILL
            p.color = fillColor
            super.onDraw(canvas)
            p.color = orig
        }
    }

    override fun onBind(intent: Intent?) = null
    override fun onCreate() {
        super.onCreate()
        wm = getSystemService(WINDOW_SERVICE) as WindowManager
        val prefs = getSharedPreferences("overlay", MODE_PRIVATE)
        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()
        val text = OutlineTextView(this).apply {
            typeface = Typeface.MONOSPACE
            setPadding(dp(6), dp(3), dp(6), dp(3))
            maxLines = 3
            ellipsize = null
        }
        tv = text
        params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            x = prefs.getInt("x", dp(16)); y = prefs.getInt("y", dp(80))
        }
        applyStyle()
        try { wm.addView(text, params) } catch (_: Exception) { stopSelf(); return }

        fun handle(label: String): TextView = TextView(this).apply {
            this.text = label
            setTextColor(Color.WHITE)
            setShadowLayer(4f, 1f, 1f, Color.BLACK)
            textSize = 16f
            gravity = Gravity.CENTER
            setBackgroundColor(Color.argb(70, 10, 14, 24))
        }
        fun handleParams(): WindowManager.LayoutParams = WindowManager.LayoutParams(
            dp(40), dp(40),
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT).apply { gravity = Gravity.TOP or Gravity.START }

        val mh = handle("⠿"); moveHandle = mh
        val sh = handle("⤡"); sizeHandle = sh
        try { wm.addView(mh, handleParams()); wm.addView(sh, handleParams()) }
        catch (_: Exception) {}
        placeHandles()

        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0; var startScale = 1f
        mh.setOnTouchListener { _, e ->
            val p = params ?: return@setOnTouchListener false
            when (e.action) {
                MotionEvent.ACTION_DOWN -> { downX = e.rawX; downY = e.rawY; startX = p.x; startY = p.y; true }
                MotionEvent.ACTION_MOVE -> {
                    p.x = startX + (e.rawX - downX).toInt(); p.y = startY + (e.rawY - downY).toInt()
                    try { wm.updateViewLayout(text, p) } catch (_: Exception) {}
                    placeHandles(); true
                }
                MotionEvent.ACTION_UP -> {
                    prefs.edit().putInt("x", p.x).putInt("y", p.y).apply(); true
                }
                else -> false
            }
        }
        sh.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY
                    startScale = prefs.getFloat("scale", 1f); true
                }
                MotionEvent.ACTION_MOVE -> {
                    val d = ((e.rawX - downX) + (e.rawY - downY)) / 2f
                    val s = min(2.5f, max(0.6f, startScale + d / dp(160)))
                    prefs.edit().putFloat("scale", s).apply()
                    applyStyle(); placeHandles(); true
                }
                else -> false
            }
        }
        onSpeakingChanged = { handler.post { updateText() } }
        handler.post(tick)
        Thread { fpsLoop() }.start()
    }

    private fun placeHandles() {
        val p = params ?: return; val text = tv ?: return
        val density = resources.displayMetrics.density
        val hs = (40 * density).toInt()
        text.post {
            moveHandle?.let {
                val hp = it.layoutParams as WindowManager.LayoutParams
                hp.x = p.x - hs / 2; hp.y = p.y - hs / 2
                try { wm.updateViewLayout(it, hp) } catch (_: Exception) {}
            }
            sizeHandle?.let {
                val hp = it.layoutParams as WindowManager.LayoutParams
                hp.x = p.x + text.width - hs / 2; hp.y = p.y + text.height - hs / 2
                try { wm.updateViewLayout(it, hp) } catch (_: Exception) {}
            }
        }
    }

    private fun applyStyle() {
        val text = tv ?: return
        val prefs = getSharedPreferences("overlay", MODE_PRIVATE)
        val scale = prefs.getFloat("scale", 1f)
        text.textSize = 14f * scale
        text.fillColor = when (colorName) {
            "yellow" -> Color.rgb(255, 230, 90)
            "cyan" -> Color.rgb(110, 240, 255)
            "green" -> Color.rgb(140, 255, 150)
            else -> Color.WHITE
        }
        val a = alphaPct.coerceIn(0, 80) * 255 / 100
        text.setBackgroundColor(Color.argb(a, 10, 14, 24))
    }

    /** 遊戲幀數：ADB 連線時讀 gfxinfo 總幀差；無連線 -1（顯示 --）。 */
    private fun fpsLoop() {
        var lastFrames = -1L; var lastAt = 0L
        while (running) {
            try {
                val adb = AdbBridge.get(this)
                if (adb.lastState == AdbBridge.State.READY) {
                    var total = -1L
                    for (pkg in ScreenshotCapture.GAME_PACKAGES) {
                        val out = adb.execText("dumpsys gfxinfo $pkg | grep 'Total frames rendered'")
                        val n = Regex("(\\d+)").find(out)?.groupValues?.get(1)?.toLongOrNull()
                        if (n != null && n > 0) { total = n; break }
                    }
                    val now = SystemClock.elapsedRealtime()
                    if (total > 0 && lastFrames > 0 && now > lastAt) {
                        gameFps = ((total - lastFrames) * 1000 / (now - lastAt)).toInt()
                    }
                    if (total > 0) { lastFrames = total; lastAt = now } else gameFps = -1
                } else { gameFps = -1; lastFrames = -1 }
            } catch (_: Exception) { gameFps = -1 }
            gpuPct = if (showGpu) readGpuPct() else -1
            try { Thread.sleep(2000) } catch (_: Exception) { return }
        }
    }

    /** GPU 使用率：ADB/Shizuku shell 讀 kgsl busy%（高通）或 devfreq load；
     *  讀不到回 -1 顯示 --，不給假數字。 */
    private fun readGpuPct(): Int {
        val cmds = listOf(
            "cat /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage",
            "cat /sys/class/kgsl/kgsl-3d0/gpubusy",
            "cat /sys/class/devfreq/*gpu*/load 2>/dev/null | head -1")
        fun parse(out: String): Int {
            val m = Regex("(\\d{1,3})").find(out.trim()) ?: return -1
            val v = m.groupValues[1].toIntOrNull() ?: return -1
            return if (v in 0..100) v else -1
        }
        try {
            val adb = AdbBridge.get(this)
            if (adb.lastState == AdbBridge.State.READY) {
                for (c in cmds) { val v = parse(adb.execText(c)); if (v >= 0) return v }
                return -1
            }
        } catch (_: Exception) {}
        return try { ShizukuBridge.get(this).gpuBusy() } catch (_: Exception) { -1 }
    }

    private fun updateText() {
        val text = tv ?: return
        applyStyle()
        val bm = getSystemService(BATTERY_SERVICE) as BatteryManager
        val sticky = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val tempRaw = sticky?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE) ?: Int.MIN_VALUE
        val temp = if (tempRaw == Int.MIN_VALUE) "--°C" else "%.1f°C".format(tempRaw / 10f)
        val volt = (sticky?.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0) ?: 0) / 1000f
        val curUa = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW)
        val watts = if (curUa != Int.MIN_VALUE && curUa != 0 && volt > 0)
            "%.1fW".format(kotlin.math.abs(curUa) / 1e6f * volt) else "--W"
        val am = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        val mi = ActivityManager.MemoryInfo(); am.getMemoryInfo(mi)
        val ram = if (mi.totalMem > 0) "RAM ${100 - mi.availMem * 100 / mi.totalMem}%" else "RAM --%"
        val fps = if (gameFps >= 0) "${gameFps}fps" else "--fps"
        val gpu = if (gpuPct >= 0) "GPU ${gpuPct}%" else "GPU --%"
        val stats = mutableListOf<String>()
        if (showFps) stats.add(fps)
        if (showTemp) stats.add(temp)
        if (showRam) stats.add(ram)
        if (showWatts) stats.add(watts)
        if (showGpu) stats.add(gpu)
        val lines = mutableListOf<String>()
        if (showScore && scoreLine.isNotEmpty()) lines.add(scoreLine)
        if (stats.isNotEmpty()) lines.add(stats.joinToString("  "))
        if (showSpeaking && speakingLine.isNotEmpty()) lines.add(speakingLine)
        val newText = lines.joinToString("\n")
        if (text.text.toString() != newText) { text.text = newText; placeHandles() }
    }

    override fun onDestroy() {
        running = false; onSpeakingChanged = null
        handler.removeCallbacks(tick)
        listOf(tv, moveHandle, sizeHandle).forEach {
            it?.let { v -> try { wm.removeView(v) } catch (_: Exception) {} }
        }
        super.onDestroy()
    }
}
