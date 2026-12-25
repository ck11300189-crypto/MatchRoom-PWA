package com.matchroom.app

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.IBinder
import org.json.JSONObject
import rikka.shizuku.Shizuku
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Shizuku capture route: if the user already runs Shizuku (started via
 * wireless debugging, PC ADB, or root), MatchRoom can ask it for permission
 * once and then screenshot through a UserService running with shell identity,
 * instead of pairing its own ADB client.
 *
 * Shizuku.newProcess() is private/removed in API 13.1.5, so the supported
 * UserService + AIDL route is used (see IScreenshotService.aidl).
 * All blocking methods must be called off the main thread.
 */
class ShizukuBridge private constructor(context: Context) {

    private val appContext = context.applicationContext
    private val lock = Any()

    @Volatile private var service: IScreenshotService? = null
    @Volatile private var connection: ServiceConnection? = null

    fun isInstalled(): Boolean = try {
        appContext.packageManager.getPackageInfo(SHIZUKU_PACKAGE, 0)
        true
    } catch (_: Exception) {
        // Sui (root) provides the same API without the Shizuku app package.
        isRunning()
    }

    fun isRunning(): Boolean = try {
        Shizuku.pingBinder()
    } catch (_: Throwable) {
        false
    }

    fun permissionGranted(): Boolean {
        if (!isRunning()) return false
        return try {
            Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
        } catch (_: Throwable) {
            false
        }
    }

    fun stateJson(): JSONObject = JSONObject().apply {
        val running = isRunning()
        put("installed", isInstalled())
        put("running", running)
        put("permissionGranted", permissionGranted())
        put("uid", if (running) try { Shizuku.getUid() } catch (_: Throwable) { JSONObject.NULL } else JSONObject.NULL)
        put("version", if (running) try { Shizuku.getVersion() } catch (_: Throwable) { JSONObject.NULL } else JSONObject.NULL)
        put("shouldShowRationale", if (running) try {
            Shizuku.shouldShowRequestPermissionRationale()
        } catch (_: Throwable) { false } else false)
    }

