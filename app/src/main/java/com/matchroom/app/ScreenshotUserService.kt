package com.matchroom.app

import java.io.ByteArrayOutputStream
import kotlin.system.exitProcess

/**
 * Runs inside the Shizuku-spawned process with shell (uid 2000, via ADB /
 * wireless debugging) or root (uid 0) identity, so `screencap` is allowed.
 *
 * Keep this class free of app-process singletons and UI: Shizuku loads it by
 * reflection from the APK in a fresh process. Only the hardcoded screencap
 * command is executed; no arbitrary command surface is exposed.
 */
class ScreenshotUserService : IScreenshotService.Stub() {

    @Volatile private var cachedPng: ByteArray? = null

    override fun capture(): Int {
        val process = ProcessBuilder("screencap", "-p")
            .redirectErrorStream(false)
            .start()
        val out = ByteArrayOutputStream()
        process.inputStream.use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                out.write(buf, 0, n)
                if (out.size() > MAX_CAPTURE_BYTES) {
                    process.destroy()
                    throw IllegalStateException("capture too large")
                }
            }
        }
        val exit = process.waitFor()
        val png = out.toByteArray()
        if (exit != 0 || png.size < 8 ||
            png[0] != 0x89.toByte() || png[1] != 'P'.code.toByte()
        ) {
            throw IllegalStateException("screencap failed (exit=$exit, bytes=${png.size})")
        }
        cachedPng = png
        return png.size
    }

    override fun readChunk(offset: Int, length: Int): ByteArray {
        val png = cachedPng ?: throw IllegalStateException("no capture cached")
        if (offset < 0 || offset >= png.size) return ByteArray(0)
        val end = minOf(png.size, offset + length.coerceIn(1, MAX_CHUNK_BYTES))
        return png.copyOfRange(offset, end)
    }

    override fun gpuBusy(): Int {
        val cmds = listOf(
            arrayOf("cat", "/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage"),
            arrayOf("cat", "/sys/class/kgsl/kgsl-3d0/gpubusy"))
        for (cmd in cmds) {
            try {
                val process = ProcessBuilder(*cmd).redirectErrorStream(true).start()
                val text = process.inputStream.bufferedReader().use { it.readText() }
                process.waitFor()
                val v = Regex("(\\d{1,3})").find(text.trim())?.groupValues?.get(1)?.toIntOrNull()
                if (v != null && v in 0..100) return v
            } catch (_: Exception) {}
        }
        return -1
    }

    override fun shellFixed(what: Int, arg: String?): String {
        val cmd = when (what) {
            1 -> {
                if (arg !in GAME_PACKAGES) return "ERR bad pkg"
                arrayOf("dumpsys", "gfxinfo", arg!!)
            }
            2 -> arrayOf("dumpsys", "SurfaceFlinger", "--list")
            4 -> arrayOf("dumpsys", "battery")
            5 -> {
                if (arg !in GAME_PACKAGES) return "ERR bad pkg"
                arrayOf("dumpsys", "gfxinfo", arg!!, "framestats")
            }
            3 -> {
                val layer = arg ?: return "ERR no layer"
                if (layer.length > 300 || layer.contains('\n')) return "ERR bad layer"
                arrayOf("dumpsys", "SurfaceFlinger", "--latency", layer)
            }
            else -> return "ERR bad what"
        }
        return try {
            val process = ProcessBuilder(*cmd).redirectErrorStream(true).start()
            val text = process.inputStream.bufferedReader().use { it.readText() }
            process.waitFor()
            if (what == 2) {
                // 新版 SF 清單是整份 RequestedLayerState dump，遊戲圖層可能在
                // 200k 截斷之後；先濾出含遊戲包名的行再回傳，找不到才回開頭診斷
                // 直接抽 name="..." 裡含遊戲包名的圖層名回傳，避免整份 dump 截斷
                val names = Regex("name=\"([^\"]+)\"").findAll(text).map { it.groupValues[1] }
                    .filter { n -> GAME_PACKAGES.any { n.contains(it) } }.distinct().toList()
                if (names.isNotEmpty()) names.joinToString("\n") { "name=\"$it\"" }
                else {
                    val hits = text.lines().filter { line -> GAME_PACKAGES.any { line.contains(it) } }
                    if (hits.isNotEmpty()) hits.joinToString("\n").take(200_000) else text.take(2_000)
                }
            } else text.take(200_000)
        } catch (e: Exception) { "ERR " + (e.message ?: e.javaClass.simpleName) }
    }

    override fun foregroundPackage(): String {
        return try {
            val process = ProcessBuilder("dumpsys", "window", "windows")
                .redirectErrorStream(true).start()
            val text = process.inputStream.bufferedReader().use { it.readText() }
            process.waitFor()
            parseForegroundPackage(text)
        } catch (_: Exception) { "" }
    }

    override fun destroy() {
        cachedPng = null
        exitProcess(0)
    }

    companion object {
        private val GAME_PACKAGES = setOf("com.garena.game.fctw", "com.tencent.tmgp.speedmobile")
        fun parseForegroundPackage(dumpsys: String): String {
            val regex = Regex("mCurrentFocus=Window\\{[^}]*\\s([A-Za-z0-9_.]+)/")
            return regex.find(dumpsys)?.groupValues?.get(1) ?: ""
        }
        private const val MAX_CAPTURE_BYTES = 32 * 1024 * 1024
        private const val MAX_CHUNK_BYTES = 512 * 1024
    }
}
