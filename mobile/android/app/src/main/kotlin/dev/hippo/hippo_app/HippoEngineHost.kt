package dev.hippo.hippo_app

import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Base64
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.lang.ref.WeakReference

object HippoEngineHost {
    private const val ENGINE_ID = "hippo_shared_engine"
    private const val QUOTA_CHANNEL = "dev.hippo.hippo_app/quota_notification"
    private const val WORKER_CHANNEL = "dev.hippo.hippo_app/background_worker"
    private const val UPDATER_CHANNEL = "dev.hippo.hippo_app/app_updater"
    private const val MEDIA_CHANNEL = "dev.hippo.hippo_app/media_picker"
    private const val FILE_SAVER_CHANNEL = "dev.hippo.hippo_app/file_saver"
    private const val PICK_IMAGE_REQ = 9001
    private const val PICK_FILE_REQ = 9002
    private const val MAX_FILE_BYTES = 2 * 1024 * 1024

    private var boundEngine: FlutterEngine? = null
    private var activeActivityRef: WeakReference<Activity>? = null
    private var pendingPickerResult: MethodChannel.Result? = null

    fun setActiveActivity(activity: Activity) {
        activeActivityRef = WeakReference(activity)
    }

    fun clearActiveActivity(activity: Activity) {
        if (activeActivityRef?.get() === activity) {
            activeActivityRef = null
        }
    }

    fun handleActivityResult(
        context: Context,
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ): Boolean {
        if (requestCode != PICK_IMAGE_REQ && requestCode != PICK_FILE_REQ) return false
        val pending = pendingPickerResult
        pendingPickerResult = null
        if (pending == null) return true

        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            pending.success(null)
            return true
        }

