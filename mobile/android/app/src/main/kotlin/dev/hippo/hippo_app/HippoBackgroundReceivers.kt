package dev.hippo.hippo_app

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

object QuotaRefreshScheduler {
    private const val REQUEST_CODE = 42001
    private const val ACTION_REFRESH = "dev.hippo.hippo_app.action.REFRESH_QUOTAS"

    private fun pendingIntent(context: Context): PendingIntent {
        val intent = Intent(context.applicationContext, QuotaRefreshReceiver::class.java).apply {
            action = ACTION_REFRESH
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        return PendingIntent.getBroadcast(context.applicationContext, REQUEST_CODE, intent, flags)
    }

    fun schedule(context: Context, triggerAtMillis: Long) {
        val appCtx = context.applicationContext
        val alarmManager = appCtx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val pi = pendingIntent(appCtx)
        val triggerAt = maxOf(triggerAtMillis, System.currentTimeMillis() + 1_000L)
        try {
            val canExact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                alarmManager.canScheduleExactAlarms()
            if (canExact) {
                alarmManager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAt, pi)
            } else {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAt, pi)
            }
        } catch (_: SecurityException) {
            try {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAt, pi)
            } catch (_: Throwable) {}
        } catch (_: Throwable) {}
    }

    fun cancel(context: Context) {
        val appCtx = context.applicationContext
        val alarmManager = appCtx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        try {
            alarmManager.cancel(pendingIntent(appCtx))
        } catch (_: Throwable) {}
    }
}

class QuotaRefreshReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val appCtx = context.applicationContext
        try {
            HippoKeepAliveService.start(appCtx)
        } catch (_: Throwable) {}
        try {
            // Bring up the shared Flutter engine so Dart can fetch fresh quotas
            // and update the persistent notification even when the UI was closed.
            HippoEngineHost.getOrCreateEngine(appCtx)
        } catch (_: Throwable) {}
    }
}

class HippoBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }
        if (!HippoKeepAliveService.isEnabled(context)) return
        val appCtx = context.applicationContext
        try {
            HippoKeepAliveService.start(appCtx)
        } catch (_: Throwable) {}
        try {
            HippoEngineHost.getOrCreateEngine(appCtx)
        } catch (_: Throwable) {}
    }
}
