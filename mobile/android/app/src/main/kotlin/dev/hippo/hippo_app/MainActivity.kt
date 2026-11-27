package dev.hippo.hippo_app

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
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val CHANNEL_NAME = "dev.hippo.hippo_app/quota_notification"
        private const val NOTIF_CHANNEL_ID = "hippo_5h_quota_live"
        private const val NOTIF_ID = 5005
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "showFiveHourOdometer" -> {
                        val title = call.argument<String>("title") ?: "5h AI Quotas"
                        val rawItems = call.argument<List<Map<String, Any?>>>("items") ?: emptyList()
                        showFiveHourOdometer(title, rawItems)
                        result.success(null)
                    }
                    "clearFiveHourOdometer" -> {
                        NotificationManagerCompat.from(this).cancel(NOTIF_ID)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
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

    private fun isNightMode(): Boolean {
        val uiMode = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK
        return uiMode == Configuration.UI_MODE_NIGHT_YES
    }

    private fun showFiveHourOdometer(title: String, items: List<Map<String, Any?>>) {
        if (items.isEmpty()) return
        ensureChannel()

        val night = isNightMode()
        val collapsedBmp = renderCollapsedStrip(items, night)
        val expandedBmp = renderExpandedOdometers(items, night)

        val collapsedViews = RemoteViews(packageName, R.layout.quota_odometer_collapsed).apply {
            setImageViewBitmap(R.id.odometer_strip, collapsedBmp)
        }
        val expandedViews = RemoteViews(packageName, R.layout.quota_odometer_expanded).apply {
            setImageViewBitmap(R.id.odometer_strip_expanded, expandedBmp)
        }

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(this, 0, it, pendingFlags)
        }

        val builder = NotificationCompat.Builder(this, NOTIF_CHANNEL_ID)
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

        if (contentIntent != null) {
            builder.setContentIntent(contentIntent)
        }

        try {
            NotificationManagerCompat.from(this).notify(NOTIF_ID, builder.build())
        } catch (_: SecurityException) {
            // Permission not granted yet.
        }
    }

    private fun arcColorFor(pct: Float?, night: Boolean): Int {
        if (pct == null) return if (night) Color.parseColor("#E4E4E7") else Color.parseColor("#18181B")
        return when {
            pct <= 10f -> Color.parseColor("#EF4444")
            pct <= 25f -> Color.parseColor("#F59E0B")
            else -> if (night) Color.parseColor("#FAFAFA") else Color.parseColor("#111827")
        }
    }

    private fun renderCollapsedStrip(items: List<Map<String, Any?>>, night: Boolean): Bitmap {
        val density = resources.displayMetrics.density.coerceAtLeast(2f)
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

    private fun renderExpandedOdometers(items: List<Map<String, Any?>>, night: Boolean): Bitmap {
        val density = resources.displayMetrics.density.coerceAtLeast(2f)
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

            // Outer odometer tick marks along the 270-degree sweep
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

            // Base arc + active odometer arc
            canvas.drawArc(rect, 135f, 270f, false, trackPaint)
            val frac = ((pct ?: 100f).coerceIn(0f, 100f)) / 100f
            val color = arcColorFor(pct, night)
            if (frac > 0f) {
                arcPaint.color = color
                canvas.drawArc(rect, 135f, 270f * frac, false, arcPaint)
            }

            // Tip indicator dot at current reading
            val tipRad = Math.toRadians(135.0 + 270.0 * frac)
            val tipX = (cx + radius * cos(tipRad)).toFloat()
            val tipY = (cy + radius * sin(tipRad)).toFloat()
            dotPaint.color = color
            canvas.drawCircle(tipX, tipY, stroke * 0.65f, dotPaint)

            // Center reading inside the odometer
            val mainTxt = if (pct != null) "${pct.roundToInt()}%" else "$reqs"
            val subTxt = if (pct != null) "LEFT" else "REQS"
            canvas.drawText(mainTxt, cx, cy + 3f * density, pctPaint)
            canvas.drawText(subTxt, cx, cy + 17f * density, subInRingPaint)

            // Tool name + reset countdown underneath
            canvas.drawText(label, cx, cy + radius + 23f * density, labelPaint)
            val resetLabel = resetText?.let { "↻ $it" } ?: "5h window"
            canvas.drawText(resetLabel, cx, cy + radius + 40f * density, resetPaint)
        }

        return bmp
    }
}
