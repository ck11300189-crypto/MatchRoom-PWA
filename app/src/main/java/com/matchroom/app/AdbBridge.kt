package com.matchroom.app

import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.Settings
import io.github.muntashirakon.adb.AbsAdbConnectionManager
import io.github.muntashirakon.adb.AdbPairingRequiredException
import io.github.muntashirakon.adb.android.AdbMdns
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.conscrypt.Conscrypt
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.math.BigInteger
import java.net.InetAddress
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.Security
import java.security.cert.Certificate
import java.security.cert.CertificateFactory
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Date
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * On-device ADB client: pairs with this device's own adbd over Android 11+
 * wireless debugging and runs shell commands as the shell user.
 *
 * Only used for screencap (score OCR). All methods block; call from a
 * background thread. See docs/android-native-1.4.0.md.
 */
class AdbBridge private constructor(context: Context) {

    private val appContext = context.applicationContext
    private val lock = Any()
    private val manager: Manager

    enum class State { READY, NEEDS_PAIRING, OFF, UNSUPPORTED, ERROR }

    @Volatile var lastState: State = State.OFF
        private set
    @Volatile var lastError: String? = null
        private set

    init {
        // libadb-android needs the public Conscrypt provider for the TLS 1.3
        // pairing handshake (exported keying material). Without it the library
        // reflects the hidden platform Conscrypt class, which may be blocked.
        try {
            Security.insertProviderAt(Conscrypt.newProvider(), 1)
        } catch (_: Throwable) {
            // Fall back to whatever libadb-android can find on its own.
        }
        manager = Manager(appContext)
    }

    val supported: Boolean get() = Build.VERSION.SDK_INT >= 30
    val isConnected: Boolean get() = try { manager.isConnected } catch (_: Throwable) { false }

    fun wirelessDebuggingOn(): Boolean = try {
        Settings.Global.getInt(appContext.contentResolver, "adb_wifi_enabled", 0) == 1
    } catch (_: Throwable) { false }

    fun developerOptionsIntent(): Intent =
        Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /**
     * Connect to this device's adbd. The connect port changes every session,
     * so it is discovered via mDNS (_adb-tls-connect) by autoConnect().
     */
    fun connect(timeoutMs: Long = 6_000): State {
        if (!supported) return State.UNSUPPORTED.also { lastState = it }
        synchronized(lock) {
            if (isConnected) return State.READY.also { lastState = it }
            // autoConnect discovers adbd via mDNS; after an app restart the
            // connection is gone and some devices filter multicast unless a
            // lock is held (pairing already held one, connect did not), so
            // reconnect silently failed and detection never came back.
            val multicastLock = acquireMulticastLock()
            try {
                val ok = manager.autoConnect(appContext, timeoutMs)
                if (ok || isConnected) {
                    lastError = null
                    return State.READY.also { lastState = it }
                }
            } catch (e: AdbPairingRequiredException) {
                lastError = e.message
                return State.NEEDS_PAIRING.also { lastState = it }
            } catch (e: Exception) {
                lastError = e.message ?: e.javaClass.simpleName
            } finally {
                releaseMulticastLock(multicastLock)
            }
            // mDNS found nothing: fall back to the last manually entered
            // wireless-debugging address, if the user saved one.
            val saved = savedConnectAddress()
            if (saved != null) {
                val state = connectToLocked(saved.first, saved.second)
                if (state == State.READY) return state
            }
            if (lastError == null) {
                lastError = if (wirelessDebuggingOn()) "找不到無線偵錯服務（mDNS），請確認 Wi-Fi 與無線偵錯已開啟"
                    else "無線偵錯未開啟"
            }
            return State.OFF.also { lastState = it }
        }
    }

    /** Manual connect to a user-entered host:port; remembered for reconnect. */
    fun connectManual(host: String, port: Int): State {
        if (!supported) return State.UNSUPPORTED.also { lastState = it }
        if (!isPrivateOrLoopback(host) || port !in 1..65535) {
            lastError = "連線位址不正確"
            return State.ERROR.also { lastState = it }
        }
        synchronized(lock) {
            if (isConnected) return State.READY.also { lastState = it }
            val state = connectToLocked(host.trim(), port)
            if (state == State.READY) saveConnectAddress(host.trim(), port)
            return state
        }
    }

    private fun connectToLocked(host: String, port: Int): State = try {
        val ok = manager.connect(host, port)
        if (ok || isConnected) {
            lastError = null
            State.READY.also { lastState = it }
        } else {
            lastError = "連線 $host:$port 失敗，請確認無線偵錯主畫面的 IP:連接埠"
            State.OFF.also { lastState = it }
        }
    } catch (e: AdbPairingRequiredException) {
        lastError = e.message
        State.NEEDS_PAIRING.also { lastState = it }
    } catch (e: Exception) {
        lastError = e.message ?: e.javaClass.simpleName
        State.OFF.also { lastState = it }
    }

