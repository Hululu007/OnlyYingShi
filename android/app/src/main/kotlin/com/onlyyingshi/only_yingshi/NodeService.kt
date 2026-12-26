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
import java.util.concurrent.atomic.AtomicBoolean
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
 * Start is idempotent: a repeat MSG_START for the same bundle while
 * starting joins the waiter list; once running it immediately replies
 * the same port. (Previously any second start - e.g. user tapping
 * retry after a failure, or auto-start racing a manual start - hit
 * "node already started in this process" forever, because `started`
 * was set before validation and never reset while this process lived.)
 *
 * Failure is terminal for this process: after reporting the error we
 * kill ourselves so every flag dies with the process and the next
 * bind is a genuinely fresh start. Same when Node exits after having
 * reported a port (crash recovery).
 */
class NodeService : Service() {
    companion object {
        const val MSG_START = 1
        const val MSG_STOP = 2
        const val MSG_PORT = 3
        const val MSG_ERROR = 4
        private const val PORT_TIMEOUT_MS = 90_000L
    }

    private data class Waiter(val replyTo: Messenger?, val requestId: Int)

    @Volatile private var started = false
    @Volatile private var runningPort: Int? = null
    @Volatile private var runningBundle: String? = null
    @Volatile private var nodeExitCode: Int? = null
    // Real cause when nativeStartNode throws (e.g. UnsatisfiedLinkError
    // from a missing DT_NEEDED library). Previously this was swallowed
    // into exit code -1 and the UI showed only "node exited (-1)".
    @Volatile private var nodeStartError: String? = null
    @Volatile private var logFile: File? = null
    private val waiters = mutableListOf<Waiter>()
    private val failureHandled = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())

    private val handler = Handler(Looper.getMainLooper()) { msg: Message ->
        when (msg.what) {
            MSG_START -> {
                handleStart(msg)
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

    private fun handleStart(msg: Message) {
        val bundlePath = msg.data.getString("bundlePath").orEmpty()
        val dataDir = msg.data.getString("dataDir").orEmpty()
        val runnerPath = msg.data.getString("runnerPath").orEmpty()
        val waiter = Waiter(msg.replyTo, msg.data.getInt("requestId"))
        // Validate BEFORE marking started: a bad request must not
        // poison this process for every later retry.
        if (bundlePath.isEmpty() || dataDir.isEmpty() || runnerPath.isEmpty()) {
            replyError(waiter, "bundlePath/dataDir/runnerPath required")
            return
        }
        val port = runningPort
        if (port != null) {
            if (runningBundle == bundlePath) {
                reply(waiter, MSG_PORT) { putInt("port", port) }
            } else {
                replyError(waiter, "node is running a different bundle; stop it first")
            }
            return
        }
        if (started) {
            if (runningBundle == bundlePath) {
                synchronized(waiters) { waiters.add(waiter) }
            } else {
                replyError(waiter, "node is starting a different bundle; stop it first")
            }
            return
        }
        started = true
        runningBundle = bundlePath
        synchronized(waiters) { waiters.add(waiter) }
        startNode(bundlePath, dataDir, runnerPath)
    }

    private val messenger = Messenger(handler)

    override fun onBind(intent: Intent?): IBinder = messenger.binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int =
        START_NOT_STICKY

    private fun startNode(bundlePath: String, dataDir: String, runnerPath: String) {
        val dataFile = File(dataDir).apply { mkdirs() }
        val tmpDir = File(cacheDir, "node-tmp").apply { mkdirs() }
        val portFile = File(dataFile, ".only-port")
        portFile.delete()
        // Fresh log per start; C++ dup2s Node stdout/stderr here and
        // host_runner.js appends full stacks via ONLY_ERROR_FILE.
        logFile = File(dataFile, "node.log").apply { delete() }

        thread(name = "only-node", isDaemon = true) {
            val code = try {
                NodeBridge.nativeStartNode(
                    runnerPath, bundlePath, dataFile.absolutePath,
                    tmpDir.absolutePath, portFile.absolutePath,
                )
            } catch (t: Throwable) {
                // UnsatisfiedLinkError etc.: libnode missing/broken.
                // Keep the full cause chain for the error detail;
                // port thread observes nodeExitCode and reports once.
                nodeStartError = generateSequence(t) { it.cause }
                    .joinToString(" <- ") { "${it.javaClass.simpleName}: ${it.message}" }
                    .take(1500)
                -1
            }
            nodeExitCode = code
            if (runningPort != null) {
                // Node exited after serving: die so the main process
                // sees the disconnect and can bind a fresh :node.
                mainHandler.postDelayed(
                    { Process.killProcess(Process.myPid()) }, 300
                )
            }
        }

        thread(name = "only-node-port", isDaemon = true) {
            val deadline = System.currentTimeMillis() + PORT_TIMEOUT_MS
            while (System.currentTimeMillis() < deadline) {
                val port = portFile.takeIf { it.exists() }
                    ?.readText()?.trim()?.toIntOrNull()
                if (port != null && port > 0) {
                    runningPort = port
                    val pending = synchronized(waiters) {
                        val copy = waiters.toList(); waiters.clear(); copy
                    }
                    pending.forEach { w ->
                        reply(w, MSG_PORT) { putInt("port", port) }
                    }
                    return@thread
                }
                nodeExitCode?.let { code ->
                    failAll("node exited ($code) before reporting a port" + errorDetail())
                    return@thread
                }
                Thread.sleep(100)
            }
            failAll("node did not report a port within ${PORT_TIMEOUT_MS / 1000}s" + errorDetail())
        }
    }

    /** Throwable cause + tail of node.log (stdout/stderr/stack), capped. */
    private fun errorDetail(): String {
        val parts = mutableListOf<String>()
        nodeStartError?.let { parts.add(it) }
        try {
            val log = logFile?.takeIf { it.exists() }?.readText().orEmpty().trim()
            if (log.isNotEmpty()) parts.add(log.takeLast(2000))
        } catch (_: Exception) {
        }
        return if (parts.isEmpty()) "" else "\n" + parts.joinToString("\n")
    }

    /** Report failure to every waiter, then die so retry starts fresh. */
    private fun failAll(message: String) {
        if (!failureHandled.compareAndSet(false, true)) return
        val pending = synchronized(waiters) {
            val copy = waiters.toList(); waiters.clear(); copy
        }
        pending.forEach { replyError(it, message) }
        // Give the IPC replies a moment to land before dying.
        mainHandler.postDelayed({ Process.killProcess(Process.myPid()) }, 300)
    }

    private fun reply(to: Waiter, what: Int, fill: Bundle.() -> Unit) {
        val target = to.replyTo ?: return
        val msg = Message.obtain(null, what)
        msg.data = Bundle().apply {
            fill()
            putInt("requestId", to.requestId)
        }
        try {
            target.send(msg)
        } catch (_: Exception) {
            // Main process gone; nothing useful to do.
        }
    }

    private fun replyError(to: Waiter, message: String) =
        reply(to, MSG_ERROR) { putString("error", message) }
}
