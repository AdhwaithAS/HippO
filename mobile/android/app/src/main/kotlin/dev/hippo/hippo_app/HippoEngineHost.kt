package dev.hippo.hippo_app

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.File

object HippoEngineHost {
    private const val ENGINE_ID = "hippo_shared_engine"
    private const val QUOTA_CHANNEL = "dev.hippo.hippo_app/quota_notification"
    private const val WORKER_CHANNEL = "dev.hippo.hippo_app/background_worker"
    private const val UPDATER_CHANNEL = "dev.hippo.hippo_app/app_updater"

    private var boundEngine: FlutterEngine? = null

    @Synchronized
    fun getOrCreateEngine(context: Context): FlutterEngine {
        val cached = FlutterEngineCache.getInstance().get(ENGINE_ID)
        if (cached != null) {
            ensureChannels(context.applicationContext, cached)
            return cached
        }

        val appCtx = context.applicationContext
        val loader = FlutterInjector.instance().flutterLoader()
        if (!loader.initialized()) {
            loader.startInitialization(appCtx)
            loader.ensureInitializationComplete(appCtx, null)
        }

        val engine = FlutterEngine(appCtx)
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
