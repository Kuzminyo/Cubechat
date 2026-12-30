package com.cubechat.cubechat

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import org.torproject.jni.TorService

/**
 * `cubechat/tor`: the Android half of `TorEngine` (`tor_engine.dart`), around
 * the Guardian Project's build of the Tor Project's C tor.
 *
 * Bound rather than started: Android refuses to start a service from the
 * background, and the relays live there with the app swiped away. Binding from
 * a process that is already kept alive ([MeshForegroundService]) is allowed.
 */
class CubechatTorPlugin(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    private val main = Handler(Looper.getMainLooper())

    /** Questions to tor wait for its answer. */
    private val worker = Executors.newSingleThreadExecutor()

    @Volatile private var service: TorService? = null
    private var bound = false

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
            service = (binder as TorService.LocalBinder).service
        }

        override fun onServiceDisconnected(name: ComponentName) {
            service = null
        }
    }

    /** What Dart last asked for; tor itself may still be coming up. */
    @Volatile private var wanted = false

    /** What tor was last told. */
    private var networkOn = true

    init {
        MethodChannel(messenger, "cubechat/tor").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    wanted = true
                    try {
                        bind()
                    } catch (e: Throwable) {
                        result.error("tor", e.message, null)
                        return@setMethodCallHandler
                    }
                    answer(result) { tellNetwork() }
                }
                "stop" -> {
                    wanted = false
                    answer(result) { tellNetwork() }
                }
                "reopen" -> answer(result) {
                    control()?.run {
                        setConf("SocksPort", "0")
                        setConf("SocksPort", "auto")
                    }
                }
                "status" -> answer(result) { status() }
                else -> result.notImplemented()
            }
        }
    }

    private fun answer(result: MethodChannel.Result, what: () -> Any?) {
        worker.execute {
            val answer = runCatching(what)
            main.post {
                answer.fold(
                    { result.success(if (it is Map<*, *>) it else null) },
                    { result.error("tor", it.message ?: it.javaClass.simpleName, null) },
                )
            }
        }
    }

    /** Null until tor has answered on its control socket. */
    private fun control() = service?.takeIf { it.socksPort > 0 }?.torControlConnection

    /**
     * On and off are `DisableNetwork`, never the end of tor: off closes every
     * connection and the SOCKS port. A second exit in one process aborts it,
     * seen on the iPhone's build of the same tor (TorRunner.swift).
     */
    private fun tellNetwork() {
        if (wanted == networkOn) return
        // Not up yet: `status` comes back here once it is.
        val control = control() ?: return
        control.setConf("DisableNetwork", if (wanted) "0" else "1")
        networkOn = wanted
    }

    private fun bind() {
        if (bound) return
        // The library writes a default file of its own first, with the ports
        // everybody knows (9050, 8118); this one overrides it.
        TorService.getTorrc(context).writeText(
            """
            SocksPort auto
            HTTPTunnelPort 0
            ClientOnly 1
            AvoidDiskWrites 1
            DormantCanceledByStartup 1
            """.trimIndent() + "\n",
        )
        bound = context.bindService(
            Intent(context, TorService::class.java),
            connection,
            Context.BIND_AUTO_CREATE,
        )
        if (!bound) throw IllegalStateException("the service did not bind")
    }

    private fun status(): Map<String, Any> {
        tellNetwork()
        val tor = service
        if (tor == null || control() == null || !networkOn) {
            return mapOf("progress" to 0, "socksPort" to 0)
        }
        val phase = tor.getInfo("status/bootstrap-phase")
            ?: throw IllegalStateException("tor does not answer")
        // Asked every time: `socksPort` is what it was at the start, and a tor
        // that was off the network comes back with another.
        val socks = tor.getInfo("net/listeners/socks").orEmpty()
        return mapOf(
            "progress" to number(phase, "PROGRESS=(\\d+)"),
            "socksPort" to number(socks, "127\\.0\\.0\\.1:(\\d+)"),
        )
    }

    private fun number(text: String, pattern: String): Int =
        Regex(pattern).find(text)?.groupValues?.get(1)?.toIntOrNull() ?: 0
}
