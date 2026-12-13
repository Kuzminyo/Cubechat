package com.cubechat.cubechat

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.RemoteViews
import android.widget.RemoteViewsService
import org.json.JSONObject
import java.io.File

/**
 * The walkie-talkie widget: a button that opens the radio, and the groups and
 * contacts under it in a list that scrolls
 * (docs/superpowers/specs/2026-12-13-home-widget-design.md).
 *
 * The list is `radio.json` in [CubechatHomeWidget.dir], written by the app
 * whenever its groups or contacts change. A row is
 * `cubechat://widget/radio?group=<tag>` or `?contact=<id>`: the radio,
 * tuned to it. Talking is still the app's own button — a widget sees taps,
 * not a finger held down, and the microphone is only the app's while it is
 * open.
 */
class CubechatRadioWidget : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        manager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (id in appWidgetIds) manager.updateAppWidget(id, build(context, id))
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        manager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        manager.updateAppWidget(appWidgetId, build(context, appWidgetId))
    }

    companion object {
        private const val TAG = "CubechatRadioWidget"

        fun stateFile(context: Context): File =
            File(CubechatHomeWidget.dir(context), "radio.json")

        /** Redraw every placed walkie-talkie widget, list included. */
        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, CubechatRadioWidget::class.java),
            )
            if (ids.isEmpty()) return
            for (id in ids) manager.updateAppWidget(id, build(context, id))
            @Suppress("DEPRECATION")
            manager.notifyAppWidgetViewDataChanged(ids, R.id.home_widget_radio_list)
        }

        fun readState(context: Context): JSONObject? {
            val file = stateFile(context)
            if (!file.exists()) return null
            return try {
                JSONObject(file.readText())
            } catch (e: Exception) {
                android.util.Log.w(TAG, "state unreadable", e)
                null
            }
        }

        private fun build(context: Context, id: Int): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.home_widget_radio)
            val state = readState(context)
            state?.optString("title")?.takeIf { it.isNotBlank() }?.let {
                views.setTextViewText(R.id.home_widget_radio_title, it)
            }
            state?.optString("empty")?.takeIf { it.isNotBlank() }?.let {
                views.setTextViewText(R.id.home_widget_radio_empty, it)
            }

            // The list's rows come from the service; the widget id in the
            // intent's data keeps one widget's adapter from being reused for
            // another.
            val adapter = Intent(context, CubechatRadioWidgetService::class.java).apply {
                putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
                data = Uri.parse(toUri(Intent.URI_INTENT_SCHEME))
            }
            @Suppress("DEPRECATION")
            views.setRemoteAdapter(R.id.home_widget_radio_list, adapter)
            views.setEmptyView(R.id.home_widget_radio_list, R.id.home_widget_radio_empty)

            views.setOnClickPendingIntent(
                R.id.home_widget_radio_open,
                CubechatHomeWidget.open(context, "cubechat://widget/radio", 2),
            )
            // Every row fills in its own link. Mutable, because a fill-in is
            // a change to the intent; explicit, so only MainActivity can
            // receive it.
            val template = Intent(Intent.ACTION_VIEW)
                .setClass(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            views.setPendingIntentTemplate(
                R.id.home_widget_radio_list,
                PendingIntent.getActivity(
                    context,
                    7200,
                    template,
                    PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                ),
            )
            return views
        }
    }
}

/** The rows of [CubechatRadioWidget]'s list, read from `radio.json`. */
class CubechatRadioWidgetService : RemoteViewsService() {
    override fun onGetViewFactory(intent: Intent): RemoteViewsFactory =
        Rows(applicationContext)

    private class Row(val kind: String, val id: String, val name: String)

    private class Rows(private val context: Context) : RemoteViewsFactory {
        private var rows: List<Row> = emptyList()

        override fun onCreate() = Unit

        override fun onDataSetChanged() {
            val items = CubechatRadioWidget.readState(context)?.optJSONArray("items")
            rows = if (items == null) {
                emptyList()
            } else {
                (0 until items.length()).mapNotNull { index ->
                    val item = items.optJSONObject(index) ?: return@mapNotNull null
                    val id = item.optString("id")
                    if (id.isBlank()) return@mapNotNull null
                    Row(item.optString("kind"), id, item.optString("name"))
                }
            }
        }

        override fun onDestroy() {
            rows = emptyList()
        }

        override fun getCount(): Int = rows.size

        override fun getViewAt(position: Int): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.home_widget_radio_row)
            val row = rows.getOrNull(position) ?: return views
            views.setTextViewText(R.id.home_widget_radio_row_name, row.name)
            val group = row.kind == "group"
            views.setViewVisibility(
                R.id.home_widget_radio_row_icon,
                if (group) android.view.View.VISIBLE else android.view.View.GONE,
            )
            views.setViewVisibility(
                R.id.home_widget_radio_row_initial,
                if (group) android.view.View.GONE else android.view.View.VISIBLE,
            )
            if (!group) {
                val initial = row.name.trim().let {
                    if (it.isEmpty()) "?" else String(Character.toChars(it.codePointAt(0))).uppercase()
                }
                views.setTextViewText(R.id.home_widget_radio_row_initial, initial)
            }
            val link = if (group) {
                "cubechat://widget/radio?group=${Uri.encode(row.id)}"
            } else {
                "cubechat://widget/radio?contact=${Uri.encode(row.id)}"
            }
            views.setOnClickFillInIntent(
                R.id.home_widget_radio_row,
                Intent().setData(Uri.parse(link)),
            )
            return views
        }

        override fun getLoadingView(): RemoteViews? = null

        override fun getViewTypeCount(): Int = 1

        override fun getItemId(position: Int): Long = position.toLong()

        override fun hasStableIds(): Boolean = false
    }
}
