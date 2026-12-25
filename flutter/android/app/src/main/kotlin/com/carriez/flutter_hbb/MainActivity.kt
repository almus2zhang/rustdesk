package com.carriez.flutter_hbb

/**
 * Handle events from flutter
 * Request MediaProjection permission
 *
 * Inspired by [droidVNC-NG] https://github.com/bk138/droidVNC-NG
 */

import ffi.FFI
import java.io.File

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.ClipboardManager
import android.os.Bundle
import android.os.Build
import android.os.IBinder
import android.util.Log
import android.hardware.usb.UsbManager
import android.hardware.usb.UsbAccessory
import android.content.BroadcastReceiver
import android.content.IntentFilter
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.media.MediaCodecInfo
import android.media.MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface
import android.media.MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.wifi.WifiManager
import android.util.DisplayMetrics
import androidx.annotation.RequiresApi
import androidx.core.content.FileProvider
import org.json.JSONArray
import org.json.JSONObject
import com.hjq.permissions.XXPermissions
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.view.View
import android.view.ViewGroup
import android.view.SurfaceView
import android.view.SurfaceHolder
import android.widget.FrameLayout
import android.widget.ImageButton
import android.graphics.Color
import android.view.Gravity
import android.widget.ImageView
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.view.MotionEvent
import com.carriez.flutter_hbb.rdp.RdpPlatformController
import kotlin.concurrent.thread


