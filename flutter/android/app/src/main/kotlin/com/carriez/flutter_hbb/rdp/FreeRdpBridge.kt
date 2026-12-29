package com.carriez.flutter_hbb.rdp

import android.view.Surface

interface RdpNativeCallback {
    fun onConnectionStateChanged(state: Int, message: String)
    fun onH264Frame(nalu: ByteArray)
    fun onRemoteClipboardText(text: String)
    fun onRemoteImageAvailable(formatId: Int, isPng: Boolean)
    fun onRemoteImageData(data: ByteArray, isPng: Boolean)
    fun onRemoteFileListAvailable(names: Array<String>, sizes: LongArray, isDirs: BooleanArray)
    fun onRemoteFileChunk(streamId: Int, ok: Boolean, data: ByteArray?)
    fun onPointerUpdated(mode: Int, width: Int, height: Int, hotX: Int, hotY: Int, rgba: ByteArray?)
    fun onPointerPosition(x: Int, y: Int)
    fun onDesktopResized(width: Int, height: Int)
}

class FreeRdpBridge(private val callback: RdpNativeCallback) {

    private var nativeHandle: Long = 0L

    companion object {
        const val STATE_DISCONNECTED = 0
        const val STATE_CONNECTING = 1
        const val STATE_CONNECTED = 2
        const val STATE_ERROR = 3

        const val PTR_FLAGS_WHEEL = 0x0200
        const val PTR_FLAGS_HWHEEL = 0x0400

        init {
            System.loadLibrary("rdpcast_jni")
        }
    }

    fun initContext() {
        if (nativeHandle == 0L) {
            nativeHandle = nativeCreateContext(callback)
        }
    }

    fun connect(
        host: String,
        port: Int,
        username: String,
        password: String,
        domain: String,
        gatewayHost: String = "",
        gatewayPort: Int = 443,
        width: Int,
        height: Int,
        dpiScale: Int,
        graphicsMode: Int = 0,
        bandwidthProfile: Int = 0,
        avc420Only: Boolean = false,
        colorDepth: Int = 32,
        fontSmoothing: Boolean = true,
        showWallpaper: Boolean = false,
        fullWindowDrag: Boolean = false,
        menuAnimations: Boolean = false,
        clipboardSync: Boolean = true,
        clipboardScope: Int = 0,
        audioMode: Int = 0,
        audioCapture: Boolean = false,
        nlaEnabled: Boolean = true,
        ignoreCert: Boolean = true,
        isRetry: Boolean = false
    ): Boolean {
        initContext()
        return nativeConnect(
            handle = nativeHandle,
            host = host,
            port = port,
            username = username,
            password = password,
            domain = domain,
            gatewayHost = gatewayHost,
            gatewayPort = gatewayPort,
            width = width,
            height = height,
            dpiScale = dpiScale,
            graphicsMode = graphicsMode,
            bandwidthProfile = bandwidthProfile,
            avc420Only = avc420Only,
            colorDepth = colorDepth,
            fontSmoothing = fontSmoothing,
            showWallpaper = showWallpaper,
            fullWindowDrag = fullWindowDrag,
            menuAnimations = menuAnimations,
            clipboardSync = clipboardSync,
            clipboardScope = clipboardScope,
            audioMode = audioMode,
            audioCapture = audioCapture,
            nlaEnabled = nlaEnabled,
            ignoreCert = ignoreCert,
            isRetry = isRetry
        )
    }

    fun attachSurface(surface: Surface, width: Int, height: Int) {
        if (nativeHandle != 0L) nativeAttachSurface(nativeHandle, surface, width, height)
    }

    fun detachSurface() {
        if (nativeHandle != 0L) nativeDetachSurface(nativeHandle)
    }

    fun updateResolution(width: Int, height: Int, dpiScale: Int) {
        if (nativeHandle != 0L) nativeUpdateResolution(nativeHandle, width, height, dpiScale)
    }

    fun notifyCodecFallback() {
        if (nativeHandle != 0L) nativeNotifyCodecFallback(nativeHandle)
    }

