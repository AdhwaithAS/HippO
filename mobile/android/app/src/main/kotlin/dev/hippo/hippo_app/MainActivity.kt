package dev.hippo.hippo_app

import android.content.Context
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine {
        return HippoEngineHost.getOrCreateEngine(context)
    }

    override fun shouldDestroyEngineWithHost(): Boolean {
        return !HippoKeepAliveService.isRunning
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        super.cleanUpFlutterEngine(flutterEngine)
        if (!HippoKeepAliveService.isRunning) {
            HippoEngineHost.releaseEngine(flutterEngine)
        }
    }
}
