# 安卓/TV 内嵌 Node 集成

状态（v1.0.1 第二批）：libnode 已集成到代码与 CI 供稿，真机未验证。
`startNode` 不再返回 NODE_NOT_INTEGRATED；失败（libnode 加载失败、整包
在报端口前退出、超时、:node 进程死亡）原样报错，不假装成功。

## 选型与 pin（实测 2026-12-26）
- digidem/nodejs-mobile **24.24.0-0** full 口味（保留 ICU），不用已 EOL
  的上游 Node 18。资产 `nodejs-mobile-android-24.24.0-0.zip`（75.0MiB），
  SHA-256 `8d563b4b51c3308a5ae97553294c890725b0bd71d7a2d24a2ba77d74115dbbc7`，
  本地下载校验一致。
- 大文件不进仓库：`tool/fetch_android_node.sh` 在 CI/本地下载、校验
  哈希、解出三 ABI `libnode.so` 到 `android/app/src/main/jniLibs/<abi>/`
  （已 gitignore）。镜像策略：digidem 若消失，自存同一 zip（同哈希）
  换脚本里 URL 即可。
- Node LICENSE 随包：`assets/licenses/NODE-LICENSE.txt`。
- libnode.so 未 strip 体积（实测）：arm64-v8a 88,337,248 B、
  armeabi-v7a 80,415,060 B、x86_64 87,019,944 B；含 debug_info，
  AGP release 打包会 strip。ELF LOAD 段三 ABI 均为 0x4000 对齐
  （16KB 页支持已实测，fetch 脚本在 CI 复查防回归）。

## 集成结构
1. `android/app/src/main/cpp/node_bridge.cpp`：JNI 入口，启动前 setenv
   TMPDIR/HOME/ONLY_DATA_DIR/ONLY_PORT_FILE/NODE_COMPILE_CACHE/
   NODE_OPTIONS（堆上限防低端盒子 OOM 杀进程），chdir 数据目录，
   调 `node::Start(node, host_runner.js, bundle)` 阻塞运行。
2. `NodeService`（:node 独立进程）线程内启动 libnode，轮询
   host_runner.js 写的端口文件（ONLY_PORT_FILE），Messenger 回
   MainActivity 再回 Dart；90 秒超时/提前退出明确报错。
3. `MainActivity`：从 Flutter assets 释放 host_runner.js，bind 服务，
   120 秒安全超时；stopNode 杀 :node 进程（Node 同进程只能启动一次，
   换源/崩溃恢复都靠杀进程后重新 bind）。每次 bind 用新
   ServiceConnection，旧进程断开回调不误伤新启动。
4. 打包：分 ABI APK；`useLegacyPackaging=true` +
   `extractNativeLibs=true`，原生库压缩存放、安装时解压，下载体积
   优先（TV 盒子存储与下载都敏感）。stored 不压缩方案下载约三倍，
   不采用；安装占用以云构建实测为准更新 README。
5. 前台服务（mediaPlayback）保活策略按真机杀后台情况决定，暂未启用
   startForeground（避免无通知的违规前台服务）。

## 桌面随包 Node（同批）
- 官方 Node **24.24.0** 单二进制，`tool/bundle_desktop_node.sh`
  pin + SHA-256 校验（官方 SHASUMS256 值，2026-12-26 实测一致），
  只抽 node 本体 + LICENSE，丢 npm/corepack。
- 实测单二进制：Windows x64 node.exe 91,081,032 B（整包 zip 37MiB，
  artifact 压缩后量级以 CI 为准）；Mac arm64 node 122,846,176 B。
- 落位：Windows `Release/node/node.exe`，Mac
  `Contents/MacOS/node/node`；Dart 先解析随包路径，开发期回退
  ONLY_NODE_BINARY / PATH。Mac 未公证；将来公证需同团队签名 +
  hardened runtime JIT entitlement（未验证）。
- Mac CI 供稿 `ci/flutter-macos-ios.yml`：node 架构随 runner
  （macos-latest=arm64 正式包，macos-15-intel=x64 排队回退），
  随包后 ad-hoc 重签名修复签名封印，ditto 打 zip 并打印体积；
  尚未网页同步/云构建真跑。已知未验证风险：Release.entitlements
  沙盒只有 network.client、无 network.server，node 子进程
  localhost 监听是否被拒待实机，详见 `docs/MACOS_IOS_CI.md`。

## 验证清单（真机，未过）
- [ ] CI 云构建（workflow 网页同步后）量分 ABI APK 体积并回填 README
- [ ] 16KB 页设备/模拟器加载 libnode
- [ ] 安卓手机导入真实源：列站点 → 搜索 → 详情 → 播放（含请求头透传）
- [ ] 换源（杀 :node 重启）、源崩溃后 UI 不崩且能重新启动
- [ ] TV 盒子（arm64 与 armeabi-v7a）：冷启动耗时、内存、hwdec 三档绿屏
- [ ] Windows/Mac 随包 node 启动真实源（桌面子进程 mock 已实测）
