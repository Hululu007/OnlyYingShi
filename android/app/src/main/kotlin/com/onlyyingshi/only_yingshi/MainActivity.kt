package com.onlyyingshi.only_yingshi

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Dart <-> :node process bridge.
 *
 * startNode(bundlePath, dataDir): extracts host_runner.js from Flutter
 * assets, binds NodeService (spawning the :node process), asks it to
 * start embedded libnode, and completes with the loopback port once the
 * service reports MSG_PORT. Errors (libnode load failure, bundle exit
 * before port, timeout, :node process death) complete with an error
 * verbatim - never a fake port.
 *
 * stopNode: tells the service to kill its own process (Node cannot
 * restart in-process), unbinds, and the next startNode binds fresh.
 * That is also the crash-recovery path.
 */
class MainActivity : FlutterActivity() {
    private var nodeMessenger: Messenger? = null
    private var bound = false
    private var pendingResult: MethodChannel.Result? = null
    private var pendingStart: Message? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private val replyMessenger = Messenger(Handler(Looper.getMainLooper()) { msg ->
        val result = pendingResult
        pendingResult = null
        when (msg.what) {
            NodeService.MSG_PORT -> result?.success(msg.data.getInt("port"))
            NodeService.MSG_ERROR -> result?.error(
                "NODE_START_FAILED", msg.data.getString("error"), null
            )
        }
        true
    })

    // Fresh ServiceConnection per bind: after stopNode kills the :node
    // process, its disconnect callback must not fail a newer start.
    private var connection: ServiceConnection? = null

    private fun newConnection(): ServiceConnection {
        lateinit var conn: ServiceConnection
        conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            if (connection !== conn) return
            nodeMessenger = Messenger(service)
            bound = true
            pendingStart?.let { start ->
                pendingStart = null
                try {
                    nodeMessenger?.send(start)
                } catch (e: Exception) {
                    failPending("NODE_IPC", e.message)
                }
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            if (connection !== conn) return
            // :node process died (crash or stop). If a start was still
            // pending, surface it instead of hanging Dart forever.
            nodeMessenger = null
            bound = false
            connection = null
            failPending("NODE_PROCESS_DIED", "node process exited before reporting a port")
        }
        }
        return conn
    }

    private fun failPending(code: String, message: String?) {
        val result = pendingResult
        pendingResult = null
        pendingStart = null
        result?.error(code, message, null)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.onlyyingshi.only_yingshi/node"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startNode" -> startNode(
                    call.argument<String>("bundlePath"),
                    call.argument<String>("dataDir"),
                    result,
                )
                "stopNode" -> {
                    stopNode()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun startNode(bundlePath: String?, dataDir: String?, result: MethodChannel.Result) {
        if (bundlePath.isNullOrEmpty() || dataDir.isNullOrEmpty()) {
            result.error("BAD_ARGS", "bundlePath/dataDir required", null)
            return
        }
        if (pendingResult != null) {
            result.error("NODE_BUSY", "a node start is already in progress", null)
            return
        }
        val runnerPath = try {
            extractHostRunner()
        } catch (e: Exception) {
            result.error("NODE_RUNNER", "host_runner.js extract failed: ${e.message}", null)
            return
        }
        pendingResult = result
        val msg = Message.obtain(null, NodeService.MSG_START)
        msg.replyTo = replyMessenger
        msg.data.putString("bundlePath", bundlePath)
        msg.data.putString("dataDir", dataDir)
        msg.data.putString("runnerPath", runnerPath)
        // Safety net above NodeService's own 90s port timeout.
        mainHandler.postDelayed({
            if (pendingResult === result) {
                failPending("NODE_TIMEOUT", "node start timed out")
                stopNode()
            }
        }, 120_000)
        val messenger = nodeMessenger
        if (bound && messenger != null) {
            try {
                messenger.send(msg)
            } catch (e: Exception) {
                failPending("NODE_IPC", e.message)
            }
        } else {
            pendingStart = msg
            val conn = newConnection()
            connection = conn
            bindService(Intent(this, NodeService::class.java), conn, Context.BIND_AUTO_CREATE)
        }
    }

    private fun stopNode() {
        try {
            nodeMessenger?.send(Message.obtain(null, NodeService.MSG_STOP))
        } catch (_: Exception) {
        }
        connection?.let { conn ->
            try {
                unbindService(conn)
            } catch (_: Exception) {
            }
        }
        connection = null
        bound = false
        nodeMessenger = null
        stopService(Intent(this, NodeService::class.java))
    }

    private fun extractHostRunner(): String {
        val out = File(filesDir, "host_runner.js")
        assets.open("flutter_assets/assets/host/host_runner.js").use { input ->
            out.outputStream().use { input.copyTo(it) }
        }
        return out.absolutePath
    }
}
