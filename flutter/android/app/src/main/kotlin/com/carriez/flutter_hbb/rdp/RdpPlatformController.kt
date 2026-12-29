package com.carriez.flutter_hbb.rdp

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.Executors

class RdpPlatformController(
    private val context: Context,
    flutterEngine: FlutterEngine
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "RdpPlatformController"
        const val CHANNEL_NAME = "rdp_channel"
    }

    private val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
    private val textureRegistry: TextureRegistry = flutterEngine.renderer
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    @Volatile private var bridge: FreeRdpBridge? = null
    @Volatile private var aviProxy: AviRdpLocalProxy? = null
    private var surfaceProducer: TextureRegistry.SurfaceProducer? = null
    private var envInitialized = false

    private inner class ScopedBridgeCallback : RdpNativeCallback {
        @Volatile var owner: FreeRdpBridge? = null
        private fun isActive(): Boolean {
            val o = owner
            return o != null && bridge === o
        }

        override fun onConnectionStateChanged(state: Int, message: String) {
            if (!isActive()) {
                Log.i("RDP_PERF", "[RDP_PERF] stage=KT_STATE_CB_IGNORED_STALE state=$state msg=$message")
                return
            }
            val elapsedMs = if (perfConnectStartNs > 0L) (System.nanoTime() - perfConnectStartNs) / 1_000_000L else -1L
            Log.i("RDP_PERF", "[RDP_PERF] stage=KT_STATE_CB t_ms=$elapsedMs state=$state msg=$message")
            val fullMsg = if (state == 3) {
                val aviErr = aviProxy?.lastError
                if (!aviErr.isNullOrEmpty()) "$message\n[AVI: $aviErr]" else message
            } else {
                message
            }
            mainHandler.post {
                if (!isActive()) return@post
                channel.invokeMethod("onStateChanged", mapOf("state" to state, "message" to fullMsg))
            }
        }

        override fun onH264Frame(nalu: ByteArray) {}

        override fun onRemoteClipboardText(text: String) {
            if (!isActive()) return
            mainHandler.post {
                if (!isActive()) return@post
                channel.invokeMethod("onRemoteClipboardText", mapOf("text" to text))
            }
        }

        override fun onRemoteImageAvailable(formatId: Int, isPng: Boolean) {}
        override fun onRemoteImageData(data: ByteArray, isPng: Boolean) {}
        override fun onRemoteFileListAvailable(names: Array<String>, sizes: LongArray, isDirs: BooleanArray) {}
        override fun onRemoteFileChunk(streamId: Int, ok: Boolean, data: ByteArray?) {}

        override fun onPointerUpdated(mode: Int, width: Int, height: Int, hotX: Int, hotY: Int, rgba: ByteArray?) {
            if (!isActive()) return
            mainHandler.post {
                if (!isActive()) return@post
                channel.invokeMethod(
                    "onPointerUpdated",
                    mapOf("mode" to mode, "width" to width, "height" to height, "hotX" to hotX, "hotY" to hotY, "rgba" to rgba)
                )
            }
        }

        override fun onPointerPosition(x: Int, y: Int) {
            if (!isActive()) return
            mainHandler.post {
                if (!isActive()) return@post
                channel.invokeMethod("onPointerPosition", mapOf("x" to x, "y" to y))
            }
        }

        override fun onDesktopResized(width: Int, height: Int) {
            if (!isActive()) return
            mainHandler.post {
                if (!isActive()) return@post
                if (width > 0 && height > 0) {
                    surfaceProducer?.let { producer ->
                        if (producer.width != width || producer.height != height) {
                            producer.setSize(width, height)
                            bridge?.attachSurface(producer.surface, width, height)
                        }
                    }
                }
                channel.invokeMethod("onDesktopResized", mapOf("width" to width, "height" to height))
            }
        }
    }

    @Volatile private var activeTargetHost: String = ""
    @Volatile private var activeTargetPort: Int = 3389
    @Volatile private var lastRttMs: Int = -1
    @Volatile private var lastRttProbeMs: Long = 0L
    private var lastStatsTimeMs: Long = 0L
    @Volatile private var perfConnectStartNs: Long = 0L
    private var lastFrameCount: Long = 0L
    private var lastRxBytes: Long = -1L
    private val rttExecutor = Executors.newSingleThreadExecutor()

    init {
        channel.setMethodCallHandler(this)
    }

    private fun ensureNativeEnv() {
        if (envInitialized) return
        envInitialized = true
        try {
            android.system.Os.setenv("HOME", context.filesDir.absolutePath, true)
            android.system.Os.setenv("XDG_CONFIG_HOME", context.filesDir.absolutePath, true)
            android.system.Os.setenv("XDG_DATA_HOME", context.filesDir.absolutePath, true)
            android.system.Os.setenv("XDG_CACHE_HOME", context.cacheDir.absolutePath, true)
            android.system.Os.setenv("WLOG_APPENDER", "ANDROID", true)

            val opensslConf = File(context.filesDir, "openssl_rdp.cnf")
            opensslConf.writeText(
                """
                openssl_conf = openssl_init

                [openssl_init]
                providers = provider_sect

                [provider_sect]
                default = default_sect
                legacy = legacy_sect

                [default_sect]
                activate = 1

                [legacy_sect]
                activate = 1
                """.trimIndent() + "\n"
            )
            android.system.Os.setenv("OPENSSL_CONF", opensslConf.absolutePath, true)
            android.system.Os.setenv("OPENSSL_MODULES", context.applicationInfo.nativeLibraryDir, true)
        } catch (e: Exception) {
            Log.w(TAG, "ensureNativeEnv warning: ${e.message}")
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "connect" -> handleConnect(call, result)
            "disconnect" -> {
                handleDisconnect()
                result.success(null)
            }
            "updateResolution" -> {
                val width = (call.argument<Int>("width") ?: 1920).coerceIn(640, 4096) / 4 * 4
                val height = (call.argument<Int>("height") ?: 1080).coerceIn(480, 2560) / 4 * 4
                val dpiScale = (call.argument<Int>("dpiScale") ?: 200).coerceIn(100, 500)
                surfaceProducer?.let { producer ->
                    if (producer.width != width || producer.height != height) {
                        producer.setSize(width, height)
                        bridge?.attachSurface(producer.surface, width, height)
                    }
                }
                bridge?.updateResolution(width, height, dpiScale)
                result.success(null)
            }
            "sendMouseEvent" -> {
                val flags = call.argument<Int>("flags") ?: 0
                val x = call.argument<Int>("x") ?: 0
                val y = call.argument<Int>("y") ?: 0
                bridge?.sendMouseEvent(flags, x, y)
                result.success(null)
            }
            "sendWheelEvent" -> {
                val horizontal = call.argument<Boolean>("horizontal") ?: false
                val steps = call.argument<Int>("steps") ?: 0
                val x = call.argument<Int>("x") ?: 0
                val y = call.argument<Int>("y") ?: 0
                bridge?.sendWheelEvent(horizontal, steps, x, y)
                result.success(null)
            }
            "sendKeyEvent" -> {
                val down = call.argument<Boolean>("down") ?: true
                val scanCode = call.argument<Int>("scanCode") ?: 0
                val extended = call.argument<Boolean>("extended") ?: false
                bridge?.sendKeyEvent(down, scanCode, extended)
                result.success(null)
            }
            "sendUnicodeEvent" -> {
                val down = call.argument<Boolean>("down") ?: true
                val unicodeChar = call.argument<Int>("unicodeChar") ?: 0
                bridge?.sendUnicodeEvent(down, unicodeChar)
                result.success(null)
            }
            "sendClipboardText" -> {
                val text = call.argument<String>("text") ?: ""
                bridge?.sendClipboardText(text)
                result.success(null)
            }
            "getStats" -> {
                val now = System.currentTimeMillis()
                val curFrames = try { bridge?.getFrameCount() ?: 0L } catch (_: Throwable) { 0L }
                val curRx = try {
                    android.net.TrafficStats.getUidRxBytes(android.os.Process.myUid())
                } catch (_: Throwable) { -1L }

                var fps = 0
                var rxBps = 0L
                if (lastStatsTimeMs > 0L && now > lastStatsTimeMs) {
                    val dtMs = (now - lastStatsTimeMs).coerceAtLeast(100L)
                    val df = (curFrames - lastFrameCount).coerceAtLeast(0L)
                    fps = ((df * 1000L + dtMs / 2L) / dtMs).toInt()
                    if (curRx >= 0L && lastRxBytes >= 0L && curRx >= lastRxBytes) {
                        rxBps = ((curRx - lastRxBytes) * 1000L) / dtMs
                    }
                }
                lastStatsTimeMs = now
                lastFrameCount = curFrames
                lastRxBytes = curRx

                val host = activeTargetHost
                val port = activeTargetPort
                if (host.isNotEmpty() && now - lastRttProbeMs >= 2000L) {
                    lastRttProbeMs = now
                    rttExecutor.execute {
                        try {
                            val t0 = System.nanoTime()
                            java.net.Socket().use { s ->
                                s.connect(java.net.InetSocketAddress(host, port), 1500)
                            }
                            lastRttMs = ((System.nanoTime() - t0) / 1_000_000L).toInt().coerceAtLeast(1)
                        } catch (_: Throwable) {
                            // Keep previous RTT if transient probe fails
                        }
                    }
                }

                result.success(
                    mapOf(
                        "fps" to fps,
                        "rxBytesPerSec" to rxBps,
                        "rttMs" to lastRttMs
                    )
                )
            }
            "requestMicPermission" -> {
                val granted = ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.RECORD_AUDIO
                ) == PackageManager.PERMISSION_GRANTED
                if (!granted && context is Activity) {
                    ActivityCompat.requestPermissions(
                        context,
                        arrayOf(Manifest.permission.RECORD_AUDIO),
                        20261
                    )
                }
                result.success(granted)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleConnect(call: MethodCall, result: MethodChannel.Result) {
        handleDisconnect()
        ensureNativeEnv()

        val rawHost = (call.argument<String>("host") ?: "").trim()
        val rawPort = call.argument<Int>("port") ?: 3389
        val username = call.argument<String>("username") ?: ""
        val password = call.argument<String>("password") ?: ""
        val domain = call.argument<String>("domain") ?: ""
        val useDnsTxt = call.argument<Boolean>("useDnsTxt") ?: false
        val useAviTunnel = call.argument<Boolean>("useAviTunnel") ?: false
        val rdpInnerPort = call.argument<Int>("rdpInnerPort") ?: 3389
        val width = ((call.argument<Int>("width") ?: 1920).coerceIn(640, 4096) / 4) * 4
        val height = ((call.argument<Int>("height") ?: 1080).coerceIn(480, 2560) / 4) * 4
        val dpiScale = (call.argument<Int>("dpiScale") ?: 200).coerceIn(100, 500)
        val graphicsMode = call.argument<Int>("graphicsMode") ?: 0
        val bandwidthProfile = call.argument<Int>("bandwidthProfile") ?: 0
        val clipboardSync = call.argument<Boolean>("clipboardSync") ?: true
        val wantAudioCapture = call.argument<Boolean>("audioCapture") ?: false
        val hasMicPerm = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
        if (wantAudioCapture && !hasMicPerm && context is Activity) {
            ActivityCompat.requestPermissions(
                context,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                20261
            )
        }
        val audioCapture = wantAudioCapture && hasMicPerm
        val nlaEnabled = call.argument<Boolean>("nlaEnabled") ?: true
        val ignoreCert = call.argument<Boolean>("ignoreCert") ?: true
        val isRetry = call.argument<Boolean>("isRetry") ?: false

        try {
            perfConnectStartNs = System.nanoTime()
            Log.i("RDP_PERF", "[RDP_PERF] stage=KT_HANDLE_CONNECT_ENTER host=$rawHost port=$rawPort useDnsTxt=$useDnsTxt useAvi=$useAviTunnel size=${width}x$height dpi=$dpiScale gfx=$graphicsMode nla=$nlaEnabled isRetry=$isRetry")
            val producer = textureRegistry.createSurfaceProducer()
            producer.setSize(width, height)
            val surface = producer.surface
            surfaceProducer = producer

            val scopedCb = ScopedBridgeCallback()
            val b = FreeRdpBridge(scopedCb)
            scopedCb.owner = b
            bridge = b
            b.initContext()
            b.attachSurface(surface, width, height)
            val initMs = (System.nanoTime() - perfConnectStartNs) / 1_000_000L
            Log.i("RDP_PERF", "[RDP_PERF] stage=KT_SURFACE_AND_CTX_READY t_ms=$initMs")

            val textureId = producer.id()
            result.success(mapOf("textureId" to textureId, "width" to width, "height" to height))

            fun startFreeRdpConnect(targetHost: String, targetPort: Int) {
                activeTargetHost = targetHost
                activeTargetPort = targetPort
                lastRttMs = -1
                lastRttProbeMs = 0L
                lastStatsTimeMs = 0L
                var connectHost = targetHost
                var connectPort = targetPort
                if (useAviTunnel) {
                    val proxy = AviRdpLocalProxy(
                        remoteHost = targetHost,
                        remotePort = targetPort,
                        remoteRdpPort = rdpInnerPort
                    )
                    val localPort = proxy.start()
                    aviProxy = proxy
                    connectHost = "127.0.0.1"
                    connectPort = localPort
                    scopedCb.onConnectionStateChanged(
                        FreeRdpBridge.STATE_CONNECTING,
                        "已建立伪装 AVI 通道 ($targetHost:$targetPort)，正在连接 RDP..."
                    )
                }
                val tBefore = (System.nanoTime() - perfConnectStartNs) / 1_000_000L
                Log.i("RDP_PERF", "[RDP_PERF] stage=KT_NATIVE_CONNECT_CALL t_ms=$tBefore host=$connectHost port=$connectPort")
                b.connect(
                    host = connectHost,
                    port = connectPort,
                    username = username,
                    password = password,
                    domain = domain,
                    width = width,
                    height = height,
                    dpiScale = dpiScale,
                    graphicsMode = graphicsMode,
                    bandwidthProfile = bandwidthProfile,
                    clipboardSync = clipboardSync,
                    audioCapture = audioCapture,
                    nlaEnabled = nlaEnabled,
                    ignoreCert = ignoreCert,
                    isRetry = isRetry
                )
                val tAfter = (System.nanoTime() - perfConnectStartNs) / 1_000_000L
                Log.i("RDP_PERF", "[RDP_PERF] stage=KT_NATIVE_CONNECT_RETURNED t_ms=$tAfter dt_ms=${tAfter - tBefore}")
            }

            if (useDnsTxt) {
                val tDnsStart = (System.nanoTime() - perfConnectStartNs) / 1_000_000L
                Log.i("RDP_PERF", "[RDP_PERF] stage=KT_DNS_TXT_START t_ms=$tDnsStart host=$rawHost")
                scopedCb.onConnectionStateChanged(FreeRdpBridge.STATE_CONNECTING, "正在解析 DNS TXT: $rawHost ...")
                ioExecutor.execute {
                    val resolved = DnsTxtResolver.resolveEndpointBlocking(rawHost)
                    val tDnsDone = (System.nanoTime() - perfConnectStartNs) / 1_000_000L
                    resolved.onSuccess { (ip, port) ->
                        Log.i("RDP_PERF", "[RDP_PERF] stage=KT_DNS_TXT_DONE t_ms=$tDnsDone ok=true ip=$ip port=$port")
                        if (bridge !== b) return@onSuccess
                        scopedCb.onConnectionStateChanged(
                            FreeRdpBridge.STATE_CONNECTING,
                            "已解析 $ip:$port，正在连接..."
                        )
                        startFreeRdpConnect(ip, port)
                    }.onFailure { err ->
                        Log.i("RDP_PERF", "[RDP_PERF] stage=KT_DNS_TXT_DONE t_ms=$tDnsDone ok=false err=${err.message}")
                        if (bridge !== b) return@onFailure
                        scopedCb.onConnectionStateChanged(
                            FreeRdpBridge.STATE_ERROR,
                            err.message ?: "DNS TXT 解析失败"
                        )
                    }
                }
            } else {
                startFreeRdpConnect(rawHost, rawPort)
            }
        } catch (e: Throwable) {
            Log.e(TAG, "RDP connect init failed", e)
            handleDisconnect()
            result.error("RDP_INIT_ERROR", e.message ?: e.toString(), null)
        }
    }

    private fun handleDisconnect() {
        val b = bridge
        bridge = null
        val proxy = aviProxy
        aviProxy = null
        val prod = surfaceProducer
        surfaceProducer = null
        try {
            b?.detachSurface()
        } catch (e: Throwable) {
            Log.w(TAG, "bridge detachSurface error: ${e.message}")
        }
        try {
            prod?.release()
        } catch (_: Throwable) {
        }
        // Run native disconnect/join + proxy stop off the Android main thread so
        // cancelling a stalled freerdp_connect() can never trigger an ANR.
        if (b != null || proxy != null) {
            Thread({
                try {
                    proxy?.stop()
                } catch (_: Throwable) {
                }
                try {
                    b?.disconnect()
                    b?.release()
                } catch (e: Throwable) {
                    Log.w(TAG, "bridge cleanup error: ${e.message}")
                }
            }, "rdp-disconnect-cleanup").start()
        }
    }

    fun dispose() {
        handleDisconnect()
        channel.setMethodCallHandler(null)
        ioExecutor.shutdownNow()
    }
}