class MainActivity : FlutterActivity() {
    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val action = intent?.action
            if (action == UsbManager.ACTION_USB_ACCESSORY_DETACHED) {
                Log.i(logTag, "USB Accessory Detached")
                aoaProxyServer?.stop()
                aoaProxyServer = null
                activity.runOnUiThread {
                    flutterMethodChannel?.invokeMethod("on_usb_accessory_detached", null)
                }
            }
        }
    }

        private var aoaProxyServer: AoaProxyServer? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    companion object {
        var flutterMethodChannel: MethodChannel? = null
        private var _rdClipboardManager: RdClipboardManager? = null
        val rdClipboardManager: RdClipboardManager?
            get() = _rdClipboardManager;
        var pendingUsbAttachMap: Map<String, String>? = null
        var pendingShareFiles: List<String>? = null
    }

    private val channelTag = "mChannel"
    private val logTag = "mMainActivity"
    private var mainService: MainService? = null

    private var pureSurfaceView: SurfaceView? = null
    private var pureExitButton: ImageButton? = null
    private var rdpController: RdpPlatformController? = null

    private fun findFlutterView(view: View): View? {
        if (view.javaClass.name.contains("FlutterView")) return view
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                val child = view.getChildAt(i)
                val found = findFlutterView(child)
                if (found != null) return found
            }
        }
        return null
    }

    private fun showPureDisplaySurface(width: Int, height: Int) {
        if (pureSurfaceView != null) return
        activity.runOnUiThread {
            try {
                val surfaceView = SurfaceView(this)
                pureSurfaceView = surfaceView
                surfaceView.setZOrderMediaOverlay(true)
                surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) {
                        Log.i(logTag, "PureDisplay Surface created: ${holder.surface}")
                        FFI.registerUsbSurface(holder.surface, width, height)
                    }
                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) {
                        Log.i(logTag, "PureDisplay Surface changed: ${w}x${h}")
                    }
                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        Log.i(logTag, "PureDisplay Surface destroyed")
                        FFI.unregisterUsbSurface()
                    }
                })

                var isDispatchingTouch = false
                surfaceView.setOnTouchListener { _, event ->
                    if (isDispatchingTouch) return@setOnTouchListener false
                    val fv = findFlutterView(window.decorView) ?: findViewById(android.R.id.content)
                    if (fv != null) {
                        isDispatchingTouch = true
                        try {
                            fv.dispatchTouchEvent(event)
                        } finally {
                            isDispatchingTouch = false
                        }
                    } else {
                        false
                    }
                }

                surfaceView.setOnGenericMotionListener { _, event ->
                    val fv = findFlutterView(window.decorView) ?: findViewById(android.R.id.content)
                    fv?.dispatchGenericMotionEvent(event) ?: false
                }

                val rootLayout = window.decorView as? FrameLayout
                if (rootLayout != null) {
                    val dm = resources.displayMetrics
                    val screenW = dm.widthPixels
                    val screenH = dm.heightPixels

                    val videoW = if (width > 0) width else 1920
                    val videoH = if (height > 0) height else 1080

                    val screenRatio = screenW.toFloat() / screenH.toFloat()
                    val videoRatio = videoW.toFloat() / videoH.toFloat()

                    val targetW: Int
                    val targetH: Int
                    if (screenRatio > videoRatio) {
                        targetH = screenH
                        targetW = (screenH * videoRatio).toInt()
                    } else {
                        targetW = screenW
                        targetH = (screenW / videoRatio).toInt()
                    }

                    val lp = FrameLayout.LayoutParams(targetW, targetH).apply {
                        gravity = Gravity.CENTER
                    }
                    rootLayout.addView(surfaceView, lp)


                    val btn = ImageButton(this).apply {
                        setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
                        setBackgroundColor(Color.parseColor("#80000000"))
                        setPadding(24, 24, 24, 24)
                        setOnClickListener {
                            hidePureDisplaySurface()
                            flutterMethodChannel?.invokeMethod("on_exit_direct_surface", null)
                        }
                    }
                    pureExitButton = btn
                    val btnLp = FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.WRAP_CONTENT,
                        FrameLayout.LayoutParams.WRAP_CONTENT
                    ).apply {
                        gravity = Gravity.TOP or Gravity.END
                        topMargin = 40
                        rightMargin = 40
                    }
                    rootLayout.addView(btn, btnLp)
                    Log.i(logTag, "showPureDisplaySurface attached successfully")
                }
            } catch (e: Exception) {
                Log.e(logTag, "showPureDisplaySurface error", e)
            }
        }
    }

    private fun hidePureDisplaySurface() {
        activity.runOnUiThread {
            try {
                FFI.unregisterUsbSurface()
                val rootLayout = window.decorView as? FrameLayout
                pureSurfaceView?.let {
                    rootLayout?.removeView(it)
                    pureSurfaceView = null
                }
                pureExitButton?.let {
                    rootLayout?.removeView(it)
                    pureExitButton = null
                }
                Log.i(logTag, "hidePureDisplaySurface detached successfully")
            } catch (e: Exception) {
                Log.e(logTag, "hidePureDisplaySurface error", e)
            }
        }
    }

    private var isAudioStart = false
    private val audioRecordHandle = AudioRecordHandle(this, { false }, { isAudioStart })

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (MainService.isReady) {
            Intent(activity, MainService::class.java).also {
                bindService(it, serviceConnection, Context.BIND_AUTO_CREATE)
            }
        }
        flutterMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelTag
        )
        initFlutterChannel(flutterMethodChannel!!)
        rdpController?.dispose()
        rdpController = RdpPlatformController(this, flutterEngine)
        pendingUsbAttachMap?.let {
            val map = it
            pendingUsbAttachMap = null
            activity.runOnUiThread {
                flutterMethodChannel?.invokeMethod("on_usb_accessory_attached", map)
            }
        }
        pendingShareFiles?.let {
            val files = it
            pendingShareFiles = null
            activity.runOnUiThread {
                flutterMethodChannel?.invokeMethod("on_share_files", files)
            }
        }
        thread {
            try {
                setCodecInfo()
            } catch (e: Exception) {
                Log.e("MainActivity", "Failed to setCodecInfo: ${e.message}", e)
            }
        }
    }

    // Android filters out inbound UDP broadcasts unless the app holds a
    // MulticastLock. Without it the LAN discovery listener on port 21119
    // never sees pings or secondary display invites.
    private fun acquireMulticastLock() {
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (wifi == null) {
                Log.w(logTag, "WifiManager unavailable; LAN broadcasts may be filtered")
                return
            }
            multicastLock = wifi.createMulticastLock("rustdesk_lan_discovery").apply {
                setReferenceCounted(true)
                acquire()
            }
            Log.i(logTag, "WiFi multicast lock acquired for LAN discovery")
        } catch (e: Exception) {
            Log.w(logTag, "Failed to acquire WiFi multicast lock: $e")
        }
    }

    private fun setHighRefreshRate() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                val d = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                }
                val modes = d?.supportedModes
                if (!modes.isNullOrEmpty()) {
                    var bestMode = modes[0]
                    for (mode in modes) {
                        if (mode.refreshRate > bestMode.refreshRate) {
                            bestMode = mode
                        }
                    }
                    val lp = window.attributes
                    lp.preferredDisplayModeId = bestMode.modeId
                    window.attributes = lp
                    Log.i(logTag, "Set preferredDisplayModeId to ${bestMode.modeId} (${bestMode.refreshRate} Hz)")
                }
            } catch (e: Exception) {
                Log.w(logTag, "Failed to set high refresh rate: $e")
            }
        }
    }

    private fun updateSystemGestureExclusion() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val decorView = window.decorView
            decorView.post {
                val width = decorView.width
                val height = decorView.height
                if (width > 0 && height > 0) {
                    val density = resources.displayMetrics.density
                    val edgeWidth = (36 * density).toInt().coerceAtMost(width / 4)
                    val bottomHeight = (48 * density).toInt().coerceAtMost(height / 4)

                    val rects = mutableListOf<android.graphics.Rect>()
                    rects.add(android.graphics.Rect(0, 0, edgeWidth, height))
                    rects.add(android.graphics.Rect(width - edgeWidth, 0, width, height))
                    rects.add(android.graphics.Rect(0, height - bottomHeight, width, height))
                    try {
                        decorView.systemGestureExclusionRects = rects
                    } catch (e: Exception) {
                        Log.w(logTag, "Failed to set systemGestureExclusionRects: $e")
                    }
                }
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            updateSystemGestureExclusion()
        }
    }

    override fun onResume() {
        super.onResume()
        setHighRefreshRate()
        updateSystemGestureExclusion()
        val inputPer = InputService.isOpen
        activity.runOnUiThread {
            flutterMethodChannel?.invokeMethod(
                "on_state_changed",
                mapOf("name" to "input", "value" to inputPer.toString())
            )
        }
    }

    private fun requestMediaProjection() {
        val intent = Intent(this, PermissionRequestTransparentActivity::class.java).apply {
            action = ACT_REQUEST_MEDIA_PROJECTION
        }
        startActivityForResult(intent, REQ_INVOKE_PERMISSION_ACTIVITY_MEDIA_PROJECTION)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_INVOKE_PERMISSION_ACTIVITY_MEDIA_PROJECTION && resultCode == RES_FAILED) {
            flutterMethodChannel?.invokeMethod("on_media_projection_canceled", null)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setHighRefreshRate()
        acquireMulticastLock()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.decorView.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                updateSystemGestureExclusion()
            }
        }
        if (_rdClipboardManager == null) {
            _rdClipboardManager = RdClipboardManager(getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager)
            FFI.setClipboardManager(_rdClipboardManager!!)
        }
        handleUsbIntent(intent)
        handleShareIntent(intent)
        val filter = IntentFilter(UsbManager.ACTION_USB_ACCESSORY_DETACHED)
        registerReceiver(usbReceiver, filter)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleUsbIntent(intent)
        handleShareIntent(intent)
    }

    private fun copyUriToShareCache(uri: android.net.Uri): String? {
        return try {
            val dir = File(cacheDir, "share_incoming")
            if (!dir.exists()) dir.mkdirs()
            var fileName: String? = null
            contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) fileName = cursor.getString(idx)
                }
            }
            if (fileName.isNullOrBlank()) {
                fileName = uri.lastPathSegment?.substringAfterLast('/') ?: "shared_${System.currentTimeMillis()}"
            }
            val safeName = fileName!!.replace(Regex("[\\\\/:*?\"<>|]"), "_")
            val destFile = File(dir, safeName)
            contentResolver.openInputStream(uri)?.use { input ->
                destFile.outputStream().use { output ->
                    input.copyTo(output)
                }
            } ?: return null
            destFile.absolutePath
        } catch (e: Exception) {
            Log.e(logTag, "copyUriToShareCache failed: ${e.message}")
            null
        }
    }

    private fun handleShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        thread {
            val paths = mutableListOf<String>()
            if (action == Intent.ACTION_SEND) {
                val uri = intent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM)
                if (uri != null) {
                    copyUriToShareCache(uri)?.let { paths.add(it) }
                } else {
                    val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                    if (!text.isNullOrEmpty()) {
                        try {
                            val dir = File(cacheDir, "share_incoming")
                            if (!dir.exists()) dir.mkdirs()
                            val txtFile = File(dir, "shared_${System.currentTimeMillis()}.txt")
                            txtFile.writeText(text)
                            paths.add(txtFile.absolutePath)
                        } catch (e: Exception) {
                            Log.e(logTag, "write shared text failed: ${e.message}")
                        }
                    }
                }
            } else {
                val uris = intent.getParcelableArrayListExtra<android.net.Uri>(Intent.EXTRA_STREAM)
                uris?.forEach { uri ->
                    copyUriToShareCache(uri)?.let { paths.add(it) }
                }
            }
            if (paths.isNotEmpty()) {
                if (flutterMethodChannel != null) {
                    activity.runOnUiThread {
                        flutterMethodChannel?.invokeMethod("on_share_files", paths)
                    }
                } else {
                    pendingShareFiles = paths
                }
            }
        }
    }

    private fun handleUsbIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action == UsbManager.ACTION_USB_ACCESSORY_ATTACHED || action == "com.rustdesk.ACTION_USB_DISPLAY") {
            val accessory = intent.getParcelableExtra<UsbAccessory>(UsbManager.EXTRA_ACCESSORY)
            val model = accessory?.model ?: "RustDeskDisplay"
            val port = intent.getStringExtra("port") ?: "21118"
            Log.i(logTag, "USB Accessory Attached: $model, target port: $port")

            if (accessory != null) {
                val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
                aoaProxyServer?.stop()
                val targetPort = port.toIntOrNull() ?: 21118
                aoaProxyServer = AoaProxyServer(usbManager, accessory).apply {
                    start(targetPort)
                }
            }

            val map = mapOf("model" to model, "port" to port)
            if (flutterMethodChannel != null) {
                activity.runOnUiThread {
                    flutterMethodChannel?.invokeMethod("on_usb_accessory_attached", map)
                }
            } else {
                pendingUsbAttachMap = map
            }
        }
    }

    override fun onDestroy() {
        Log.e(logTag, "onDestroy")
        rdpController?.dispose()
        rdpController = null
        hidePureDisplaySurface()
        aoaProxyServer?.stop()
        aoaProxyServer = null
        try {
            multicastLock?.release()
        } catch (e: Exception) {
            // ignore
        }
        multicastLock = null
        try {
            unregisterReceiver(usbReceiver)
        } catch (e: Exception) {
            // ignore
        }
        mainService?.let {
            unbindService(serviceConnection)
        }
        super.onDestroy()
    }

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            Log.d(logTag, "onServiceConnected")
            val binder = service as MainService.LocalBinder
            mainService = binder.getService()
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            Log.d(logTag, "onServiceDisconnected")
            mainService = null
        }
    }

    private fun initFlutterChannel(flutterMethodChannel: MethodChannel) {
        flutterMethodChannel.setMethodCallHandler { call, result ->
            // make sure result will be invoked, otherwise flutter will await forever
            when (call.method) {
                "get_ota_cache_dir" -> {
                    val dir = activity.externalCacheDir ?: activity.cacheDir
                    val otaDir = java.io.File(dir, "ota")
                    if (!otaDir.exists()) otaDir.mkdirs()
                    result.success(otaDir.absolutePath)
                    return@setMethodCallHandler
                }
                "install_ota_apk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.success("error:empty path")
                        return@setMethodCallHandler
                    }
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !activity.packageManager.canRequestPackageInstalls()
                        ) {
                            val settingsIntent = Intent(
                                android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                android.net.Uri.parse("package:${activity.packageName}")
                            )
                            settingsIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            activity.startActivity(settingsIntent)
                            result.success("need_permission")
                            return@setMethodCallHandler
                        }
                        val file = java.io.File(path)
                        val uri = FileProvider.getUriForFile(
                            activity,
                            "${activity.packageName}.fileprovider",
                            file
                        )
                        val intent = Intent(Intent.ACTION_VIEW)
                        intent.setDataAndType(uri, "application/vnd.android.package-archive")
                        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        activity.startActivity(intent)
                        result.success("ok")
                    } catch (e: Exception) {
                        Log.e(logTag, "install_ota_apk failed: ${e.message}")
                        result.success("error:${e.message}")
                    }
                    return@setMethodCallHandler
                }
                "open_file" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = java.io.File(path)
                        val uri = FileProvider.getUriForFile(
                            activity,
                            "${activity.packageName}.fileprovider",
                            file
                        )
                        val mime = when (file.extension.lowercase()) {
                            "pdf" -> "application/pdf"
                            "txt", "log", "md", "csv", "json" -> "text/plain"
                            "jpg", "jpeg" -> "image/jpeg"
                            "png" -> "image/png"
                            "gif" -> "image/gif"
                            "webp" -> "image/webp"
                            "bmp" -> "image/bmp"
                            "heic", "heif" -> "image/heic"
                            "mp4", "mkv", "mov", "avi" -> "video/*"
                            "mp3", "wav", "flac", "aac", "m4a" -> "audio/*"
                            "zip", "rar", "7z" -> "application/zip"
                            "doc", "docx" -> "application/msword"
                            "xls", "xlsx" -> "application/vnd.ms-excel"
                            "ppt", "pptx" -> "application/vnd.ms-powerpoint"
                            "apk" -> "application/vnd.android.package-archive"
                            else -> "*/*"
                        }
                        val intent = Intent(Intent.ACTION_VIEW)
                        intent.setDataAndType(uri, mime)
                        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        activity.startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        Log.e(logTag, "open_file failed: ${e.message}")
                        result.success(false)
                    }
                    return@setMethodCallHandler
                }
                "start_direct_surface" -> {
                    val width = (call.argument<Int>("width") ?: 1920).coerceAtLeast(1)
                    val height = (call.argument<Int>("height") ?: 1080).coerceAtLeast(1)
                    showPureDisplaySurface(width, height)
                    result.success(true)
                    return@setMethodCallHandler
                }
                "stop_direct_surface" -> {
                    hidePureDisplaySurface()
                    result.success(true)
                    return@setMethodCallHandler
                }
                "update_cursor_pos" -> {
                    result.success(true)
                    return@setMethodCallHandler
                }
                "check_usb_accessory" -> {
                    val map = pendingUsbAttachMap
                    pendingUsbAttachMap = null
                    result.success(map)
                    return@setMethodCallHandler
                }
                "check_share_files" -> {
                    val files = pendingShareFiles
                    pendingShareFiles = null
                    result.success(files)
                    return@setMethodCallHandler
                }
                "get_screen_metrics" -> {
                    val dm = DisplayMetrics()
                    windowManager.defaultDisplay.getRealMetrics(dm)
                    result.success(mapOf(
                        "width" to dm.widthPixels,
                        "height" to dm.heightPixels,
                        "densityDpi" to dm.densityDpi
                    ))
                    return@setMethodCallHandler
                }
                "init_service" -> {
                    Intent(activity, MainService::class.java).also {
                        bindService(it, serviceConnection, Context.BIND_AUTO_CREATE)
                    }
                    if (MainService.isReady) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    requestMediaProjection()
                    result.success(true)
                }
                "start_capture" -> {
                    mainService?.let {
                        result.success(it.startCapture())
                    } ?: let {
                        result.success(false)
                    }
                }
                "stop_service" -> {
                    Log.d(logTag, "Stop service")
                    mainService?.let {
                        it.destroy()
                        result.success(true)
                    } ?: let {
                        result.success(false)
                    }
                }
                "check_permission" -> {
                    if (call.arguments is String) {
                        result.success(XXPermissions.isGranted(context, call.arguments as String))
                    } else {
                        result.success(false)
                    }
                }
                "request_permission" -> {
                    if (call.arguments is String) {
                        requestPermission(context, call.arguments as String)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                START_ACTION -> {
                    if (call.arguments is String) {
                        startAction(context, call.arguments as String)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "check_video_permission" -> {
                    mainService?.let {
                        result.success(it.checkMediaPermission())
                    } ?: let {
                        result.success(false)
                    }
                }
                "check_service" -> {
                    Companion.flutterMethodChannel?.invokeMethod(
                        "on_state_changed",
                        mapOf("name" to "input", "value" to InputService.isOpen.toString())
                    )
                    Companion.flutterMethodChannel?.invokeMethod(
                        "on_state_changed",
                        mapOf("name" to "media", "value" to MainService.isReady.toString())
                    )
                    result.success(true)
                }
                "stop_input" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        InputService.ctx?.disableSelf()
                    }
                    InputService.ctx = null
                    Companion.flutterMethodChannel?.invokeMethod(
                        "on_state_changed",
                        mapOf("name" to "input", "value" to InputService.isOpen.toString())
                    )
                    result.success(true)
                }
                "cancel_notification" -> {
                    if (call.arguments is Int) {
                        val id = call.arguments as Int
                        mainService?.cancelNotification(id)
                    } else {
                        result.success(true)
                    }
                }
                "enable_soft_keyboard" -> {
                    // https://blog.csdn.net/hanye2020/article/details/105553780
                    if (call.arguments as Boolean) {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
                    } else {
                        window.addFlags(WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
                    }
                    result.success(true)

                }
                "show_input_method_picker" -> {
                    val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                    imm.showInputMethodPicker()
                    result.success(true)
                }
                "try_sync_clipboard" -> {
                    rdClipboardManager?.syncClipboard(true)
                    result.success(true)
                }
                GET_START_ON_BOOT_OPT -> {
                    val prefs = getSharedPreferences(KEY_SHARED_PREFERENCES, MODE_PRIVATE)
                    result.success(prefs.getBoolean(KEY_START_ON_BOOT_OPT, false))
                }
                SET_START_ON_BOOT_OPT -> {
                    if (call.arguments is Boolean) {
                        val prefs = getSharedPreferences(KEY_SHARED_PREFERENCES, MODE_PRIVATE)
                        val edit = prefs.edit()
                        edit.putBoolean(KEY_START_ON_BOOT_OPT, call.arguments as Boolean)
                        edit.apply()
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                SYNC_APP_DIR_CONFIG_PATH -> {
                    if (call.arguments is String) {
                        val prefs = getSharedPreferences(KEY_SHARED_PREFERENCES, MODE_PRIVATE)
                        val edit = prefs.edit()
                        edit.putString(KEY_APP_DIR_CONFIG_PATH, call.arguments as String)
                        edit.apply()
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                GET_VALUE -> {
                    if (call.arguments is String) {
                        if (call.arguments == KEY_IS_SUPPORT_VOICE_CALL) {
                            result.success(isSupportVoiceCall())
                        } else {
                            result.error("-1", "No such key", null)
                        }
                    } else {
                        result.success(null)
                    }
                }
                "on_voice_call_started" -> {
                    onVoiceCallStarted()
                }
                "on_voice_call_closed" -> {
                    onVoiceCallClosed()
                }
                "start_foreground" -> {
                    val intent = Intent(activity, MainService::class.java)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        activity.startForegroundService(intent)
                    } else {
                        activity.startService(intent)
                    }
                    bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
                    result.success(true)
                }
                else -> {
                    result.error("-1", "No such method", null)
                }
            }
        }
    }

    private fun setCodecInfo() {
        val codecList = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        val codecs = codecList.codecInfos
        val codecArray = JSONArray()

        val windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val wh = getScreenSize(windowManager)
        var w = wh.first
        var h = wh.second
        val align = 64
        w = (w + align - 1) / align * align
        h = (h + align - 1) / align * align
        codecs.forEach { codec ->
            val codecObject = JSONObject()
            codecObject.put("name", codec.name)
            codecObject.put("is_encoder", codec.isEncoder)
            var hw: Boolean? = null;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                hw = codec.isHardwareAccelerated
            } else {
                // https://chromium.googlesource.com/external/webrtc/+/HEAD/sdk/android/src/java/org/webrtc/MediaCodecUtils.java#29
                // https://chromium.googlesource.com/external/webrtc/+/master/sdk/android/api/org/webrtc/HardwareVideoEncoderFactory.java#229
                if (listOf("OMX.google.", "OMX.SEC.", "c2.android").any { codec.name.startsWith(it, true) }) {
                    hw = false
                } else if (listOf("c2.qti", "OMX.qcom.video", "OMX.Exynos", "OMX.hisi", "OMX.MTK", "OMX.Intel", "OMX.Nvidia").any { codec.name.startsWith(it, true) }) {
                    hw = true
                }
            }
            if (hw != true) {
                return@forEach
            }
            codecObject.put("hw", hw)
            var mime_type = ""
            codec.supportedTypes.forEach { type ->
                if (listOf("video/avc", "video/hevc").contains(type)) { // "video/x-vnd.on2.vp8", "video/x-vnd.on2.vp9", "video/av01"
                    mime_type = type;
                }
            }
            if (mime_type.isNotEmpty()) {
                codecObject.put("mime_type", mime_type)
                val caps = codec.getCapabilitiesForType(mime_type)
                if (codec.isEncoder) {
                    // Encoder's max_height and max_width are interchangeable
                    if (!caps.videoCapabilities.isSizeSupported(w,h) && !caps.videoCapabilities.isSizeSupported(h,w)) {
                        return@forEach
                    }
                }
                codecObject.put("min_width", caps.videoCapabilities.supportedWidths.lower)
                codecObject.put("max_width", caps.videoCapabilities.supportedWidths.upper)
                codecObject.put("min_height", caps.videoCapabilities.supportedHeights.lower)
                codecObject.put("max_height", caps.videoCapabilities.supportedHeights.upper)
                val surface = caps.colorFormats.contains(COLOR_FormatSurface);
                codecObject.put("surface", surface)
                val nv12 = caps.colorFormats.contains(COLOR_FormatYUV420SemiPlanar)
                codecObject.put("nv12", nv12)
                if (!(nv12 || surface)) {
                    return@forEach
                }
                codecObject.put("min_bitrate", caps.videoCapabilities.bitrateRange.lower / 1000)
                codecObject.put("max_bitrate", caps.videoCapabilities.bitrateRange.upper / 1000)
                if (!codec.isEncoder) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        codecObject.put("low_latency", caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))
                    }
                }
                if (!codec.isEncoder) {
                    return@forEach
                }
                codecArray.put(codecObject)
            }
        }
        val result = JSONObject()
        result.put("version", Build.VERSION.SDK_INT)
        result.put("w", w)
        result.put("h", h)
        result.put("codecs", codecArray)
        FFI.setCodecInfo(result.toString())
    }

    private fun onVoiceCallStarted() {
        var ok = false
        mainService?.let {
            ok = it.onVoiceCallStarted()
        } ?: let {
            isAudioStart = true
            ok = audioRecordHandle.onVoiceCallStarted(null)
        }
        if (!ok) {
            // Rarely happens, So we just add log and msgbox here.
            Log.e(logTag, "onVoiceCallStarted fail")
            flutterMethodChannel?.invokeMethod("msgbox", mapOf(
                "type" to "custom-nook-nocancel-hasclose-error",
                "title" to "Voice call",
                "text" to "Failed to start voice call."))
        } else {
            Log.d(logTag, "onVoiceCallStarted success")
        }
    }

    private fun onVoiceCallClosed() {
        var ok = false
        mainService?.let {
            ok = it.onVoiceCallClosed()
        } ?: let {
            isAudioStart = false
            ok = audioRecordHandle.onVoiceCallClosed(null)
        }
        if (!ok) {
            // Rarely happens, So we just add log and msgbox here.
            Log.e(logTag, "onVoiceCallClosed fail")
            flutterMethodChannel?.invokeMethod("msgbox", mapOf(
                "type" to "custom-nook-nocancel-hasclose-error",
                "title" to "Voice call",
                "text" to "Failed to stop voice call."))
        } else {
            Log.d(logTag, "onVoiceCallClosed success")
        }
    }

    override fun onStop() {
        super.onStop()
        val disableFloatingWindow = FFI.getLocalOption("disable-floating-window") == "Y"
        if (!disableFloatingWindow && MainService.isReady) {
            startService(Intent(this, FloatingWindowService::class.java))
        }
    }

    override fun onStart() {
        super.onStart()
        stopService(Intent(this, FloatingWindowService::class.java))
    }
}
