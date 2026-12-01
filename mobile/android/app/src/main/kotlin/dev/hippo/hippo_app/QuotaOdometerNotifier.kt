package dev.hippo.hippo_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.text.TextPaint
import android.text.TextUtils
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

object QuotaOdometerNotifier {
    const val NOTIF_CHANNEL_ID = "hippo_5h_quota_live"
    const val NOTIF_ID = 5005

    @Volatile
    private var lastTitle: String? = null

    @Volatile
    private var lastItems: List<Map<String, Any?>> = emptyList()

    @Volatile
    private var statusText: String = "HippO • Background sync active"

    val hasOdometer: Boolean
        get() = lastItems.isNotEmpty()

    fun setStatusText(text: String) {
        if (text.isNotBlank()) {
            statusText = text
        }
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (mgr.getNotificationChannel(NOTIF_CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    NOTIF_CHANNEL_ID,
                    "5h Quota Live Status",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "Persistent odometer notification showing 5-hour AI tool limits"
                    setSound(null, null)
                    enableVibration(false)
                    setShowBadge(false)
                }
                mgr.createNotificationChannel(ch)
            }
        }
    }

    private fun launchPendingIntent(context: Context): PendingIntent? {
        val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        return launchIntent?.let {
            PendingIntent.getActivity(context, 0, it, pendingFlags)
        }
    }

    fun buildCurrentOrFallbackNotification(context: Context): Notification {
        ensureChannel(context)
        val title = lastTitle
        val items = lastItems
        if (title != null && items.isNotEmpty()) {
            return buildOdometerNotification(context, title, items)
        }
        return buildFallbackNotification(context, statusText)
    }

    fun buildFallbackNotification(context: Context, title: String): Notification {
        ensureChannel(context)
        val builder = NotificationCompat.Builder(context, NOTIF_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText("Keeping connection & 5m quota updates active")
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)

        launchPendingIntent(context)?.let { builder.setContentIntent(it) }
        return builder.build()
    }

    fun showOdometer(context: Context, title: String, items: List<Map<String, Any?>>) {
        if (items.isEmpty()) return
        lastTitle = title
        lastItems = items.map { it.toMap() }
        val notif = buildOdometerNotification(context, title, lastItems)
        try {
            NotificationManagerCompat.from(context).notify(NOTIF_ID, notif)
        } catch (_: SecurityException) {
            // Permission not granted yet.
        }
    }

    fun clearOdometer(context: Context, keepForegroundPlaceholder: Boolean) {
        lastTitle = null
        lastItems = emptyList()
        if (keepForegroundPlaceholder) {
            updateFallbackIfActive(context)
        } else {
            NotificationManagerCompat.from(context).cancel(NOTIF_ID)
        }
    }

    fun updateFallbackIfActive(context: Context) {
        if (hasOdometer) return
        val notif = buildFallbackNotification(context, statusText)
        try {
            NotificationManagerCompat.from(context).notify(NOTIF_ID, notif)
        } catch (_: SecurityException) {
            // Permission not granted yet.
        }
    }

    private fun isNightMode(context: Context): Boolean {
        val uiMode = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK
        return uiMode == Configuration.UI_MODE_NIGHT_YES
    }

    private fun buildOdometerNotification(
        context: Context,
        title: String,
        items: List<Map<String, Any?>>,
    ): Notification {
        ensureChannel(context)
        val night = isNightMode(context)
        val collapsedBmp = renderCollapsedStrip(context, items, night)
        val expandedBmp = renderExpandedOdometers(context, items, night)

        val collapsedViews = RemoteViews(context.packageName, R.layout.quota_odometer_collapsed).apply {
            setImageViewBitmap(R.id.odometer_strip, collapsedBmp)
        }
        val expandedViews = RemoteViews(context.packageName, R.layout.quota_odometer_expanded).apply {
            setImageViewBitmap(R.id.odometer_strip_expanded, expandedBmp)
        }

        val builder = NotificationCompat.Builder(context, NOTIF_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setShowWhen(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setStyle(NotificationCompat.DecoratedCustomViewStyle())
            .setCustomContentView(collapsedViews)
            .setCustomBigContentView(expandedViews)

        launchPendingIntent(context)?.let { builder.setContentIntent(it) }
        return builder.build()
    }

    private fun arcColorFor(pct: Float?, night: Boolean): Int {
        if (pct == null) return if (night) Color.parseColor("#E4E4E7") else Color.parseColor("#18181B")
        return when {
            pct <= 10f -> Color.parseColor("#EF4444")
            pct <= 25f -> Color.parseColor("#F59E0B")
            else -> if (night) Color.parseColor("#FAFAFA") else Color.parseColor("#111827")
        }
    }

    private fun renderCollapsedStrip(
        context: Context,
        items: List<Map<String, Any?>>,
        night: Boolean,
    ): Bitmap {
        val density = context.resources.displayMetrics.density.coerceAtLeast(2f)
        val count = items.size.coerceAtMost(2)
        val width = (320 * density).roundToInt()
        val height = (52 * density).roundToInt()
        val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)

        val textPrimary = if (night) Color.parseColor("#F4F4F5") else Color.parseColor("#111827")
        val textSecondary = if (night) Color.parseColor("#A1A1AA") else Color.parseColor("#6B7280")
        val trackColor = if (night) Color.parseColor("#3F3F46") else Color.parseColor("#E5E7EB")

        val slotW = width.toFloat() / count
        val radius = 19f * density
        val stroke = 4.5f * density

        val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
            color = trackColor
        }
        val arcPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        val pctPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textPrimary
            textAlign = Paint.Align.CENTER
            textSize = 11.5f * density
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val labelPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textPrimary
            textAlign = Paint.Align.LEFT
            textSize = 14f * density
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val subPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textSecondary
            textAlign = Paint.Align.LEFT
            textSize = 12f * density
        }

        for (i in 0 until count) {
            val item = items[i]
            val rawLabel = item["label"] as? String ?: "AI"
            val pct = (item["percent"] as? Number)?.toFloat()
            val reqs = (item["requests"] as? Number)?.toInt() ?: 0
            val resetText = item["resetText"] as? String

            val cx = i * slotW + radius + 6f * density
            val cy = height / 2f
            val rect = RectF(cx - radius, cy - radius, cx + radius, cy + radius)

            canvas.drawArc(rect, 135f, 270f, false, trackPaint)
            val frac = ((pct ?: 100f).coerceIn(0f, 100f)) / 100f
            if (frac > 0f) {
                arcPaint.color = arcColorFor(pct, night)
                canvas.drawArc(rect, 135f, 270f * frac, false, arcPaint)
            }

            val centerTxt = if (pct != null) "${pct.roundToInt()}%" else "$reqs"
            val centerY = cy - (pctPaint.descent() + pctPaint.ascent()) / 2f
            canvas.drawText(centerTxt, cx, centerY, pctPaint)

            val tx = cx + radius + 10f * density
            val availTextW = (i + 1) * slotW - tx - 6f * density
            val label = TextUtils.ellipsize(rawLabel, labelPaint, availTextW, TextUtils.TruncateAt.END).toString()
            canvas.drawText(label, tx, cy - 2f * density, labelPaint)
            val subRaw = resetText?.let { "↻ $it" } ?: "5h limit"
            val sub = TextUtils.ellipsize(subRaw, subPaint, availTextW, TextUtils.TruncateAt.END).toString()
            canvas.drawText(sub, tx, cy + 14f * density, subPaint)
        }

        return bmp
    }

    private fun renderExpandedOdometers(
        context: Context,
        items: List<Map<String, Any?>>,
        night: Boolean,
    ): Bitmap {
        val density = context.resources.displayMetrics.density.coerceAtLeast(2f)
        val count = items.size.coerceAtMost(2)
        val width = (360 * density).roundToInt()
        val height = (144 * density).roundToInt()
        val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)

        val textPrimary = if (night) Color.parseColor("#FAFAFA") else Color.parseColor("#111827")
        val textSecondary = if (night) Color.parseColor("#A1A1AA") else Color.parseColor("#6B7280")
        val trackColor = if (night) Color.parseColor("#3F3F46") else Color.parseColor("#E5E7EB")
        val tickColor = if (night) Color.parseColor("#52525B") else Color.parseColor("#D1D5DB")

        val slotW = width.toFloat() / count
        val radius = 37f * density
        val stroke = 7.5f * density

        val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
            color = trackColor
        }
        val tickPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 1.8f * density
            strokeCap = Paint.Cap.ROUND
            color = tickColor
        }
        val arcPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
        }
        val pctPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textPrimary
            textAlign = Paint.Align.CENTER
            textSize = 19f * density
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val subInRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textSecondary
            textAlign = Paint.Align.CENTER
            textSize = 10.5f * density
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textPrimary
            textAlign = Paint.Align.CENTER
            textSize = 14.5f * density
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val resetPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textSecondary
            textAlign = Paint.Align.CENTER
            textSize = 12.5f * density
        }

        for (i in 0 until count) {
            val item = items[i]
            val label = item["label"] as? String ?: "AI"
            val pct = (item["percent"] as? Number)?.toFloat()
            val reqs = (item["requests"] as? Number)?.toInt() ?: 0
            val resetText = item["resetText"] as? String

            val cx = (i + 0.5f) * slotW
            val cy = 50f * density
            val rect = RectF(cx - radius, cy - radius, cx + radius, cy + radius)

            val innerTickR = radius + 5f * density
            val outerTickR = radius + 9f * density
            for (t in 0..8) {
                val deg = 135.0 + (270.0 * t / 8.0)
                val rad = Math.toRadians(deg)
                val x1 = (cx + innerTickR * cos(rad)).toFloat()
                val y1 = (cy + innerTickR * sin(rad)).toFloat()
                val x2 = (cx + outerTickR * cos(rad)).toFloat()
                val y2 = (cy + outerTickR * sin(rad)).toFloat()
                canvas.drawLine(x1, y1, x2, y2, tickPaint)
            }

            canvas.drawArc(rect, 135f, 270f, false, trackPaint)
            val frac = ((pct ?: 100f).coerceIn(0f, 100f)) / 100f
            val color = arcColorFor(pct, night)
            if (frac > 0f) {
                arcPaint.color = color
                canvas.drawArc(rect, 135f, 270f * frac, false, arcPaint)
            }

            val tipRad = Math.toRadians(135.0 + 270.0 * frac)
            val tipX = (cx + radius * cos(tipRad)).toFloat()
            val tipY = (cy + radius * sin(tipRad)).toFloat()
            dotPaint.color = color
            canvas.drawCircle(tipX, tipY, stroke * 0.65f, dotPaint)

            val mainTxt = if (pct != null) "${pct.roundToInt()}%" else "$reqs"
            val subTxt = if (pct != null) "LEFT" else "REQS"
            canvas.drawText(mainTxt, cx, cy + 3f * density, pctPaint)
            canvas.drawText(subTxt, cx, cy + 17f * density, subInRingPaint)

            canvas.drawText(label, cx, cy + radius + 23f * density, labelPaint)
            val resetLabel = resetText?.let { "↻ $it" } ?: "5h window"
            canvas.drawText(resetLabel, cx, cy + radius + 40f * density, resetPaint)
        }

        return bmp
    }
}
