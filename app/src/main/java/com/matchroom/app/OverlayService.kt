package com.matchroom.app

import android.app.*
import android.content.*
import android.graphics.*
import android.graphics.drawable.GradientDrawable
import android.os.*
import android.view.*
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min

/** 浮窗（Scene 式整齊小字）：等寬字、每項一行「#標籤  數值」對齊，
 *  背景預設全透明、文字細描邊不粗體。浮窗本身完全穿透觸控、無把手，
 *  不會誤觸；縮放／行高／刷新／顏色／背景濃度都在設定頁調。
 *  位置調整用設定頁「拖曳模式」開關（預設關＝鎖定穿透），開啟時
 *  整個浮窗可拖、帶淡邊框提示，關掉即恢復穿透。
 *  幀數/GPU 需 ADB/Shizuku，讀不到顯示 --，不給假數字。 */
class OverlayService : Service() {
    companion object {
        @Volatile var scoreLine: String = ""
        @Volatile var speakingLine: String = ""
        @Volatile var onSpeakingChanged: (() -> Unit)? = null
        @Volatile var onStyleChanged: (() -> Unit)? = null
        @Volatile var alphaPct: Int = 0
        @Volatile var colorName: String = "#ffffff"
        @Volatile var scalePct: Int = 100
        @Volatile var linePct: Int = 100
        @Volatile var refreshMs: Int = 1000
        @Volatile var dragMode: Boolean = false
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
    private var params: WindowManager.LayoutParams? = null
    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var gameFps: Int = -1
    @Volatile private var gpuPct: Int = -1
    @Volatile private var running = true
    private val tick = object : Runnable {
        override fun run() {
            updateText()
            handler.postDelayed(this, refreshMs.coerceIn(250, 2000).toLong())
        }
    }

    class OutlineTextView(c: Context) : TextView(c) {
        var fillColor: Int = Color.WHITE
        override fun onDraw(canvas: Canvas) {
            val p = paint
            val orig = p.color
            p.style = Paint.Style.STROKE
            p.strokeWidth = max(1f, textSize / 9f)
            p.color = Color.argb(170, 0, 0, 0)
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
            includeFontPadding = false
            setPadding(dp(5), dp(3), dp(5), dp(3))
        }
        tv = text
        params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            x = prefs.getInt("x", dp(16)); y = prefs.getInt("y", dp(80))
        }
        applyStyle(); applyTouchMode()
        try { wm.addView(text, params) } catch (_: Exception) { stopSelf(); return }

        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0
        text.setOnTouchListener { _, e ->
            if (!dragMode) return@setOnTouchListener false
            val p = params ?: return@setOnTouchListener false
            when (e.action) {
                MotionEvent.ACTION_DOWN -> { downX = e.rawX; downY = e.rawY; startX = p.x; startY = p.y; true }
                MotionEvent.ACTION_MOVE -> {
                    p.x = startX + (e.rawX - downX).toInt()
                    p.y = startY + (e.rawY - downY).toInt()
                    try { wm.updateViewLayout(text, p) } catch (_: Exception) {}
                    true
                }
                MotionEvent.ACTION_UP -> {
                    prefs.edit().putInt("x", p.x).putInt("y", p.y).apply(); true
                }
                else -> false
            }
        }
        onSpeakingChanged = { handler.post { updateText() } }
        onStyleChanged = { handler.post { applyStyle(); applyTouchMode(); updateText() } }
        handler.post(tick)
        Thread { fpsLoop() }.start()
    }

    /** 預設鎖定：FLAG_NOT_TOUCHABLE 完全穿透；拖曳模式才可觸控。 */
    private fun applyTouchMode() {
        val p = params ?: return; val text = tv ?: return
        p.flags = if (dragMode)
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
        else
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
        try { wm.updateViewLayout(text, p) } catch (_: Exception) {}
    }

    private fun parseColor(): Int {
        val c = colorName.trim()
        return try {
            when {
                c.startsWith("#") -> Color.parseColor(c)
                c == "yellow" -> Color.rgb(255, 230, 90)
                c == "cyan" -> Color.rgb(110, 240, 255)
                c == "green" -> Color.rgb(140, 255, 150)
                else -> Color.WHITE
            }
        } catch (_: Exception) { Color.WHITE }
    }

    private fun applyStyle() {
        val text = tv ?: return
        val scale = scalePct.coerceIn(50, 200) / 100f
        text.textSize = 11f * scale
        text.setLineSpacing(0f, linePct.coerceIn(80, 160) / 100f)
        text.fillColor = parseColor()
        val a = alphaPct.coerceIn(0, 80) * 255 / 100
        val density = resources.displayMetrics.density
        text.background = GradientDrawable().apply {
            cornerRadius = 6f * density
            setColor(Color.argb(if (dragMode) max(a, 60) else a, 10, 14, 24))
            if (dragMode) setStroke(max(1, density.toInt()), Color.argb(200, 120, 200, 255))
        }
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

    private fun row(label: String, value: String) = label.padEnd(6) + value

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
            "%.2fW".format(kotlin.math.abs(curUa) / 1e6f * volt) else "--W"
        val am = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        val mi = ActivityManager.MemoryInfo(); am.getMemoryInfo(mi)
        val ram = if (mi.totalMem > 0) "${100 - mi.availMem * 100 / mi.totalMem}%" else "--%"
        val lines = mutableListOf<String>()
        if (showScore && scoreLine.isNotEmpty()) lines.add(row("#SCORE", scoreLine))
        if (showFps) lines.add(row("#FPS", if (gameFps >= 0) "$gameFps" else "--"))
        if (showGpu) lines.add(row("#GPU", if (gpuPct >= 0) "$gpuPct%" else "--%"))
        if (showTemp) lines.add(row("#TEMP", temp))
        if (showRam) lines.add(row("#RAM", ram))
        if (showWatts) lines.add(row("#PWR", watts))
        if (showSpeaking && speakingLine.isNotEmpty()) lines.add(row("#MIC", speakingLine))
        if (dragMode) lines.add("拖曳中，調完回設定關閉")
        val newText = lines.joinToString("\n")
        if (text.text.toString() != newText) text.text = newText
    }

    override fun onDestroy() {
        running = false; onSpeakingChanged = null; onStyleChanged = null
        handler.removeCallbacks(tick)
        tv?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        super.onDestroy()
    }
}
