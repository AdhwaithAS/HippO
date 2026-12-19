package dev.hippo.hippo_app

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

class HippoKeepAliveService : Service() {
    companion object {
        private const val ACTION_START = "dev.hippo.hippo_app.action.START_KEEP_ALIVE"
        private const val ACTION_STOP = "dev.hippo.hippo_app.action.STOP_KEEP_ALIVE"
        private const val EXTRA_STATUS_TEXT = "status_text"
        private const val PREFS_NAME = "hippo_keepalive"
        private const val KEY_ENABLED = "enabled"

        @Volatile
        var isRunning: Boolean = false
            private set

        fun isEnabled(context: Context): Boolean {
            return context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(KEY_ENABLED, false)
        }

        private fun setEnabled(context: Context, enabled: Boolean) {
            try {
                context.applicationContext
                    .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(KEY_ENABLED, enabled)
                    .apply()
            } catch (_: Throwable) {}
        }

        fun start(context: Context, statusText: String? = null) {
            val appCtx = context.applicationContext
            setEnabled(appCtx, true)
            if (!statusText.isNullOrBlank()) {
                QuotaOdometerNotifier.setStatusText(statusText)
            }
            val intent = Intent(appCtx, HippoKeepAliveService::class.java).apply {
                action = ACTION_START
                if (!statusText.isNullOrBlank()) {
                    putExtra(EXTRA_STATUS_TEXT, statusText)
                }
            }
            try {
                ContextCompat.startForegroundService(appCtx, intent)
            } catch (_: Throwable) {
                // Android 12+ may restrict starting a foreground service from the background.
            }
        }

        fun stop(context: Context) {
            val appCtx = context.applicationContext
            setEnabled(appCtx, false)
            isRunning = false
            appCtx.stopService(Intent(appCtx, HippoKeepAliveService::class.java))
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        acquireLocks()
        promoteToForeground()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            isRunning = false
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }

        val status = intent?.getStringExtra(EXTRA_STATUS_TEXT)
        if (!status.isNullOrBlank()) {
            QuotaOdometerNotifier.setStatusText(status)
        }

        isRunning = true
        acquireLocks()
        promoteToForeground()
        return START_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        releaseLocks()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun acquireLocks() {
        try {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                wakeLock = pm?.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "hippo:keep_alive",
                )?.apply {
                    setReferenceCounted(false)
                }
            }
            if (wakeLock?.isHeld == false) {
                wakeLock?.acquire()
            }
        } catch (_: Throwable) {}

        try {
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm?.createWifiLock(mode, "hippo:wifi_keep_alive")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } catch (_: Throwable) {}
    }

    private fun releaseLocks() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Throwable) {}
        wakeLock = null

        try {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (_: Throwable) {}
        wifiLock = null
    }

    private fun promoteToForeground() {
        val notif = QuotaOdometerNotifier.buildCurrentOrFallbackNotification(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                QuotaOdometerNotifier.NOTIF_ID,
                notif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING,
            )
        } else {
            startForeground(QuotaOdometerNotifier.NOTIF_ID, notif)
        }
    }
}
