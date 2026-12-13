package com.cubechat.cubechat

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * `cubechat/home_widget`: where the app leaves what the two widgets draw —
 * [CubechatHomeWidget], the map, and [CubechatRadioWidget], the
 * walkie-talkie (home_widget_bridge.dart on the Dart side).
 *
 * On the application's engine, not the Activity's, like the other channels
 * in [MainApplication]: a wipe can run with no Activity alive, and its
 * `clear` must still reach the files.
 *
 * Files are written to a temporary name and renamed into place, so a
 * launcher redrawing at the wrong moment reads the old file or the new one,
 * never half of one.
 */
class CubechatHomeWidgetPlugin(
    private val context: Context,
    methodChannel: MethodChannel,
) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    init {
        methodChannel.setMethodCallHandler { call, result ->
            worker.execute {
                try {
                    onCall(call)
                    main.post { result.success(null) }
                } catch (e: Exception) {
                    android.util.Log.w("CubechatHomeWidget", "${call.method} failed", e)
                    main.post { result.error("home_widget", e.message, null) }
                }
            }
        }
    }

    private fun onCall(call: MethodCall) {
        when (call.method) {
            "setMap" -> {
                val json = call.argument<String>("json") ?: return
                val png = call.argument<ByteArray>("png")
                val picture = CubechatHomeWidget.mapFile(context)
                if (png == null) picture.delete() else write(picture, png)
                write(CubechatHomeWidget.mapStateFile(context), json.toByteArray())
                // The first widget's labels; nothing reads them any more.
                File(CubechatHomeWidget.dir(context), "state.json").delete()
                CubechatHomeWidget.refresh(context)
            }
            "setMapCaption" -> {
                val json = call.argument<String>("json") ?: return
                write(CubechatHomeWidget.mapStateFile(context), json.toByteArray())
                CubechatHomeWidget.refresh(context)
            }
            "setRadio" -> {
                val json = call.argument<String>("json") ?: return
                write(CubechatRadioWidget.stateFile(context), json.toByteArray())
                CubechatRadioWidget.refresh(context)
            }
            "clear" -> {
                CubechatHomeWidget.dir(context).deleteRecursively()
                CubechatHomeWidget.refresh(context)
                CubechatRadioWidget.refresh(context)
            }
            else -> Unit
        }
    }

    private fun write(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeBytes(bytes)
        if (!tmp.renameTo(target)) {
            target.delete()
            tmp.renameTo(target)
        }
    }
}