        val appCtx = context.applicationContext
        val mainHandler = Handler(Looper.getMainLooper())
        Thread {
            try {
                val payload = if (requestCode == PICK_IMAGE_REQ) {
                    encodeImageUri(appCtx, uri)
                } else {
                    encodeFileUri(appCtx, uri)
                }
                mainHandler.post { pending.success(payload) }
            } catch (t: Throwable) {
                mainHandler.post {
                    pending.error("PICKER_ERROR", t.message ?: "Failed to read attachment", null)
                }
            }
        }.start()
        return true
    }

    private fun resolveDisplayName(context: Context, uri: Uri, fallback: String): String {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) {
                    val raw = c.getString(idx)?.trim()
                    if (!raw.isNullOrEmpty()) return raw
                }
            }
        }
        return fallback
    }

    private fun encodeFileUri(context: Context, uri: Uri): Map<String, Any> {
        val resolver = context.contentResolver
        val filename = resolveDisplayName(context, uri, "attachment.bin")
        val mimeType = resolver.getType(uri)?.takeIf { it.isNotBlank() } ?: "application/octet-stream"
        val bytes = resolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            var total = 0
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                total += n
                if (total > MAX_FILE_BYTES) {
                    throw IllegalStateException("Selected file exceeds 2 MB limit")
                }
                out.write(buf, 0, n)
            }
            out.toByteArray()
        } ?: throw IllegalStateException("Could not read selected file")
        if (bytes.isEmpty()) {
            throw IllegalStateException("Selected file is empty")
        }
        val b64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
        return mapOf(
            "filename" to filename,
            "mimeType" to mimeType,
            "dataB64" to b64,
            "sizeBytes" to bytes.size,
        )
    }

    private fun encodeImageUri(context: Context, uri: Uri): Map<String, String> {
        val resolver = context.contentResolver
        val filename = resolveDisplayName(context, uri, "image.jpg")

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        val maxDim = 1600
        var sample = 1
        val w = bounds.outWidth
        val h = bounds.outHeight
        if (w > maxDim || h > maxDim) {
            var halfW = w / 2
            var halfH = h / 2
            while ((halfW / sample) >= maxDim && (halfH / sample) >= maxDim) {
                sample *= 2
            }
        }

        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
        val decoded = resolver.openInputStream(uri)?.use {
            BitmapFactory.decodeStream(it, null, decodeOpts)
        } ?: throw IllegalStateException("Could not decode selected image")

        val scaled = if (decoded.width > maxDim || decoded.height > maxDim) {
            val scale = maxDim.toFloat() / maxOf(decoded.width, decoded.height).toFloat()
            val nw = (decoded.width * scale).toInt().coerceAtLeast(1)
            val nh = (decoded.height * scale).toInt().coerceAtLeast(1)
            Bitmap.createScaledBitmap(decoded, nw, nh, true).also {
                if (it !== decoded) decoded.recycle()
            }
        } else {
            decoded
        }

        val out = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.JPEG, 85, out)
        scaled.recycle()
        val b64 = Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        val jpgName = if (filename.contains('.')) {
            filename.substringBeforeLast('.') + ".jpg"
        } else {
            "$filename.jpg"
        }
        return mapOf(
            "filename" to jpgName,
            "mimeType" to "image/jpeg",
            "dataB64" to b64,
        )
    }

    @Synchronized
    fun getOrCreateEngine(context: Context): FlutterEngine {
        val cached = FlutterEngineCache.getInstance().get(ENGINE_ID)
        if (cached != null && cached.dartExecutor.isExecutingDart) {
            ensureChannels(context.applicationContext, cached)
            return cached
        }
        if (cached != null) {
            releaseEngine(cached)
        }

        val appCtx = context.applicationContext
        val loader = FlutterInjector.instance().flutterLoader()
        if (!loader.initialized()) {
            loader.startInitialization(appCtx)
            loader.ensureInitializationComplete(appCtx, null)
        }

        val engine = FlutterEngine(appCtx)
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {}

            override fun onEngineWillDestroy() {
                releaseEngine(engine)
            }
        })
        ensureChannels(appCtx, engine)
        if (!engine.dartExecutor.isExecutingDart) {
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault()
            )
        }
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        return engine
    }

    @Synchronized
    fun ensureChannels(appCtx: Context, engine: FlutterEngine) {
        if (boundEngine === engine) return
        boundEngine = engine

        MethodChannel(engine.dartExecutor.binaryMessenger, QUOTA_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "showFiveHourOdometer" -> {
                        val title = call.argument<String>("title") ?: "5h AI Quotas"
                        val rawItems = call.argument<List<Map<String, Any?>>>("items") ?: emptyList()
                        QuotaOdometerNotifier.showOdometer(appCtx, title, rawItems)
                        result.success(null)
                    }
                    "clearFiveHourOdometer" -> {
                        QuotaOdometerNotifier.clearOdometer(
                            appCtx,
                            keepForegroundPlaceholder = HippoKeepAliveService.isRunning,
                        )
                        result.success(null)
                    }
                    "scheduleQuotaRefresh" -> {
                        val triggerAtMillis = call.argument<Number>("triggerAtMillis")?.toLong()
                        if (triggerAtMillis != null) {
                            QuotaRefreshScheduler.schedule(appCtx, triggerAtMillis)
                        } else {
                            QuotaRefreshScheduler.cancel(appCtx)
                        }
                        result.success(null)
                    }
                    "cancelQuotaRefresh" -> {
                        QuotaRefreshScheduler.cancel(appCtx)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(engine.dartExecutor.binaryMessenger, WORKER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startWorker" -> {
                        val statusText = call.argument<String>("statusText")
                        HippoKeepAliveService.start(appCtx, statusText)
                        result.success(true)
                    }
                    "stopWorker" -> {
                        HippoKeepAliveService.stop(appCtx)
                        result.success(true)
                    }
                    "updateWorkerStatus" -> {
                        val statusText = call.argument<String>("statusText")
                        if (!statusText.isNullOrBlank()) {
                            QuotaOdometerNotifier.setStatusText(statusText)
                            if (HippoKeepAliveService.isRunning) {
                                QuotaOdometerNotifier.updateFallbackIfActive(appCtx)
                            }
                        }
                        result.success(true)
                    }
                    "isWorkerRunning" -> {
                        result.success(HippoKeepAliveService.isRunning)
                    }
                    "openUrl" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrBlank()) {
                            result.success(false)
                        } else {
                            try {
                                val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                appCtx.startActivity(intent)
                                result.success(true)
                            } catch (_: Throwable) {
                                result.success(false)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(engine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getAppInfo" -> {
                        try {
                            val pkgInfo = appCtx.packageManager.getPackageInfo(appCtx.packageName, 0)
                            val versionName = pkgInfo.versionName ?: "1.0.0"
                            val versionCode = PackageInfoCompat.getLongVersionCode(pkgInfo)
                            val updateDir = File(appCtx.cacheDir, "updates").apply { mkdirs() }
                            result.success(
                                mapOf(
                                    "versionName" to versionName,
                                    "buildNumber" to versionCode.toInt(),
                                    "abis" to Build.SUPPORTED_ABIS.toList(),
                                    "cacheDir" to updateDir.absolutePath,
                                ),
                            )
                        } catch (t: Throwable) {
                            result.error("APP_INFO_ERROR", t.message, null)
                        }
                    }
                    "installApk" -> {
                        val rawPath = call.argument<String>("path")
                        if (rawPath.isNullOrBlank()) {
                            result.error("INVALID_ARG", "Missing APK path", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val updateDir = File(appCtx.cacheDir, "updates").canonicalFile
                            val apkFile = File(rawPath).canonicalFile
                            val updatePrefix = "${updateDir.path}${File.separator}"
                            if (!apkFile.path.startsWith(updatePrefix) || !apkFile.isFile) {
                                result.error("INVALID_PATH", "APK path must stay inside updates cache directory", null)
                                return@setMethodCallHandler
                            }

                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                !appCtx.packageManager.canRequestPackageInstalls()
                            ) {
                                val settingsIntent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:${appCtx.packageName}"),
                                ).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                appCtx.startActivity(settingsIntent)
                                result.success(mapOf("started" to false, "needsPermission" to true))
                                return@setMethodCallHandler
                            }

                            val apkUri = FileProvider.getUriForFile(
                                appCtx,
                                "${appCtx.packageName}.fileprovider",
                                apkFile,
                            )
                            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(apkUri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            appCtx.startActivity(installIntent)
                            result.success(mapOf("started" to true, "needsPermission" to false))
                        } catch (t: Throwable) {
                            result.error("INSTALL_ERROR", t.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(engine.dartExecutor.binaryMessenger, MEDIA_CHANNEL)
            .setMethodCallHandler { call, result ->
                fun launchPicker(mimeType: String, title: String, reqCode: Int) {
                    if (pendingPickerResult != null) {
                        result.error("BUSY", "Picker already open", null)
                        return
                    }
                    val act = activeActivityRef?.get()
                    if (act == null) {
                        result.error("NO_ACTIVITY", "No active activity", null)
                        return
                    }
                    pendingPickerResult = result
                    try {
                        val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
                            type = mimeType
                            addCategory(Intent.CATEGORY_OPENABLE)
                        }
                        @Suppress("DEPRECATION")
                        act.startActivityForResult(
                            Intent.createChooser(intent, title),
                            reqCode,
                        )
                    } catch (t: Throwable) {
                        pendingPickerResult = null
                        result.error("PICKER_ERROR", t.message ?: "Cannot open picker", null)
                    }
                }

                when (call.method) {
                    "pickImage" -> launchPicker("image/*", "Select image", PICK_IMAGE_REQ)
                    "pickFile" -> launchPicker("*/*", "Select file", PICK_FILE_REQ)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(engine.dartExecutor.binaryMessenger, FILE_SAVER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "saveFileFromPath" -> {
                        val sourcePath = call.argument<String>("sourcePath")
                        val rawName = call.argument<String>("filename")
                        val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                        if (sourcePath.isNullOrBlank() || rawName.isNullOrBlank()) {
                            result.error("INVALID_ARG", "Missing sourcePath or filename", null)
                            return@setMethodCallHandler
                        }
                        val safeName = File(rawName).name.ifBlank { "download.bin" }
                        val sourceFile = File(sourcePath)
                        if (!sourceFile.isFile) {
                            result.error("NOT_FOUND", "Source file does not exist", null)
                            return@setMethodCallHandler
                        }
                        val mainHandler = Handler(Looper.getMainLooper())
                        Thread {
                            try {
                                val savedLabel = saveToDownloads(appCtx, sourceFile, safeName, mimeType)
                                mainHandler.post { result.success(savedLabel) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error("SAVE_ERROR", t.message ?: "Failed to save file", null)
                                }
                            }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun saveToDownloads(
        context: Context,
        sourceFile: File,
        filename: String,
        mimeType: String,
    ): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, filename)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/HippO")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Could not create download entry")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    sourceFile.inputStream().use { input ->
                        input.copyTo(out)
                    }
                } ?: throw IllegalStateException("Could not open download output stream")
                val doneValues = ContentValues().apply {
                    put(MediaStore.Downloads.IS_PENDING, 0)
                }
                resolver.update(uri, doneValues, null, null)
                return "Downloads/HippO/$filename"
            } catch (t: Throwable) {
                resolver.delete(uri, null, null)
                throw t
            }
        }

        val dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir
        if (!dir.exists()) dir.mkdirs()
        var target = File(dir, filename)
        if (target.exists()) {
            val dot = filename.lastIndexOf('.')
            val stem = if (dot > 0) filename.substring(0, dot) else filename
            val ext = if (dot > 0) filename.substring(dot) else ""
            var i = 1
            while (target.exists()) {
                target = File(dir, "$stem ($i)$ext")
                i++
            }
        }
        sourceFile.inputStream().use { input ->
            target.outputStream().use { out ->
                input.copyTo(out)
            }
        }
        return target.absolutePath
    }

    @Synchronized
    fun releaseEngine(engine: FlutterEngine) {
        if (boundEngine === engine) {
            boundEngine = null
        }
        if (FlutterEngineCache.getInstance().get(ENGINE_ID) === engine) {
            FlutterEngineCache.getInstance().remove(ENGINE_ID)
        }
    }
}