    fun savedConnectAddress(): Pair<String, Int>? {
        val prefs = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val host = prefs.getString(KEY_CONN_HOST, null) ?: return null
        val port = prefs.getInt(KEY_CONN_PORT, -1)
        return if (port in 1..65535) host to port else null
    }

    private fun saveConnectAddress(host: String, port: Int) {
        appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_CONN_HOST, host).putInt(KEY_CONN_PORT, port).apply()
    }

    private fun acquireMulticastLock(): WifiManager.MulticastLock? = try {
        appContext.getSystemService(WifiManager::class.java)
            ?.createMulticastLock("matchroom-adb-mdns")?.apply {
                setReferenceCounted(false)
                acquire()
            }
    } catch (_: Throwable) { null }

    private fun releaseMulticastLock(lock: WifiManager.MulticastLock?) {
        try { if (lock?.isHeld == true) lock.release() } catch (_: Throwable) { }
    }

    /**
     * Pair using the 6-digit code from
     * Developer options > Wireless debugging > Pair device with pairing code.
     * The pairing port is found via mDNS (_adb-tls-pairing) while that dialog
     * is open, so the user only has to type the code.
     */
    fun pairWithCode(code: String, timeoutMs: Long = 12_000): Result<Unit> {
        if (!supported) return Result.failure(IllegalStateException("wireless debugging requires Android 11+"))
        val trimmed = code.trim()
        if (!trimmed.matches(Regex("\\d{6}"))) {
            return Result.failure(IllegalArgumentException("pairing code must be 6 digits"))
        }
        val found = findPairingService(timeoutMs)
            ?: return Result.failure(
                IllegalStateException("pairing service not found; keep the pairing-code dialog open and check Wi-Fi")
            )
        return pair(found.first, found.second, trimmed)
    }

    /** Manual fallback (split-screen): user reads host/port from the dialog. */
    fun pairManual(host: String, port: Int, code: String): Result<Unit> {
        if (!isPrivateOrLoopback(host)) {
            return Result.failure(IllegalArgumentException("only this device / LAN addresses are allowed"))
        }
        if (port !in 1..65535) return Result.failure(IllegalArgumentException("bad port"))
        return pair(host.trim(), port, code.trim())
    }

    private fun pair(host: String, port: Int, code: String): Result<Unit> {
        synchronized(lock) {
            return try {
                if (!manager.pair(host, port, code)) {
                    lastState = State.NEEDS_PAIRING
                    return Result.failure(IllegalStateException("pairing rejected; code may have rotated, reopen the dialog"))
                }
                markPaired()
                // Pairing port != connect port; verify with a real connection.
                val state = connectLockedAfterPair()
                if (state == State.READY) Result.success(Unit)
                else Result.failure(IllegalStateException("paired, but connect failed ($state): ${lastError ?: ""}"))
            } catch (e: Exception) {
                lastError = e.message ?: e.javaClass.simpleName
                Result.failure(e)
            }
        }
    }

    // connect() synchronizes on the same lock; called with lock held it would
    // deadlock only if the lock were non-reentrant. synchronized() in Kotlin
    // compiles to a Java monitor, which is reentrant, so this is safe.
    private fun connectLockedAfterPair(): State = connect(8_000)

    fun disconnect() {
        synchronized(lock) {
            try { manager.disconnect() } catch (_: Throwable) { }
            lastState = State.OFF
        }
    }

    fun hasPairedBefore(): Boolean =
        appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_PAIRED, false)

    private fun markPaired() {
        appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_PAIRED, true).apply()
    }

    /**
     * Capture the screen as PNG bytes.
     *
     * Primary path uses the ADB `exec:` service (no PTY, binary-clean, same
     * mechanism as `adb exec-out screencap -p`). `shell:` would allocate a
     * PTY and corrupt PNG bytes with LF -> CRLF translation.
     * Fallback writes a file on-device and reads it back as base64 text.
     */
    fun screencapPng(): ByteArray {
        synchronized(lock) {
            if (!isConnected) {
                val state = connect(6_000)
                if (state != State.READY) throw IllegalStateException("adb not connected: $state ${lastError ?: ""}")
            }
            try {
                val png = readStreamBytes("exec:screencap -p")
                if (isPng(png)) return png
            } catch (e: Exception) {
                lastError = e.message
            }
            // Fallback: device-side file + base64 (text survives any PTY).
            val path = "/data/local/tmp/matchroom_cap.png"
            execTextLocked("screencap -p $path")
            val b64 = execTextLocked("base64 $path; rm -f $path")
            val png = android.util.Base64.decode(b64, android.util.Base64.DEFAULT)
            if (!isPng(png)) throw IllegalStateException("screencap did not return a PNG (${png.size} bytes)")
            return png
        }
    }

    /** Foreground app package via dumpsys; "" when unknown/not connected. */
    fun foregroundPackage(): String = try {
        if (!isConnected && connect(4_000) != State.READY) ""
        else ScreenshotUserService.parseForegroundPackage(
            execText("dumpsys window windows")
        )
    } catch (_: Exception) { "" }

    /** Run a shell command, return combined stdout text. Diagnostics only. */
    fun execText(command: String): String = synchronized(lock) { execTextLocked(command) }

    private fun execTextLocked(command: String): String {
        if (!isConnected) {
            val state = connect(6_000)
            if (state != State.READY) throw IllegalStateException("adb not connected: $state")
        }
        return readStreamBytes("exec:$command").toString(Charsets.UTF_8)
    }

    private fun readStreamBytes(service: String): ByteArray {
        manager.openStream(service).use { stream ->
            val input = stream.openInputStream()
            val out = ByteArrayOutputStream()
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                out.write(buf, 0, n)
                if (out.size() > MAX_CAPTURE_BYTES) throw IllegalStateException("capture too large")
            }
            return out.toByteArray()
        }
    }

    private fun findPairingService(timeoutMs: Long): Pair<String, Int>? {
        val latch = CountDownLatch(1)
        val hostRef = AtomicReference<InetAddress?>(null)
        val portRef = AtomicInteger(-1)
        val mdns = AdbMdns(appContext, AdbMdns.SERVICE_TYPE_TLS_PAIRING) { address, port ->
            if (address != null && port > 0) {
                hostRef.set(address)
                portRef.set(port)
                latch.countDown()
            }
        }
        val multicastLock = acquireMulticastLock()
        try {
            mdns.start()
            latch.await(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            try { mdns.stop() } catch (_: Throwable) { }
            releaseMulticastLock(multicastLock)
        }
        val host = hostRef.get()?.hostAddress ?: return null
        val port = portRef.get()
        return if (port > 0) host to port else null
    }

    fun stateJson(): JSONObject = JSONObject().apply {
        put("supported", supported)
        put("sdkInt", Build.VERSION.SDK_INT)
        put("state", lastState.name)
        put("connected", isConnected)
        put("wirelessDebuggingOn", wirelessDebuggingOn())
        put("pairedBefore", hasPairedBefore())
        put("savedAddress", savedConnectAddress()?.let { "${it.first}:${it.second}" } ?: JSONObject.NULL)
        put("lastError", lastError ?: JSONObject.NULL)
    }

    private fun isPng(bytes: ByteArray): Boolean =
        bytes.size > 8 &&
            bytes[0] == 0x89.toByte() && bytes[1] == 'P'.code.toByte() &&
            bytes[2] == 'N'.code.toByte() && bytes[3] == 'G'.code.toByte()

    private fun isPrivateOrLoopback(host: String): Boolean = try {
        val addr = InetAddress.getByName(host)
        addr.isLoopbackAddress || addr.isSiteLocalAddress || addr.isLinkLocalAddress
    } catch (_: Exception) { false }

    /**
     * ADB identity: RSA-2048 key + self-signed cert, generated once and kept
     * in app-private storage. Pairing registers the public key with adbd;
     * later connections authenticate with it. Deleting app data (or revoking
     * in Developer options) requires pairing again.
     */
    private class Manager(context: Context) : AbsAdbConnectionManager() {
        private val dir = File(context.filesDir, "adb_matchroom").apply { mkdirs() }
        private val keyFile = File(dir, "key.pk8")
        private val certFile = File(dir, "cert.der")
        private val privateKey: PrivateKey
        private val certificate: Certificate

        init {
            setApi(Build.VERSION.SDK_INT)
            setTimeout(10, TimeUnit.SECONDS)
            if (!keyFile.exists() || !certFile.exists()) generate()
            privateKey = KeyFactory.getInstance("RSA")
                .generatePrivate(PKCS8EncodedKeySpec(keyFile.readBytes()))
            certificate = certFile.inputStream().use {
                CertificateFactory.getInstance("X.509").generateCertificate(it)
            }
        }

        private fun generate() {
            val pair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
            val name = X500Name("CN=MatchRoom")
            val now = System.currentTimeMillis()
            val holder = JcaX509v3CertificateBuilder(
                name,
                BigInteger.valueOf(now),
                Date(now - 86_400_000L),
                Date(now + 30L * 365 * 86_400_000L),
                name,
                pair.public
            ).build(JcaContentSignerBuilder("SHA256withRSA").build(pair.private))
            val cert = JcaX509CertificateConverter().getCertificate(holder)
            keyFile.writeBytes(pair.private.encoded)
            certFile.writeBytes(cert.encoded)
        }

        override fun getPrivateKey(): PrivateKey = privateKey
        override fun getCertificate(): Certificate = certificate
        override fun getDeviceName(): String = "MatchRoom"
    }

    companion object {
        private const val PREFS = "matchroom_native"
        private const val KEY_PAIRED = "adb_paired"
        private const val KEY_CONN_HOST = "adb_conn_host"
        private const val KEY_CONN_PORT = "adb_conn_port"
        private const val MAX_CAPTURE_BYTES = 32 * 1024 * 1024

        @Volatile private var instance: AdbBridge? = null

        fun get(context: Context): AdbBridge =
            instance ?: synchronized(this) {
                instance ?: AdbBridge(context.applicationContext).also { instance = it }
            }
    }
}
