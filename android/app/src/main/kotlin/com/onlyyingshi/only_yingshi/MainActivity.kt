package com.onlyyingshi.only_yingshi

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Batch-1 native bridge skeleton.
 *
 * Dart calls startNode/stopNode on this channel; the actual Node runtime
 * (digidem nodejs-mobile, Node 24, libnode) runs in NodeService inside the
 * :node process. libnode binaries are NOT bundled yet - that integration
 * (pin version + mirror + hash check + 16KB alignment verification) is the
 * next batch, see docs/ANDROID_NODE.md. Until then startNode returns a
 * clear NOT_IMPLEMENTED-style error instead of faking a running source.
 */
class MainActivity : FlutterActivity() {
    private var nodeMessenger: Messenger? = null
    private var bound = false

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            nodeMessenger = Messenger(service)
            bound = true
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            nodeMessenger = null
            bound = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.onlyyingshi.only_yingshi/node"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startNode" -> {
                    val bundlePath = call.argument<String>("bundlePath")
                    val dataDir = call.argument<String>("dataDir")
                    if (bundlePath.isNullOrEmpty() || dataDir.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "bundlePath/dataDir required", null)
                        return@setMethodCallHandler
                    }
                    // Bind (and thereby spawn) the :node process, then ask it
                    // to start. It replies with the loopback port or an error
                    // explaining libnode is not integrated yet.
                    val intent = Intent(this, NodeService::class.java)
                    bindService(intent, connection, Context.BIND_AUTO_CREATE)
                    val msg = Message.obtain(null, NodeService.MSG_START)
                    msg.data.putString("bundlePath", bundlePath)
                    msg.data.putString("dataDir", dataDir)
                    // TODO(next batch): reply Messenger -> result.success(port).
                    try {
                        nodeMessenger?.send(msg)
                    } catch (e: RemoteException) {
                        result.error("NODE_IPC", e.message, null)
                        return@setMethodCallHandler
                    }
                    result.error(
                        "NODE_NOT_INTEGRATED",
                        "安卓内嵌 Node 原生桥为第一批骨架，libnode 集成与真机验证在下一批",
                        null
                    )
                }
                "stopNode" -> {
                    if (bound) {
                        unbindService(connection)
                        bound = false
                    }
                    stopService(Intent(this, NodeService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}
