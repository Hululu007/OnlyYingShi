package com.onlyyingshi.only_yingshi

import android.app.Service
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.Process
import java.io.File
import kotlin.concurrent.thread

/**
 * Runs in the `:node` process (declared in AndroidManifest).
 *
 * Why a separate process: Node can start only once per process, and a
 * crashing/misbehaving user-imported bundle must not take the UI down.
 * Switching sources / crash recovery = kill this process, bind a fresh
 * one. Business traffic goes over loopback HTTP; IPC here is only
 * start/stop + port/error reporting.
 *
 * Start flow: MainActivity sends MSG_START with bundle/data/runner paths
 * and a replyTo Messenger. We launch libnode on a thread running
 * host_runner.js (same contract as desktop); it writes the loopback
 * port to ONLY_PORT_FILE, which we poll and report as MSG_PORT.
 * If Node exits before writing a port, we report MSG_ERROR with the
 * exit code instead of hanging or faking success.
 */
class NodeService : Service() {
    companion object {
        const val MSG_START = 1
        const val MSG_STOP = 2
        const val MSG_PORT = 3
        const val MSG_ERROR = 4
        private const val PORT_TIMEOUT_MS = 90_000L
    }

    @Volatile private var started = false
    @Volatile private var nodeExitCode: Int? = null

    private val handler = Handler(Looper.getMainLooper()) { msg: Message ->
        when (msg.what) {
            MSG_START -> {
                val replyTo = msg.replyTo
                if (started) {
                    replyError(replyTo, "node already started in this process")
                } else {
                    started = true
                    startNode(msg.data, replyTo)
                }
                true
            }
            MSG_STOP -> {
                // Node cannot be stopped/restarted in-process; killing
                // our own :node process is the stop mechanism.
                Process.killProcess(Process.myPid())
                true
            }
            else -> false
        }
    }

    private val messenger = Messenger(handler)

    override fun onBind(intent: Intent?): IBinder = messenger.binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int =
        START_NOT_STICKY

    private fun startNode(data: Bundle, replyTo: Messenger?) {
        val bundlePath = data.getString("bundlePath").orEmpty()
        val dataDir = data.getString("dataDir").orEmpty()
        val runnerPath = data.getString("runnerPath").orEmpty()
        if (bundlePath.isEmpty() || dataDir.isEmpty() || runnerPath.isEmpty()) {
            replyError(replyTo, "bundlePath/dataDir/runnerPath required")
            return
        }
        val dataFile = File(dataDir).apply { mkdirs() }
        val tmpDir = File(cacheDir, "node-tmp").apply { mkdirs() }
        val portFile = File(dataFile, ".only-port")
        portFile.delete()

        thread(name = "only-node", isDaemon = true) {
            val code = try {
                NodeBridge.nativeStartNode(
                    runnerPath, bundlePath, dataFile.absolutePath,
                    tmpDir.absolutePath, portFile.absolutePath,
                )
            } catch (t: Throwable) {
                // UnsatisfiedLinkError etc.: libnode missing/broken.
                nodeExitCode = -1
                replyError(replyTo, "libnode failed to start: ${t.message}")
                return@thread
            }
            nodeExitCode = code
        }

        thread(name = "only-node-port", isDaemon = true) {
            val deadline = System.currentTimeMillis() + PORT_TIMEOUT_MS
            while (System.currentTimeMillis() < deadline) {
                val port = portFile.takeIf { it.exists() }
                    ?.readText()?.trim()?.toIntOrNull()
                if (port != null && port > 0) {
                    reply(replyTo, MSG_PORT) { putInt("port", port) }
                    return@thread
                }
                nodeExitCode?.let { code ->
                    replyError(replyTo, "node exited ($code) before reporting a port")
                    return@thread
                }
                Thread.sleep(100)
            }
            replyError(replyTo, "node did not report a port within ${PORT_TIMEOUT_MS / 1000}s")
        }
    }

    private fun reply(to: Messenger?, what: Int, fill: Bundle.() -> Unit) {
        if (to == null) return
        val msg = Message.obtain(null, what)
        msg.data = Bundle().apply(fill)
        try {
            to.send(msg)
        } catch (_: Exception) {
            // Main process gone; nothing useful to do.
        }
    }

    private fun replyError(to: Messenger?, message: String) =
        reply(to, MSG_ERROR) { putString("error", message) }
}