    fun sendMouseEvent(flags: Int, x: Int, y: Int) {
        if (nativeHandle != 0L) nativeSendMouseEvent(nativeHandle, flags, x, y)
    }

    fun sendWheelEvent(horizontal: Boolean, steps: Int, x: Int, y: Int) {
        if (nativeHandle == 0L || steps == 0) return
        val baseFlag = if (horizontal) PTR_FLAGS_HWHEEL else PTR_FLAGS_WHEEL
        val units = (steps * 120).coerceIn(-255, 255)
        val encoded = units and 0x01FF
        nativeSendMouseEvent(nativeHandle, baseFlag or encoded, x, y)
    }

    fun sendKeyEvent(down: Boolean, scanCode: Int, extended: Boolean) {
        if (nativeHandle != 0L) nativeSendKeyEvent(nativeHandle, down, scanCode, extended)
    }

    fun sendUnicodeEvent(down: Boolean, unicodeChar: Int) {
        if (nativeHandle != 0L) nativeSendUnicodeEvent(nativeHandle, down, unicodeChar)
    }

    fun sendTouchEvent(action: Int, pointerId: Int, x: Int, y: Int): Boolean {
        return if (nativeHandle != 0L) nativeSendTouchEvent(nativeHandle, action, pointerId, x, y) else false
    }

    fun sendClipboardText(text: String) {
        if (nativeHandle != 0L) nativeSendClipboardText(nativeHandle, text)
    }

    fun disconnect() {
        if (nativeHandle != 0L) nativeDisconnect(nativeHandle)
    }

    fun release() {
        if (nativeHandle != 0L) {
            nativeDestroyContext(nativeHandle)
            nativeHandle = 0L
        }
    }

    private external fun nativeCreateContext(callback: RdpNativeCallback): Long
    private external fun nativeConnect(
        handle: Long,
        host: String,
        port: Int,
        username: String,
        password: String,
        domain: String,
        gatewayHost: String,
        gatewayPort: Int,
        width: Int,
        height: Int,
        dpiScale: Int,
        graphicsMode: Int,
        bandwidthProfile: Int,
        avc420Only: Boolean,
        colorDepth: Int,
        fontSmoothing: Boolean,
        showWallpaper: Boolean,
        fullWindowDrag: Boolean,
        menuAnimations: Boolean,
        clipboardSync: Boolean,
        clipboardScope: Int,
        audioMode: Int,
        audioCapture: Boolean,
        nlaEnabled: Boolean,
        ignoreCert: Boolean,
        isRetry: Boolean
    ): Boolean

    private external fun nativeAttachSurface(handle: Long, surface: Surface, width: Int, height: Int)
    private external fun nativeDetachSurface(handle: Long)
    private external fun nativeUpdateResolution(handle: Long, width: Int, height: Int, dpiScale: Int)
    private external fun nativeNotifyCodecFallback(handle: Long)
    private external fun nativeSendMouseEvent(handle: Long, flags: Int, x: Int, y: Int)
    private external fun nativeSendKeyEvent(handle: Long, down: Boolean, scanCode: Int, extended: Boolean)
    private external fun nativeSendUnicodeEvent(handle: Long, down: Boolean, unicodeChar: Int)
    private external fun nativeSendTouchEvent(handle: Long, action: Int, pointerId: Int, x: Int, y: Int): Boolean
    private external fun nativeSendClipboardText(handle: Long, text: String)
    private external fun nativeSendClipboardImage(handle: Long, pngBytes: ByteArray)
    private external fun nativeSendClipboardFiles(handle: Long, names: Array<String>, sizes: LongArray, fds: IntArray)
    private external fun nativeRequestRemoteImage(handle: Long, formatId: Int)
    private external fun nativeRequestRemoteFileChunk(handle: Long, streamId: Int, listIndex: Int, offset: Long, length: Int)
    private external fun nativeReleaseRemoteFileLock(handle: Long)
    fun getFrameCount(): Long = nativeGetFrameCount()

    private external fun nativeDisconnect(handle: Long)
    private external fun nativeDestroyContext(handle: Long)
    private external fun nativeGetFrameCount(): Long
}
