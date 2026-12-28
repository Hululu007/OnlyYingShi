# Only影视

只做猫源的五端极简影院播放器：Android 手机 / Android TV / Windows / macOS / iOS，Flutter 一套代码。

- **只支持猫源**：单站 JS spider + Node 整包（CatPawOpen / CatPaw-UZN 协议），`.js.md5` 入口导入。CMS、网盘目录站、直播等其他源类型已全部移除。
- **0 内置源**：空壳发布，用户自行导入源；源配置中心在设置里打开（扫码登录夸克 / UC / 115 / 阿里等网盘）。
- **安卓内嵌 Node**：digidem nodejs-mobile（Node 24）独立 `:node` 进程跑整包；桌面随包官方 Node 单二进制。
- **播放**：media_kit / libmpv 硬解，请求头透传，画质切换，续播。
- **界面**：首页（片库墙）/ 直播 / 搜索 / 追剧 / 设置；真悬浮玻璃底栏+搜索圆钮、宽屏毛玻璃左栏、点封面直达聚合搜索（左站栏+右海报网格）、沉浸详情、TV 遥控焦点。直播支持猫源 `lives` 自动识别与自导入 m3u/txt。

当前版本：**v1.2.0**

## 致谢与许可证

本项目基于 [CupO-X](https://github.com/kbykb/CupO-X)（MIT License，Copyright (c) 2026 CupO-X Contributors）二次开发：保留其 UI、播放器与单站 JS 猫源引擎，删除多余源支持，嫁接 Only影视自研宿主层（安卓 libnode 整包、messageToDart 真实现、源配置中心、正式签名）。许可证原文见 [LICENSE](LICENSE)。

## 说明

- iOS 整包（Node）仍在适配中，单站 JS 源可正常使用。
- 本软件不内置、不分发任何影视源，源由用户自行导入，使用者自行承担合规责任。
