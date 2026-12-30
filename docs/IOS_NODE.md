# iOS 内嵌 Node（已集成，v1.4.14）

状态：已集成。iOS 不再是界面验证包：猫源整包导入、站源列表、
搜索、详情、播放、配置中心、切换猫源与安卓同逻辑可用。
未签名 IPA 仍需自签/侧载安装（免费账号 7 天续签），这是签名
限制，与 Node 集成无关。

## 方案
- 运行时：digidem/nodejs-mobile **24.24.0-0** iOS 包
  `NodeMobile.xcframework`（与安卓 libnode 同 pin 版本、SHA-256
  校验，`tool/fetch_ios_node.sh` 拉取，不入仓）。真机 arm64 +
  模拟器 arm64 双切片，MinimumOS 14.0（工程部署目标 15.0）。
  V8 jitless（iOS 禁 JIT）：无 TurboFan，WASM 靠 polyfill，
  性能低于安卓但整包逻辑完整。
- 原生桥：`ios/Runner/AppDelegate.swift` 的 `OnlyNodeController`，
  通道名/方法名与安卓完全一致（`com.onlyyingshi.only_yingshi/node`
  的 `startNode`/`stopNode`/`nodeAlive`），Dart 共用
  `MethodChannelNodeHost`。`@_silgen_name("node_start")` 绑
  NodeMobile 导出的 C 入口，独立线程阻塞运行，环境变量
  （HOME/TMPDIR/ONLY_*/NODE_EXTRA_CA_CERTS/堆上限）在启动前设置。
- 进程模型（与安卓的关键差异）：iOS 无子进程，Node 在 App
  进程内且**只能启动一次、不能停止重启**。因此 runner 以
  supervisor 模式常驻（`ONLY_SUPERVISOR=1`）：原生 `startNode`
  只启动 supervisor 并返回其 loopback 控制端口（幂等）；每次
  导入/切换猫源，Dart POST `/__only/start` 热加载新整包，
  POST `/__only/stop` 停旧整包——停 bundle stop()、关全部
  捕获的 server、清 bundle 创建的定时器、删其 require 缓存、
  恢复宿主全局、摘其 process 监听。**切换猫源不杀 App、
  不提示重启**，与安卓换源体验一致。
- Dart 侧：`BundleHostGraft` iOS 走 externalLauncher
  （`iosLauncher`），sidecar（dart_port.txt/bundle_key.txt/CA
  证书）与安卓同布局落 per-bundle data 目录；runner 脚本由
  Dart 内嵌副本写出，每次启动刷新，升级不跑旧 supervisor。
  iOS 与安卓同为 singleBundleOnly（一次一个整包）。
- 工程：`project.pbxproj` Link + Embed & Sign
  NodeMobile.xcframework；CI iOS job 先 fetch 再构建，打包前
  断言 `Runner.app/Frameworks/NodeMobile.framework` 存在，
  缺失直接失败，绝不发无 Node 的壳。IPA 名
  `OnlyYingShi-iOS-unsigned.ipa`（不再带 no-node）。

## 已验证
- digidem iOS zip 哈希与官方 digest 一致；真机切片含
  `_node_start` 符号（fetch 脚本断言）。
- supervisor 热切换本地实测（桌面 Node 跑同一 runner）：
  整包 A 启动→切 B→切回 A 均 /config 正常，A 的全局泄漏被清、
  B 不受污染；默认模式（安卓/桌面）路径未改。
- 待真机验证（自签后）：冷启动耗时（jitless）、真实猫源导入
  列站、搜索/详情耗时、播放请求头透传、配置中心原页、
  连续切换多个猫源的内存。任一异常看 data 目录 node.log。
