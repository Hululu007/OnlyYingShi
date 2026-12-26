# iOS 内嵌 Node 状态（占位，未验证）

状态：第一批只有 MethodChannel 占位，`startNode` 明确返回
NODE_NOT_INTEGRATED。未集成、未真机验证，不要宣称 iOS 可用。

CI 现状：`ci/flutter-macos-ios.yml` 的 iOS job 可出未签名 IPA
（`OnlyYingShi-iOS-unsigned-no-node.ipa`，Payload 方式），仅界面可验；
供稿尚未网页同步、尚未云构建真跑，见 `docs/MACOS_IOS_CI.md`。

## 硬限制（阶段0实查）
- digidem NodeMobile.xcframework：V8 jitless（无 JIT，WASM 靠 polyfill）、
  进程内运行、无子进程、Node 不可重启、源崩溃 = App 闪退、
  child_process 不可用。
- 未签名 IPA 自签安装；免费账号 7 天过期 + 3 App 上限；自签不给 JIT。
- 换源首版策略：提示杀 App 重开并明示；supervisor 热重载未验证。

## 最先验证顺序（需云构建未签名 IPA + 真机自签）
1. framework 集成能起 Node
2. 导入真实源列站点
3. 搜索/详情耗时（jitless）
4. 播放 + 请求头透传
5. 换源/崩溃恢复体验
任一不过，iOS 后发，不拖其他四端。
