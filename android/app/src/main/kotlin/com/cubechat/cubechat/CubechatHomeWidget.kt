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
import android.os.Build
import android.os.Bundle
import android.text.format.DateUtils
import android.view.View
import android.widget.RemoteViews
import org.json.JSONObject
import java.io.File

/**
 * The map widget: the person it follows — you, or a friend chosen in the
 * map's friends sheet — at the middle of a picture of the map, edge to edge
 * (docs/superpowers/specs/2026-12-13-home-widget-design.md).
 *
 * Draws only from two files the app leaves in [dir] — `map.json` with the
 * name, the time of the position and the line for no picture, and
 * `map.png` — so it needs no Flutter and no running app.
 *
 * A tap is `cubechat://widget/map?focus=<chat id>`, which `app_links` hands
 * to `_openCubechatLink` in `app.dart`: the map, on that person. The app lock
 * still stands in front of it.
 *
 * The class keeps the name of the first widget, which had the map and four
 * buttons: a widget already on somebody's home screen is this one now.
 */
class CubechatHomeWidget : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        manager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (id in appWidgetIds) manager.updateAppWidget(id, build(context, manager, id))
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        manager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        manager.updateAppWidget(appWidgetId, build(context, manager, appWidgetId))
    }

    companion object {
        private const val TAG = "CubechatHomeWidget"

        fun dir(context: Context): File = File(context.filesDir, "home_widget")

        fun mapStateFile(context: Context): File = File(dir(context), "map.json")

        fun mapFile(context: Context): File = File(dir(context), "map.png")

        /** Redraw every placed map widget from the files as they are now. */
        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, CubechatHomeWidget::class.java),
            )
            for (id in ids) manager.updateAppWidget(id, build(context, manager, id))
        }

        private fun build(context: Context, manager: AppWidgetManager, id: Int): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.home_widget)
            val state = readState(context)
            val name = state?.optString("name").orEmpty()
            val focus = state?.optString("focus").orEmpty()
            val empty = state?.optString("empty").orEmpty()
            val at = state?.optLong("at") ?: 0L

            val file = mapFile(context)
            val picture = if (file.exists()) loadPicture(file, manager, id) else null
            if (picture != null) {
                views.setImageViewBitmap(R.id.home_widget_map, picture)
                views.setViewVisibility(R.id.home_widget_map, View.VISIBLE)
                views.setViewVisibility(R.id.home_widget_empty, View.GONE)
            } else {
                views.setViewVisibility(R.id.home_widget_map, View.GONE)
                views.setViewVisibility(R.id.home_widget_empty, View.VISIBLE)
                if (empty.isNotBlank()) {
                    views.setTextViewText(R.id.home_widget_empty_text, empty)
                }
            }

            val caption = caption(context, name, at)
            if (caption.isNotEmpty()) {
                views.setTextViewText(R.id.home_widget_caption, caption)
                views.setViewVisibility(R.id.home_widget_caption, View.VISIBLE)
            } else {
                views.setViewVisibility(R.id.home_widget_caption, View.GONE)
            }

            val link = if (focus.isEmpty()) {
                "cubechat://widget/map"
            } else {
                "cubechat://widget/map?focus=${Uri.encode(focus)}"
            }
            views.setOnClickPendingIntent(android.R.id.background, open(context, link, 1))
            return views
        }

        /**
         * "Anna · 14:32" — with the date as well once it is not today, since
         * a position from yesterday read as a time alone would look current.
         */
        private fun caption(context: Context, name: String, at: Long): String {
            if (at <= 0L) return name
            var flags = DateUtils.FORMAT_SHOW_TIME
            if (!DateUtils.isToday(at)) {
                flags = flags or DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH
            }
            val time = DateUtils.formatDateTime(context, at, flags)
            return if (name.isBlank()) time else "$name · $time"
        }

        private fun readState(context: Context): JSONObject? {
            val file = mapStateFile(context)
            if (!file.exists()) return null
            return try {
                JSONObject(file.readText())
            } catch (e: Exception) {
                android.util.Log.w(TAG, "state unreadable", e)
                null
            }
        }

        /**
         * The picture, with its corners rounded into it before Android 12.
         *
         * From 12 on the root view clips it to the launcher's own radius
         * (clipToOutline on @android:id/background). Before, RemoteViews
         * cannot clip an ImageView, so the rounding is in the pixels: the
         * card's 22dp, as a share of the widget's width in dp, applied to
         * the bitmap's width.
         */
        private fun loadPicture(file: File, manager: AppWidgetManager, id: Int): Bitmap? {
            val source = try {
                BitmapFactory.decodeFile(file.path)
            } catch (e: Exception) {
                android.util.Log.w(TAG, "map unreadable", e)
                null
            } ?: return null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) return source
            val widthDp = manager.getAppWidgetOptions(id)
                .getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0)
                .takeIf { it > 0 } ?: 150
            val out = Bitmap.createBitmap(source.width, source.height, Bitmap.Config.ARGB_8888)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                shader = BitmapShader(source, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
            }
            val radius = source.width * 22f / widthDp
            Canvas(out).drawRoundRect(
                RectF(0f, 0f, source.width.toFloat(), source.height.toFloat()),
                radius,
                radius,
                paint,
            )
            source.recycle()
            return out
        }

        /**
         * A `cubechat://widget/...` link to [MainActivity]. Each widget passes
         * its own [code]: PendingIntents that differ only in their data are
         * still matched as one by some launchers, and a tap would then open
         * whichever link was set last.
         */
        fun open(context: Context, link: String, code: Int): PendingIntent {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(link), context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            return PendingIntent.getActivity(
                context,
                7100 + code,
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }
    }
}
