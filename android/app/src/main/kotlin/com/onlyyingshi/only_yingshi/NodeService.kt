package com.onlyyingshi.only_yingshi

import android.app.Service
import android.content.Intent
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger

/**
 * Runs in the `:node` process (declared in AndroidManifest).
 *
 * Why a separate process: Node can start only once per process, and a
 * crashing/misbehaving user-imported bundle must not take the UI down.
 * Switching sources = kill this process and start a fresh one.
 *
 * Batch 1: process + IPC skeleton only. Next batch loads digidem
 * nodejs-mobile libnode (Node 24) here, injects the host globals
 * (catServerFactory/catDartServerPort/messageToDart, same contract as
 * assets/host/host_runner.js), requires the bundle and reports PORT back.
 * See docs/ANDROID_NODE.md for the pinned plan and verification list.
 */
class NodeService : Service() {
    companion object {
        const val MSG_START = 1
        const val MSG_STOP = 2
    }

    private val handler = Handler(Looper.getMainLooper()) { msg: Message ->
        when (msg.what) {
            MSG_START -> {
                // TODO(next batch): start libnode with bundlePath/dataDir,
                // reply with loopback port via msg.replyTo.
                true
            }
            MSG_STOP -> {
                stopSelf()
                true
            }
            else -> false
        }
    }

    private val messenger = Messenger(handler)

    override fun onBind(intent: Intent?): IBinder = messenger.binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return START_NOT_STICKY
    }
}
