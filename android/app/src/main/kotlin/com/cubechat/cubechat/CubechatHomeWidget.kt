package com.cubechat.cubechat

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.net.Uri
import android.os.Bundle
import android.text.format.DateFormat
import android.view.View
import android.widget.RemoteViews
import org.json.JSONObject
import java.io.File
import java.util.Date

/**
 * The home-screen widget: the map picture the app last took, and four
 * buttons (docs/superpowers/specs/2026-12-13-home-widget-design.md).
 *
 * Draws only from two files the app leaves in [dir] — `state.json` with the
 * labels and `map.png` — so it needs no Flutter and no running app. The time
 * on the picture is the file's own modification time, formatted with the
 * phone's 12/24-hour setting.
 *
 * Every button is a `cubechat://widget/<action>` link to [MainActivity],
 * which `app_links` hands to `_openCubechatLink` in `app.dart`. The app lock
 * still stands in front of whatever opens.
 */
class CubechatHomeWidget : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        manager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        val views = build(context)
        for (id in appWidgetIds) manager.updateAppWidget(id, views)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        manager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        manager.updateAppWidget(appWidgetId, build(context))
    }

    companion object {
        private const val TAG = "CubechatHomeWidget"

        fun dir(context: Context): File = File(context.filesDir, "home_widget")

        fun stateFile(context: Context): File = File(dir(context), "state.json")

        fun mapFile(context: Context): File = File(dir(context), "map.png")

        /** Redraw every placed widget from the files as they are now. */
        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, CubechatHomeWidget::class.java),
            )
            if (ids.isEmpty()) return
            val views = build(context)
            for (id in ids) manager.updateAppWidget(id, views)
        }

        private fun build(context: Context): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.home_widget)
            val labels = readLabels(context)
            labels["radio"]?.let { views.setTextViewText(R.id.home_widget_radio_label, it) }
            labels["airdrop"]?.let { views.setTextViewText(R.id.home_widget_airdrop_label, it) }
            labels["qr"]?.let { views.setTextViewText(R.id.home_widget_qr_label, it) }
            labels["map"]?.let { views.setTextViewText(R.id.home_widget_map_label, it) }

            val file = mapFile(context)
            val picture = if (file.exists()) loadRounded(file) else null
            if (picture != null) {
                views.setImageViewBitmap(R.id.home_widget_map, picture)
                views.setTextViewText(
                    R.id.home_widget_map_time,
                    DateFormat.getTimeFormat(context).format(Date(file.lastModified())),
                )
                views.setViewVisibility(R.id.home_widget_map_frame, View.VISIBLE)
                views.setViewVisibility(R.id.home_widget_header, View.GONE)
            } else {
                views.setViewVisibility(R.id.home_widget_map_frame, View.GONE)
                views.setViewVisibility(R.id.home_widget_header, View.VISIBLE)
            }

            views.setOnClickPendingIntent(R.id.home_widget_radio, link(context, "radio", 1))
            views.setOnClickPendingIntent(R.id.home_widget_airdrop, link(context, "airdrop", 2))
            views.setOnClickPendingIntent(R.id.home_widget_qr, link(context, "qr", 3))
            views.setOnClickPendingIntent(R.id.home_widget_map_button, link(context, "map", 4))
            views.setOnClickPendingIntent(R.id.home_widget_map_frame, link(context, "map", 4))
            views.setOnClickPendingIntent(R.id.home_widget_header, link(context, "open", 5))
            return views
        }

        private fun readLabels(context: Context): Map<String, String> {
            val file = stateFile(context)
            if (!file.exists()) return emptyMap()
            return try {
                val json = JSONObject(file.readText())
                listOf("radio", "airdrop", "qr", "map")
                    .mapNotNull { key -> json.optString(key).takeIf { it.isNotBlank() }?.let { key to it } }
                    .toMap()
            } catch (e: Exception) {
                android.util.Log.w(TAG, "state unreadable", e)
                emptyMap()
            }
        }

        /**
         * The picture with its corners rounded into it.
         *
         * RemoteViews cannot clip an ImageView before Android 12, so the
         * rounding is in the pixels. The radius is a share of the width
         * because the picture is scaled to the widget, whatever its size.
         */
        private fun loadRounded(file: File): Bitmap? {
            val source = try {
                BitmapFactory.decodeFile(file.path)
            } catch (e: Exception) {
                android.util.Log.w(TAG, "map unreadable", e)
                null
            } ?: return null
            val out = Bitmap.createBitmap(source.width, source.height, Bitmap.Config.ARGB_8888)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                shader = BitmapShader(source, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
            }
            val radius = source.width * 0.045f
            Canvas(out).drawRoundRect(
                RectF(0f, 0f, source.width.toFloat(), source.height.toFloat()),
                radius,
                radius,
                paint,
            )
            source.recycle()
            return out
        }

        private fun link(context: Context, action: String, code: Int): PendingIntent {
            val intent = Intent(
                Intent.ACTION_VIEW,
                Uri.parse("cubechat://widget/$action"),
                context,
                MainActivity::class.java,
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            return PendingIntent.getActivity(
                context,
                // One request code per button: PendingIntents that differ only
                // in their data are still matched as one by some launchers, and
                // every button would then open the last link set.
                7100 + code,
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }
    }
}
