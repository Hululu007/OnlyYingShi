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
 * Dart <-> :node process bridge, with an explicit start/stop state
 * machine (idle / starting / running / stopping).
 *
 * Root-cause fix for the real-device "node already started in this
 * process" error: previously a failed start left the :node process
 * bound and marked started, Dart created a fresh host object per
 * attempt (so nothing ever called stop), and the retry was sent to
 * the same live process, which rejected it forever. Now:
 *  - start is idempotent: same bundle while running returns the
 *    cached port; concurrent same-bundle starts merge;
 *  - a different bundle (or a start queued during stop) first stops
 *    the old process and waits for its death to be confirmed via
 *    onServiceDisconnected before binding a fresh one;
 *  - a start error moves to stopping and kills the :node process, so
 *    retry always binds fresh;
 *  - stopNode completes only after process death (5s safety timeout),
 *    so Dart can safely start again immediately after awaiting it;
 *  - replies carry a requestId so a stale reply from a previous
 *    generation cannot complete a newer start.
 */
class MainActivity : FlutterActivity() {
    private enum class NodeState { IDLE, STARTING, RUNNING, STOPPING }

    private data class QueuedStart(
        val bundlePath: String,
        val dataDir: String,
        val results: MutableList<MethodChannel.Result>,
    )

    private var state = NodeState.IDLE
    private var nodeMessenger: Messenger? = null
    private var bound = false
    private var connection: ServiceConnection? = null
    private var currentBundle: String? = null
    private var currentDataDir: String? = null
    private var currentPort: Int? = null
    private var generation = 0
    private val pendingResults = mutableListOf<MethodChannel.Result>()
    private var pendingStart: Message? = null
    private val stopWaiters = mutableListOf<MethodChannel.Result?>()
    private var queuedStart: QueuedStart? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private val replyMessenger = Messenger(Handler(Looper.getMainLooper()) { msg ->
        // Ignore stale replies from an earlier generation (e.g. a
        // start that already timed out and was cleaned up).
        if (msg.data.getInt("requestId") == generation) when (msg.what) {
            NodeService.MSG_PORT -> {
                if (state == NodeState.STARTING) {
                    val port = msg.data.getInt("port")
                    state = NodeState.RUNNING
                    currentPort = port
                    val results = pendingResults.toList()
                    pendingResults.clear()
                    results.forEach { it.success(port) }
                }
            }
            NodeService.MSG_ERROR -> {
                if (state == NodeState.STARTING) {
                    val error = msg.data.getString("error")
                    val results = pendingResults.toList()
                    pendingResults.clear()
                    results.forEach { it.error("NODE_START_FAILED", error, null) }
                    // The :node process is poisoned (Node starts once
                    // per process): kill it so retry binds fresh.
                    beginStop(null)
                }
            }
        }
        true
    })

