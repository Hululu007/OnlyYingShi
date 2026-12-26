# Mac / iOS CI 供稿说明

状态：`ci/flutter-macos-ios.yml` 已完善到可同步状态，但**尚未经网页同步、
尚未在 GitHub Mac runner 上真跑过**。安卓+Windows 已由
`.github/workflows/flutter.yml` 云构建双过；本文件两个 job 的每一步
（尤其随包 Node 后重签名、沙盒下 node 监听、media_kit 的 iOS pods）
都要以首次云构建日志 + 实机为准，不要先宣称可用。

同步：经网页把 `ci/flutter-macos-ios.yml` 复制为
`.github/workflows/flutter-macos-ios.yml`（GitHub App 无 workflows
权限，与安卓 workflow 同款流程）。只手动触发，不随 push 跑
（Mac 分钟贵、arm64 排队久）。

## Runner 选择与排队回退

手动触发时可选 `runner` 输入，默认 `macos-latest`：

| 选择 | 架构 | 随包 Node | 适用 |
|---|---|---|---|
| `macos-latest`（默认） | arm64 | arm64 | 正式 ARM Mac 包 |
| `macos-15-intel` | x86_64 | x64 | arm64 长时间 Queued 时的回退 |

- arm64 标准 runner 规格小、高峰排队久；长时间停在 Queued 多半是
  排队，不是构建卡死。等不起就取消、改选 `macos-15-intel` 重跑。
- Intel 回退包在 Intel Mac 原生跑；在 ARM Mac 上 App 本体照常，
  随包 x64 node 靠 Rosetta 转译运行（需已装 Rosetta，速度打折）。
  它只用于验构建/临时用，正式 ARM 包仍须 `macos-latest` 重跑，
  产物名带架构后缀（`OnlyYingShi-Mac-arm64.zip` /
  `OnlyYingShi-Mac-x64.zip`）就是防混发。
- 不要用 `macos-13` 等已退役标签，job 会直接找不到 runner。
- iOS job 共用同一选择：iphoneos 产物恒为 arm64，Intel 回退只影响
  排队与速度，不影响 IPA 内容。

## Mac job 产物与使用

产物 `OnlyYingShi-Mac-<arch>.zip`（ditto 打包，根目录即 `.app`，
拖入「应用程序」）。日志打印 `.app` 体积、node 体积、zip 体积，
首次云构建后把实测值回填 README 体积说明。

未签名未公证（ad-hoc 重签名只为修复随包 node 后被破坏的签名封印）：
首次打开需右键「打开」，或 `xattr -dr com.apple.quarantine <App路径>`。
将来要公证：node 二进制需同团队 Developer ID 签名 + hardened
runtime 的 JIT entitlement，未验证。

### 未验证风险：沙盒 entitlement（实查代码，2026-12-27）

`macos/Runner/Release.entitlements` 目前只有 app-sandbox +
network.client，**没有 network.server**（DebugProfile 有 server +
allow-jit）。随包 node 是 App 的子进程、继承沙盒，它要在
localhost 监听端口供 Dart 连接——release 沙盒下能否监听**未实机
验证**，这是 Mac 版导入源能否跑通的头号未知项。CI 日志会打印
重签名后实际嵌入的 entitlements 供核对。若实机导入源时 node
监听被拒，修法是给 Release.entitlements 补 network.server
（属 macos 工程改动，不在本次 CI 供稿范围内，需单独一批）。

## iOS job 产物与边界

产物 `OnlyYingShi-iOS-unsigned-no-node.ipa`（Payload 方式未签名
打包，`zip -y` 保 Frameworks 符号链接），自签安装
（AltStore/SideStore/免费 Apple ID，免费账号 7 天过期）。

**内嵌 Node 未集成**：`startNode` 占位返回 `NODE_NOT_INTEGRATED`，
导入源必然失败。此包仅验界面与打包链路（海报墙/详情/设置等壳），
不验、不宣称播放可用。集成路线与验证顺序见 `docs/IOS_NODE.md`。

## 首次云构建核对清单

- [ ] 两 job 拿到 runner（记录排队时长；arm64 排队过久则试 Intel 回退）
- [ ] Mac：analyze/test 过、随包 node `--version` 在 runner 上能跑、
      ad-hoc 重签名 `codesign --verify --deep --strict` 过、
      日志 entitlements 与体积打印齐全
- [ ] Mac 实机（ARM）：解压拖入应用程序、右键打开、导入真实源
      列站点→搜索→详情→播放（重点看沙盒监听风险项）
- [ ] iOS：IPA 根目录为 `Payload/Runner.app`、自签能装、界面可逛、
      导入源明确报 NODE_NOT_INTEGRATED（预期行为，不是新 bug）
- [ ] 实测体积回填 README；任一失败先看日志原文再改供稿，
      不要在未跑通前把本文件状态改成「可用」
