package dev.hippo.hippo_app

import android.content.Context
import android.content.Intent
import android.net.Uri
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

object HippoEngineHost {
    private const val ENGINE_ID = "hippo_shared_engine"
    private const val QUOTA_CHANNEL = "dev.hippo.hippo_app/quota_notification"
    private const val WORKER_CHANNEL = "dev.hippo.hippo_app/background_worker"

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