    // Fresh ServiceConnection per bind: after stop kills the :node
    // process, its disconnect callback must not fail a newer start.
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
                        failStart("NODE_IPC", e.message)
                    }
                }
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                if (connection !== conn) return
                // :node process died (stop, crash, or failure cleanup).
                nodeMessenger = null
                bound = false
                connection = null
                when (state) {
                    NodeState.STOPPING -> finishStop()
                    NodeState.STARTING ->
                        failStart("NODE_PROCESS_DIED", "node process exited before reporting a port")
                    NodeState.RUNNING -> {
                        // Crashed while serving: next start binds fresh.
                        state = NodeState.IDLE
                        currentPort = null
                        currentBundle = null
                        currentDataDir = null
                    }
                    NodeState.IDLE -> Unit
                }
            }
        }
        return conn
    }

    private fun failStart(code: String, message: String?) {
        val results = pendingResults.toList()
        pendingResults.clear()
        pendingStart = null
        results.forEach { it.error(code, message, null) }
        if (state == NodeState.STARTING) beginStop(null)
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
                "stopNode" -> beginStop(result)
                else -> result.notImplemented()
            }
        }
    }

    private fun startNode(bundlePath: String?, dataDir: String?, result: MethodChannel.Result) {
        if (bundlePath.isNullOrEmpty() || dataDir.isNullOrEmpty()) {
            result.error("BAD_ARGS", "bundlePath/dataDir required", null)
            return
        }
        val sameTarget = currentBundle == bundlePath && currentDataDir == dataDir
        when (state) {
            NodeState.RUNNING -> {
                if (sameTarget && currentPort != null) {
                    result.success(currentPort)
                } else {
                    queueStart(bundlePath, dataDir, result)
                    beginStop(null)
                }
            }
            NodeState.STARTING -> {
                if (sameTarget) {
                    pendingResults.add(result)
                } else {
                    queueStart(bundlePath, dataDir, result)
                    // Cancel the in-flight start; its waiters get a
                    // clear error instead of hanging.
                    val results = pendingResults.toList()
                    pendingResults.clear()
                    results.forEach {
                        it.error("NODE_SUPERSEDED", "start superseded by another source", null)
                    }
                    beginStop(null)
                }
            }
            NodeState.STOPPING -> queueStart(bundlePath, dataDir, result)
            NodeState.IDLE -> beginStart(bundlePath, dataDir, mutableListOf(result))
        }
    }

    private fun queueStart(bundlePath: String, dataDir: String, result: MethodChannel.Result) {
        val queued = queuedStart
        if (queued != null && queued.bundlePath == bundlePath && queued.dataDir == dataDir) {
            queued.results.add(result)
        } else {
            queued?.results?.forEach {
                it.error("NODE_SUPERSEDED", "start superseded by another source", null)
            }
            queuedStart = QueuedStart(bundlePath, dataDir, mutableListOf(result))
        }
    }

    private fun beginStart(
        bundlePath: String,
        dataDir: String,
        results: MutableList<MethodChannel.Result>,
    ) {
        val runnerPath = try {
            extractHostRunner()
        } catch (e: Exception) {
            results.forEach {
                it.error("NODE_RUNNER", "host_runner.js extract failed: ${e.message}", null)
            }
            return
        }
        state = NodeState.STARTING
        currentBundle = bundlePath
        currentDataDir = dataDir
        currentPort = null
        pendingResults.addAll(results)
        val gen = ++generation
        val msg = Message.obtain(null, NodeService.MSG_START)
        msg.replyTo = replyMessenger
        msg.data.putString("bundlePath", bundlePath)
        msg.data.putString("dataDir", dataDir)
        msg.data.putString("runnerPath", runnerPath)
        msg.data.putInt("requestId", gen)
        // Safety net above NodeService's own 90s port timeout.
        mainHandler.postDelayed({
            if (state == NodeState.STARTING && generation == gen) {
                failStart("NODE_TIMEOUT", "node start timed out")
            }
        }, 120_000)
        val messenger = nodeMessenger
        if (bound && messenger != null) {
            try {
                messenger.send(msg)
            } catch (e: Exception) {
                failStart("NODE_IPC", e.message)
            }
        } else {
            pendingStart = msg
            val conn = newConnection()
            connection = conn
            bindService(Intent(this, NodeService::class.java), conn, Context.BIND_AUTO_CREATE)
        }
    }

    /** Stop and wait for :node death; completes [result] afterwards. */
    private fun beginStop(result: MethodChannel.Result?) {
        when (state) {
            NodeState.IDLE -> {
                cleanupBinding()
                result?.success(null)
            }
            NodeState.STOPPING -> stopWaiters.add(result)
            NodeState.STARTING, NodeState.RUNNING -> {
                if (state == NodeState.STARTING && pendingResults.isNotEmpty()) {
                    // Explicit stop during start (not the error path,
                    // which clears pending first): fail the waiters.
                    val results = pendingResults.toList()
                    pendingResults.clear()
                    results.forEach {
                        it.error("NODE_STOPPED", "node start cancelled by stop", null)
                    }
                }
                state = NodeState.STOPPING
                stopWaiters.add(result)
                pendingStart = null
                try {
                    nodeMessenger?.send(Message.obtain(null, NodeService.MSG_STOP))
                } catch (_: Exception) {
                }
                if (!bound) {
                    // Bind never completed: nothing to wait for.
                    finishStop()
                    return
                }
                // Safety timeout: if death is never confirmed, unbind
                // and proceed; NodeService idempotency covers a
                // same-bundle rebind to a lingering process.
                val conn = connection
                mainHandler.postDelayed({
                    if (state == NodeState.STOPPING && connection === conn) {
                        finishStop()
                    }
                }, 5_000)
            }
        }
    }

    private fun finishStop() {
        cleanupBinding()
        state = NodeState.IDLE
        currentPort = null
        currentBundle = null
        currentDataDir = null
        val waiters = stopWaiters.toList()
        stopWaiters.clear()
        waiters.forEach { it?.success(null) }
        queuedStart?.let { queued ->
            queuedStart = null
            beginStart(queued.bundlePath, queued.dataDir, queued.results)
        }
    }

    private fun cleanupBinding() {
        connection?.let { conn ->
            try {
                unbindService(conn)
            } catch (_: Exception) {
            }
        }
        connection = null
        bound = false
        nodeMessenger = null
        try {
            stopService(Intent(this, NodeService::class.java))
        } catch (_: Exception) {
        }
    }

    private fun extractHostRunner(): String {
        val out = File(filesDir, "host_runner.js")
        assets.open("flutter_assets/assets/host/host_runner.js").use { input ->
            out.outputStream().use { input.copyTo(it) }
        }
        return out.absolutePath
    }
}
