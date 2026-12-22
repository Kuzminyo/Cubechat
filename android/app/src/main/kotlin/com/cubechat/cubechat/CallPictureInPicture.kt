package com.cubechat.cubechat

import android.app.Activity
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Rational
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The phone's own picture-in-picture window for a video call: leaving the app
 * with the home gesture shrinks the activity into a small window over the
 * home screen, and the call screen draws only their picture in it
 * (`CallHost`, `lib/features/call/presentation/call_screen.dart`).
 *
 * This is the activity itself, made small by the system — not a window drawn
 * over other apps. It needs `android:supportsPictureInPicture` and nothing
 * else: the manifest still has no `SYSTEM_ALERT_WINDOW`, and the comment there
 * says why it must not.
 *
 * Dart says, on `cubechat/call_pip`, `update` with `live` (a call is going on),
 * `track` (their picture is arriving; null in a voice call) and `aspect`.
 * Only a call with their picture arriving arms the window, so a voice call
 * never opens one. Back to Dart: `open` with whether the window is up.
 *
 * A tap on the window brings up its buttons — the microphone, the camera and
 * the red one, "like in Telegram" (2026-12-22). The system draws them and
 * enlarges the window for them itself: no touch inside it ever reaches the
 * app, so they are [RemoteAction]s and not Flutter's. Dart sends what they
 * show (`muted`, `camera`, null without a camera button, and `labels`) and
 * hears a press as `action` with `mute`, `camera` or `end`.
 *
 * Android 12 and later enter on their own as the app goes (`setAutoEnterEnabled`),
 * which is what makes the shrink follow the home gesture smoothly. Android 8
 * to 11 have no such flag, and [onUserLeaveHint] asks instead. Below 8 there is
 * no picture-in-picture at all.
 */
class CallPictureInPicture(private val activity: Activity) {
    private var channel: MethodChannel? = null
    private var presses: BroadcastReceiver? = null

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "update" -> {
                        live = call.argument<Boolean>("live") ?: false
                        armed = live && call.argument<String>("track") != null
                        call.argument<Number>("aspect")?.toDouble()?.let { aspect = it }
                        muted = call.argument<Boolean>("muted") ?: false
                        camera = call.argument<Boolean>("camera")
                        labels = call.argument<Map<String, String>>("labels") ?: emptyMap()
                        result.success(apply())
                    }
                    else -> result.notImplemented()
                }
            }
        }
        listen()
        // A new activity on the long-lived engine: Dart told the last one.
        apply()
        report(isInWindow())
    }

    fun detach() {
        presses?.let {
            try {
                activity.unregisterReceiver(it)
            } catch (_: IllegalArgumentException) {
            }
        }
        presses = null
    }

    /** The window's buttons, pressed: each is a broadcast to this app alone. */
    private fun listen() {
        if (presses != null || !supported()) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val pressed = intent.getStringExtra(EXTRA_BUTTON) ?: return
                channel?.invokeMethod("action", pressed)
            }
        }
        ContextCompat.registerReceiver(
            activity,
            receiver,
            IntentFilter(ACTION_BUTTON),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        presses = receiver
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buttons(): List<RemoteAction> {
        if (!live) return emptyList()
        val all = mutableListOf(
            button(
                MUTE,
                1,
                if (muted) R.drawable.ic_call_mic_off else R.drawable.ic_call_mic,
            ),
        )
        camera?.let { on ->
            all += button(
                CAMERA,
                2,
                if (on) R.drawable.ic_call_camera else R.drawable.ic_call_camera_off,
            )
        }
        all += button(END, 3, R.drawable.ic_call_decline)
        // Android's own limit is three, but a vendor may set fewer. The red
        // button is kept then: ending the call cannot wait for the app.
        return all.takeLast(activity.maxNumPictureInPictureActions)
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun button(name: String, code: Int, drawable: Int): RemoteAction {
        val label = labels[name] ?: name
        return RemoteAction(
            // White whatever the glyph is: mic_off is dark, for its white disc
            // on the lock screen, and not every vendor tints these itself.
            Icon.createWithResource(activity, drawable).setTint(Color.WHITE),
            label,
            label,
            PendingIntent.getBroadcast(
                activity,
                // Its own code: PendingIntents that differ only in an extra
                // are one and the same.
                code,
                Intent(ACTION_BUTTON)
                    .setPackage(activity.packageName)
                    .putExtra(EXTRA_BUTTON, name),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            ),
        )
    }

    /** Whether this phone, and the person's settings for this app, allow it. */
    private fun supported(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    private fun params(): PictureInPictureParams? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        // Android refuses a ratio outside 1:2.39 to 2.39:1 with an exception.
        val clamped = aspect.coerceIn(1 / 2.38, 2.38)
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(Rational((clamped * 10_000).toInt(), 10_000))
            .setActions(buttons())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(armed)
        }
        return builder.build()
    }

    private fun apply(): Boolean {
        if (!supported()) return false
        return try {
            params()?.let { activity.setPictureInPictureParams(it) }
            // The call ended with the window up: there is nothing left to show
            // in it. Moving the task back closes the window the way its own
            // close button does — the activity stops, and stays in recents.
            if (!live && isInWindow()) activity.moveTaskToBack(false)
            true
        } catch (error: Exception) {
            // Turned off for this app in the phone's settings, or a vendor
            // that refuses it: the call goes on without a window.
            android.util.Log.w(TAG, "picture-in-picture params refused", error)
            false
        }
    }

    /** Android 8 to 11: leaving by the home button or the recents gesture. */
    fun onUserLeaveHint() {
        if (!armed || !supported()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            params()?.let { activity.enterPictureInPictureMode(it) }
        } catch (error: Exception) {
            android.util.Log.w(TAG, "picture-in-picture refused", error)
        }
    }

    /**
     * [intent], about to be started by the app itself: a file picker, the
     * share sheet, the camera. To Android that is the person leaving, and with
     * a video call going the app shrank into the window under the very picker
     * it had opened. `NO_USER_ACTION` is Android's own way to say it was not:
     * no [onUserLeaveHint], and no entering on its own on 12 and later.
     */
    fun launching(intent: Intent): Intent {
        if (armed) intent.addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION)
        return intent
    }

    fun onModeChanged(inWindow: Boolean) = report(inWindow)

    private fun isInWindow(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && activity.isInPictureInPictureMode

    private fun report(inWindow: Boolean) {
        channel?.invokeMethod("open", inWindow)
    }

    companion object {
        private const val TAG = "CubechatCallPip"
        const val CHANNEL = "cubechat/call_pip"

        // On the class, not the activity: the engine outlives an activity,
        // and Dart says each of these once, when it changes.
        private var live = false
        private var armed = false
        private var aspect = 9.0 / 16.0
        private var muted = false
        private var camera: Boolean? = null
        private var labels: Map<String, String> = emptyMap()

        private const val ACTION_BUTTON = "com.cubechat.cubechat.CALL_PIP_BUTTON"
        private const val EXTRA_BUTTON = "button"
        private const val MUTE = "mute"
        private const val CAMERA = "camera"
        private const val END = "end"
    }
}
