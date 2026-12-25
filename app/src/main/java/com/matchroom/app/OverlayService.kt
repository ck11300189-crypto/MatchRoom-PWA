package com.matchroom.app

import android.app.*
import android.content.*
import android.graphics.*
import android.graphics.drawable.GradientDrawable
import android.os.*
import android.content.pm.ServiceInfo
import android.view.*
import android.widget.TextView
import android.widget.Toast
import android.text.SpannableString
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import android.graphics.Typeface as GTypeface
import android.provider.Settings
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
        @Volatile var dragMode: Boolean = true // App 前台可拖曳/雙指縮放，背景穿透（MainActivity 切換）
        @Volatile var showScore = true
        @Volatile var showFps = true
        @Volatile var showTemp = true
        @Volatile var showRam = true
        @Volatile var showWatts = true
        @Volatile var showGpu = true
        @Volatile var showSpeaking = true
        @Volatile var fpsDiag: String = "浮窗未開啟或尚未讀取"
        @Volatile var isRunning: Boolean = false
        // 自動輸入結果行：成功綠色「成功輸入」、失敗紅色「輸入失敗」，顯示 10 秒
        @Volatile var resultOk: Boolean? = null
        @Volatile var resultUntil: Long = 0L
        fun showResult(ctx: Context, ok: Boolean) {
            resultOk = ok
            resultUntil = SystemClock.elapsedRealtime() + 10_000
            try { onStyleChanged?.invoke() } catch (_: Throwable) {}
            // 浮窗開關是開的但服務不在跑（被系統殺掉等）時，順手把浮窗拉起來顯示結果
            try {
                val enabled = ctx.getSharedPreferences("overlay", Context.MODE_PRIVATE)
                    .getBoolean("enabled", false)
                if (!isRunning && enabled && Settings.canDrawOverlays(ctx)) {
                    val i = Intent(ctx, OverlayService::class.java)
                    if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
                }
            } catch (_: Throwable) {}
        }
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
            try { updateText() } catch (_: Throwable) {}
            handler.postDelayed(this, refreshMs.coerceIn(250, 2000).toLong())
        }
    }

    class OutlineTextView(c: Context) : TextView(c) {
        var fillColor: Int = Color.WHITE
        override fun onDraw(canvas: Canvas) {
            val p = paint
            val orig = p.color
            p.style = Paint.Style.STROKE
            p.strokeWidth = max(1.2f, textSize / 9f)
            p.color = Color.argb(215, 0, 0, 0)
            super.onDraw(canvas)
            p.style = Paint.Style.FILL
            p.color = fillColor
            super.onDraw(canvas)
            p.color = orig
        }
    }

    override fun onBind(intent: Intent?) = null
    // 不自動重啟：服務被系統殺掉時不要自己復活，避免「開浮窗就瘋狂閃退」迴圈
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_NOT_STICKY
    override fun onCreate() {
        super.onCreate()
        isRunning = true
        // 先把浮窗加到畫面，再升級前景服務。舊版前景服務一丟例外就 stopSelf，
        // 使用者只看到「浮窗開啟」toast、浮窗永遠不出現，也不知道原因。
        try { initOverlay() } catch (e: Throwable) {
            fpsDiag = "浮窗啟動失敗：" + (e.message ?: e.javaClass.simpleName)
            toast(fpsDiag); stopSelf(); return
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                val nm = getSystemService(NotificationManager::class.java)
                if (nm.getNotificationChannel("matchroom_overlay") == null)
                    nm.createNotificationChannel(NotificationChannel(
                        "matchroom_overlay", "MatchRoom 浮窗", NotificationManager.IMPORTANCE_LOW))
            }
            val notif = Notification.Builder(this, "matchroom_overlay")
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("MatchRoom 浮窗").setContentText("浮窗運行中")
                .setOngoing(true).build()
            if (Build.VERSION.SDK_INT >= 34)
                startForeground(2001, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            else startForeground(2001, notif)
        } catch (e: Throwable) {
            // 用 startForegroundService 啟動卻沒成功 startForeground，5 秒後系統會殺 App；
            // 先把原因講清楚再停服務保 App，不再靜默消失。
            fpsDiag = "前景服務啟動失敗：" + (e.message ?: e.javaClass.simpleName)
            toast(fpsDiag)
            stopSelf(); return
        }
        toast("浮窗已開啟（左上角）")
    }
    private fun toast(msg: String) {
        handler.post { try { Toast.makeText(this, msg, Toast.LENGTH_LONG).show() } catch (_: Throwable) {} }
    }
    private fun initOverlay() {
        wm = getSystemService(WINDOW_SERVICE) as WindowManager
        val prefs = getSharedPreferences("overlay", MODE_PRIVATE)
        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()
        val text = OutlineTextView(this).apply {
            typeface = GTypeface.MONOSPACE
            includeFontPadding = false
            setPadding(dp(7), dp(5), dp(7), dp(5))
            minWidth = dp(130)
            minHeight = dp(56)
            visibility = View.VISIBLE
            alpha = 1f
            // 先給初始文字：空字串時 WRAP_CONTENT 寬高為 0，看起來像浮窗沒出現
            text = "#FPS   --\n#GPU   --%\n#TEMP  --°C\n#RAM   --%"
            setShadowLayer(3f, 0f, 1f, Color.argb(220, 0, 0, 0))
        }
        tv = text
        params = WindowManager.LayoutParams(
            dp(150),
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            alpha = 1f
            // 夾回畫面內：舊位置若被拖出畫面外，浮窗會「有開但看不到」
            val dm = resources.displayMetrics
            // 舊版可能把 x/y/scale 存成 Float，getInt 會丟 ClassCastException 讓浮窗啟動失敗；統一用 Number 轉換
            fun prefInt(key: String, def: Int): Int = (prefs.all[key] as? Number)?.toInt() ?: def
            x = prefInt("x", dp(16)).coerceIn(0, max(0, dm.widthPixels - dp(110)))
            y = prefInt("y", dp(80)).coerceIn(0, max(0, dm.heightPixels - dp(90)))
            scalePct = prefInt("scale", scalePct)
        }
        applyStyle()
        try { wm.addView(text, params) } catch (e: Throwable) {
            fpsDiag = "浮窗加入畫面失敗：" + (e.message ?: e.javaClass.simpleName); stopSelf(); return
        }
        fpsDiag = "浮窗已開啟"
        applyTouchMode()
        text.post {
            fpsDiag = "浮窗已開啟 ${text.width}x${text.height} @${params?.x},${params?.y}"
            if (text.width == 0 || text.height == 0) {
                // 量測為 0 就強制固定尺寸再更新一次，避免有開但看不到
                params?.width = dp(150); params?.height = dp(72)
                try { wm.updateViewLayout(text, params) } catch (_: Throwable) {}
            }
        }

        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0
        var pinchDist = 0f; var pinchScale = 100
        fun dist(e: MotionEvent): Float {
            if (e.pointerCount < 2) return 0f
            val dx = e.getX(0) - e.getX(1); val dy = e.getY(0) - e.getY(1)
            return kotlin.math.sqrt(dx * dx + dy * dy)
        }
        text.setOnTouchListener { _, e ->
            if (!dragMode) return@setOnTouchListener false
            val p = params ?: return@setOnTouchListener false
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { downX = e.rawX; downY = e.rawY; startX = p.x; startY = p.y; true }
                MotionEvent.ACTION_POINTER_DOWN -> { pinchDist = dist(e); pinchScale = scalePct; true }
                MotionEvent.ACTION_MOVE -> {
                    if (e.pointerCount >= 2 && pinchDist > 0f) {
                        scalePct = (pinchScale * dist(e) / pinchDist).toInt().coerceIn(50, 250)
                        applyStyle()
                    } else if (e.pointerCount == 1) {
                        p.x = startX + (e.rawX - downX).toInt()
                        p.y = startY + (e.rawY - downY).toInt()
                        try { wm.updateViewLayout(text, p) } catch (_: Exception) {}
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_CANCEL -> {
                    prefs.edit().putInt("x", p.x).putInt("y", p.y).putInt("scale", scalePct).apply(); true
                }
                else -> false
            }
        }
        onSpeakingChanged = { handler.post { try { updateText() } catch (_: Throwable) {} } }
        onStyleChanged = { handler.post { try { applyStyle(); applyTouchMode(); updateText() } catch (_: Throwable) {} } }
        handler.post(tick)
        Thread { try { fpsLoop() } catch (_: Throwable) {} }.start()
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
        text.textSize = 9f * scale
        text.setLineSpacing(0f, linePct.coerceIn(80, 160) / 100f)
        text.fillColor = parseColor(); text.setTextColor(text.fillColor); text.invalidate()
        // 背景濃度照設定值（還原原本邏輯，不強制下限）
        val a = alphaPct.coerceIn(0, 90) * 255 / 100
        val density = resources.displayMetrics.density
        text.background = GradientDrawable().apply {
            cornerRadius = 6f * density
            setColor(Color.argb(a, 10, 14, 24))
            setStroke(max(1, (1f * density).toInt()), Color.argb(200, 255, 255, 255))
        }
    }

    /** 遊戲幀數：SurfaceFlinger --latency 實際呈現時間戳（Unity 畫面也算），
     *  gfxinfo 總幀差備援（只算 HWUI）。路線：已連 ADB → Shizuku →
     *  配對過就主動重連 ADB（舊版只看 lastState，App 重開後永遠 --）。
     *  讀不到把原因寫進 fpsDiag，設定頁診斷顯示。 */
    private var cachedLayer: String? = null
    private var layerAt = 0L
    private var lastConnectTry = 0L

    private fun fpsLoop() {
        var lastFrames = -1L; var lastAt = 0L
        while (running) {
            try {
                val adb = AdbBridge.get(this)
                val shizuku = ShizukuBridge.get(this)
                var route = ""
                var shell: ((Int, String) -> String)? = null
                if (adb.isConnected) {
                    route = "ADB"
                    shell = { what, arg -> adbShell(adb, what, arg) }
                } else if (shizuku.isRunning() && shizuku.permissionGranted()) {
                    route = "Shizuku"
                    shell = { what, arg -> shizuku.shellFixed(what, arg) }
                } else if (adb.hasPairedBefore() &&
                    SystemClock.elapsedRealtime() - lastConnectTry > 15_000) {
                    lastConnectTry = SystemClock.elapsedRealtime()
                    val st = adb.connect(4_000)
                    if (st == AdbBridge.State.READY || adb.isConnected) {
                        route = "ADB（自動重連）"
                        shell = { what, arg -> adbShell(adb, what, arg) }
                    } else {
                        fpsDiag = "ADB 重連失敗（狀態 $st），Shizuku 未就緒"
                    }
                }
                if (shell == null) {
                    gameFps = -1; lastFrames = -1
                    if (fpsDiag.isEmpty() || !fpsDiag.contains("重連失敗"))
                        fpsDiag = "無可用路線：ADB 未連線（狀態 ${adb.lastState}、配對過 ${adb.hasPairedBefore()}），" +
                            "Shizuku 運行 ${shizuku.isRunning()}／授權 ${shizuku.permissionGranted()}"
                    gpuPct = -1
                } else {
                    val (fps, diag) = readFps(shell, lastFrames, lastAt)
                    gameFps = fps.first; lastFrames = fps.second; lastAt = fps.third
                    fpsDiag = "路線 $route｜$diag"
                    gpuPct = if (showGpu) readGpuPct(route.startsWith("ADB")) else -1
                }
            } catch (e: Throwable) {
                gameFps = -1
                fpsDiag = "讀取例外：" + (e.message ?: e.javaClass.simpleName)
            }
            try { Thread.sleep(2000) } catch (_: Throwable) { return }
        }
    }

    private fun adbShell(adb: AdbBridge, what: Int, arg: String): String = when (what) {
        1 -> adb.execText("dumpsys gfxinfo $arg")
        2 -> adb.execText("dumpsys SurfaceFlinger --list")
        3 -> adb.execText("dumpsys SurfaceFlinger --latency '" + arg.replace("'", "'\\''") + "'")
        else -> "ERR bad what"
    }

    /** 回 (fps, gfxTotal, gfxAt) 與診斷文字。 */
    private fun readFps(shell: (Int, String) -> String,
                        lastFrames: Long, lastAt: Long): Pair<Triple<Int, Long, Long>, String> {
        val now = SystemClock.elapsedRealtime()
        // 1) SurfaceFlinger 圖層
        if (cachedLayer == null || now - layerAt > 30_000) {
            val list = shell(2, "")
            cachedLayer = pickLayer(list)
            layerAt = now
            if (cachedLayer == null) {
                val snippet = list.replace("\n", " ").take(100)
                return Triple(-1, -1L, 0L) to
                    "SurfaceFlinger 圖層清單找不到遊戲包名（遊戲開了嗎？）清單開頭：$snippet"
            }
        }
        val layer = cachedLayer!!
        val lat = shell(3, layer)
        val sfFps = parseLatencyFps(lat)
        if (sfFps >= 0) return Triple(sfFps, lastFrames, lastAt) to "圖層 $layer｜SF 計幀 $sfFps"
        // 2) gfxinfo 備援
        var gfxDiag = "SF 無新幀（圖層 $layer）"
        for (pkg in ScreenshotCapture.GAME_PACKAGES) {
            val out = shell(1, pkg)
            val total = Regex("Total frames rendered:\\s*(\\d+)").find(out)
                ?.groupValues?.get(1)?.toLongOrNull()
            if (total != null && total > 0) {
                val fps = if (lastFrames > 0 && now > lastAt && total >= lastFrames)
                    ((total - lastFrames) * 1000 / (now - lastAt)).toInt() else -1
                return Triple(fps, total, now) to
                    "$gfxDiag｜gfxinfo $pkg 總幀 $total（差分 ${if (fps >= 0) fps else "計算中"}）"
            }
            gfxDiag += "｜gfxinfo $pkg 無總幀：" + out.replace("\n", " ").take(80)
        }
        cachedLayer = null
        return Triple(-1, -1L, 0L) to gfxDiag
    }

    private fun pickLayer(list: String): String? {
        val lines = list.lines().map { it.trim() }.filter { it.isNotEmpty() }
        for (pkg in ScreenshotCapture.GAME_PACKAGES) {
            val hits = lines.filter { it.contains(pkg) }
            if (hits.isEmpty()) continue
            return hits.firstOrNull { it.contains("SurfaceView") && it.contains("BLAST") }
                ?: hits.firstOrNull { it.contains("SurfaceView") }
                ?: hits.firstOrNull { !it.contains("Background") && !it.contains("Bounds") }
                ?: hits.first()
        }
        return null
    }

    /** --latency 輸出：首行 refresh period，其後每行三個 ns 時間戳
     *  （desired/actual present/ready）。用 actual present 算最近 1 秒幀率。 */
    private fun parseLatencyFps(out: String): Int {
        val stamps = mutableListOf<Long>()
        for (line in out.lines().drop(1)) {
            val parts = line.trim().split(Regex("\\s+"))
            if (parts.size < 2) continue
            val t = parts[1].toLongOrNull() ?: continue
            if (t > 0 && t < Long.MAX_VALUE / 2) stamps.add(t)
        }
        if (stamps.size < 2) return -1
        val sorted = stamps.distinct().sorted()
        val latest = sorted.last()
        val ageMs = (SystemClock.elapsedRealtimeNanos() - latest) / 1_000_000
        if (ageMs > 2_000) return -1
        val window = sorted.filter { it > latest - 1_000_000_000L }
        if (window.size < 2) return window.size
        val span = latest - window.first()
        if (span <= 0) return -1
        return min(240, ((window.size - 1) * 1_000_000_000L / span).toInt())
    }

    /** GPU 使用率：ADB/Shizuku shell 讀 kgsl busy%（高通）或 devfreq load；
     *  讀不到回 -1 顯示 --，不給假數字。 */
    private fun readGpuPct(viaAdb: Boolean): Int {
        val cmds = listOf(
            "cat /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage",
            "cat /sys/class/kgsl/kgsl-3d0/gpubusy",
            "cat /sys/class/devfreq/*gpu*/load 2>/dev/null | head -1")
        fun parse(out: String): Int {
            val m = Regex("(\\d{1,3})").find(out.trim()) ?: return -1
            val v = m.groupValues[1].toIntOrNull() ?: return -1
            return if (v in 0..100) v else -1
        }
        if (viaAdb) {
            try {
                val adb = AdbBridge.get(this)
                if (adb.isConnected) {
                    for (c in cmds) { val v = parse(adb.execText(c)); if (v >= 0) return v }
                    return -1
                }
            } catch (_: Exception) {}
        }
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
        val ok = resultOk
        val showResult = ok != null && SystemClock.elapsedRealtime() < resultUntil
        if (showResult) lines.add(if (ok == true) "● 成功輸入" else "● 輸入失敗")
        val newText = lines.joinToString("\n")
        if (text.text.toString() != newText) {
            if (showResult) {
                val span = SpannableString(newText)
                val start = newText.lastIndexOf("\n") + 1
                val color = if (ok == true) Color.rgb(46, 230, 110) else Color.rgb(255, 70, 70)
                span.setSpan(ForegroundColorSpan(color), start, newText.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                span.setSpan(StyleSpan(GTypeface.BOLD), start, newText.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                text.text = span
            } else text.text = newText
        }
    }

    override fun onDestroy() {
        isRunning = false
        running = false; onSpeakingChanged = null; onStyleChanged = null
        handler.removeCallbacks(tick)
        tv?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        super.onDestroy()
    }
}
