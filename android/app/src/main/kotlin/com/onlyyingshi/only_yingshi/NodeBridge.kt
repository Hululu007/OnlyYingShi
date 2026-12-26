package com.onlyyingshi.only_yingshi

/**
 * JNI entry into embedded Node (digidem nodejs-mobile libnode, pinned
 * 24.24.0-0, fetched by tool/fetch_android_node.sh, not committed).
 * nativeStartNode blocks until Node exits; call it on a dedicated thread
 * inside the :node process (NodeService) only.
 */
object NodeBridge {
    init {
        System.loadLibrary("node")
        System.loadLibrary("only_node_bridge")
    }

    external fun nativeStartNode(
        hostRunnerPath: String,
        bundlePath: String,
        dataDir: String,
        tmpDir: String,
        portFile: String,
    ): Int
}
