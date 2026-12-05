package dev.hippo.hippo_app

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        HippoEngineHost.setActiveActivity(this)
    }

    override fun onDestroy() {
        HippoEngineHost.clearActiveActivity(this)
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (HippoEngineHost.handleActivityResult(this, requestCode, resultCode, data)) {
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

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
