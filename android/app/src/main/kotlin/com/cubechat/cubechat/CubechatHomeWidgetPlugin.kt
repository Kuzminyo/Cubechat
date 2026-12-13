package com.cubechat.cubechat

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * `cubechat/home_widget`: where the app leaves what [CubechatHomeWidget]
 * draws (home_widget_bridge.dart on the Dart side).
 *
 * On the application's engine, not the Activity's, like the other channels
 * in [MainApplication]: a wipe can run with no Activity alive, and its
 * `clear` must still reach the files.
 *
 * Files are written to a temporary name and renamed into place, so a
 * launcher redrawing at the wrong moment reads the old picture or the new
 * one, never half of one.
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
                    CubechatHomeWidget.refresh(context)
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
            "setState" -> {
                val json = call.argument<String>("json") ?: return
                write(CubechatHomeWidget.stateFile(context), json.toByteArray())
            }
            "setMap" -> {
                val png = call.argument<ByteArray>("png")
                val file = CubechatHomeWidget.mapFile(context)
                if (png == null) file.delete() else write(file, png)
            }
            "clear" -> CubechatHomeWidget.dir(context).deleteRecursively()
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