    /**
     * Request Shizuku permission; the system dialog is shown by Shizuku.
     * [onResult] is invoked with granted=true/false. If Shizuku is not
     * running, onResult(false) is invoked immediately.
     */
    fun requestPermission(onResult: (Boolean) -> Unit) {
        if (!isRunning()) {
            onResult(false)
            return
        }
        if (permissionGranted()) {
            onResult(true)
            return
        }
        lateinit var listener: Shizuku.OnRequestPermissionResultListener
        listener = Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            if (requestCode == REQUEST_CODE) {
                try { Shizuku.removeRequestPermissionResultListener(listener) } catch (_: Throwable) { }
                onResult(grantResult == PackageManager.PERMISSION_GRANTED)
            }
        }
        try {
            Shizuku.addRequestPermissionResultListener(listener)
            Shizuku.requestPermission(REQUEST_CODE)
        } catch (_: Throwable) {
            try { Shizuku.removeRequestPermissionResultListener(listener) } catch (_: Throwable) { }
            onResult(false)
        }
    }

    fun openShizukuApp(): Boolean {
        val intent = appContext.packageManager.getLaunchIntentForPackage(SHIZUKU_PACKAGE)
            ?: return false
        intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            appContext.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    /** Blocking screenshot via the Shizuku UserService. Returns PNG bytes. */
    fun screencapPng(timeoutMs: Long = 10_000): ByteArray {
        synchronized(lock) {
            if (!isRunning()) throw IllegalStateException("Shizuku is not running")
            if (!permissionGranted()) throw IllegalStateException("Shizuku permission not granted")
            val svc = ensureService(timeoutMs)
            val total = svc.capture()
            if (total <= 0 || total > MAX_CAPTURE_BYTES) {
                throw IllegalStateException("bad capture size: $total")
            }
            val out = ByteArrayOutputStream(total)
            var offset = 0
            while (offset < total) {
                val chunk = svc.readChunk(offset, CHUNK_BYTES)
                    ?: throw IllegalStateException("empty chunk at $offset")
                if (chunk.isEmpty()) throw IllegalStateException("empty chunk at $offset")
                out.write(chunk)
                offset += chunk.size
            }
            val png = out.toByteArray()
            if (png.size < 8 || png[0] != 0x89.toByte() || png[1] != 'P'.code.toByte()) {
                throw IllegalStateException("Shizuku capture did not return a PNG")
            }
            return png
        }
    }

    fun gpuBusy(): Int = synchronized(lock) {
        try {
            if (!isRunning() || !permissionGranted()) -1
            else ensureService(5_000).gpuBusy()
        } catch (_: Exception) { -1 }
    }

    fun shellFixed(what: Int, arg: String): String = synchronized(lock) {
        try {
            if (!isRunning() || !permissionGranted()) "ERR shizuku not ready"
            else ensureService(5_000).shellFixed(what, arg) ?: "ERR empty"
        } catch (e: Exception) { "ERR " + (e.message ?: e.javaClass.simpleName) }
    }

    fun foregroundPackage(): String = synchronized(lock) {
        if (!isRunning() || !permissionGranted()) return ""
        try { ensureService(5_000).foregroundPackage() ?: "" } catch (_: Exception) { "" }
    }

    private fun ensureService(timeoutMs: Long): IScreenshotService {
        service?.let { existing ->
            val alive = try {
                existing.asBinder().pingBinder()
            } catch (_: Throwable) {
                false
            }
            if (alive) return existing
            service = null
        }
        val latch = CountDownLatch(1)
        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                service = if (binder != null) IScreenshotService.Stub.asInterface(binder) else null
                latch.countDown()
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                service = null
            }
        }
        connection = conn
        Shizuku.bindUserService(userServiceArgs(), conn)
        if (!latch.await(timeoutMs, TimeUnit.MILLISECONDS)) {
            throw IllegalStateException("Shizuku UserService bind timed out")
        }
        return service ?: throw IllegalStateException("Shizuku UserService bind failed")
    }

    fun unbind() {
        synchronized(lock) {
            val conn = connection ?: return
            try {
                Shizuku.unbindUserService(userServiceArgs(), conn, true)
            } catch (_: Throwable) { }
            connection = null
            service = null
        }
    }

    private fun userServiceArgs(): Shizuku.UserServiceArgs =
        Shizuku.UserServiceArgs(
            ComponentName(appContext.packageName, ScreenshotUserService::class.java.name)
        )
            // processNameSuffix is mandatory in API 13.1.5.
            .processNameSuffix("screenshot")
            // daemon=false: do not keep the privileged process alive forever.
            .daemon(false)
            .version(2)
            .tag("matchroom-screenshot")

    companion object {
        const val SHIZUKU_PACKAGE = "moe.shizuku.privileged.api"
        private const val REQUEST_CODE = 1003
        private const val CHUNK_BYTES = 512 * 1024
        private const val MAX_CAPTURE_BYTES = 32 * 1024 * 1024

        @Volatile private var instance: ShizukuBridge? = null
        fun get(context: Context): ShizukuBridge =
            instance ?: synchronized(this) {
                instance ?: ShizukuBridge(context.applicationContext).also { instance = it }
            }
    }
}

/** Chooses the screenshot backend selected in settings. */
object ScreenshotCapture {
    const val SOURCE_ADB = "adb"
    const val SOURCE_SHIZUKU = "shizuku"
    const val SOURCE_AUTO = "auto"

    fun capture(context: Context, source: String): ByteArray = when (source) {
        SOURCE_SHIZUKU -> ShizukuBridge.get(context).screencapPng()
        SOURCE_AUTO -> {
            val shizuku = ShizukuBridge.get(context)
            if (shizuku.isRunning() && shizuku.permissionGranted()) {
                try {
                    shizuku.screencapPng()
                } catch (_: Exception) {
                    AdbBridge.get(context).screencapPng()
                }
            } else {
                AdbBridge.get(context).screencapPng()
            }
        }
        else -> AdbBridge.get(context).screencapPng()
    }

    /** Foreground package via the same route; "" when unknown. */
    fun foregroundPackage(context: Context, source: String): String = try {
        when (source) {
            SOURCE_SHIZUKU -> ShizukuBridge.get(context).foregroundPackage()
            SOURCE_AUTO -> {
                val shizuku = ShizukuBridge.get(context)
                if (shizuku.isRunning() && shizuku.permissionGranted()) {
                    shizuku.foregroundPackage().ifEmpty {
                        AdbBridge.get(context).foregroundPackage()
                    }
                } else AdbBridge.get(context).foregroundPackage()
            }
            else -> AdbBridge.get(context).foregroundPackage()
        }
    } catch (_: Exception) { "" }

    val GAME_PACKAGES = setOf(
        "com.garena.game.fctw",
        "com.tencent.tmgp.speedmobile"
    )
}
