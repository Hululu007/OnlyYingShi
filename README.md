# Only影视

只做猫源的五端极简影院播放器：Android 手机 / Android TV / Windows / macOS / iOS，Flutter 一套代码。

当前版本：**v1.4.13** · [下载发行版](https://github.com/pidanmax/OnlyYingShi/releases/tag/v1.4.13)

![首页 · 热门电影](docs/screenshots/home-movies.jpg)

## 界面一览

### 首页 · 热播剧集

未添加猫源时显示自带豆瓣推荐，添加猫源后默认显示猫源自带推荐页；热门分类左右滑动整页切换，红胶囊逐个滑到标签正下方停稳。

![首页 · 热播剧集](docs/screenshots/home-series.jpg)

### 聚合搜索

点资讯站封面跳聚合搜索全部站源：左站栏按设置里已导入站源排序、渐进计数，右海报网格；固定单一站源点封面直接进详情。

![聚合搜索](docs/screenshots/aggregate-search.jpg)

### 详情

沉浸式详情页：简介、演职员、播放线路与选集，继续播放带断点进度，收藏加入追剧。

![详情](docs/screenshots/detail.jpg)

### 播放

弹幕自动匹配直接出、手动搜索单框自动填当前片名；音量条带百分比显示，按住鼠标左键左右滑动快进快退；媒体徽章显示编码 / 容器 / 帧率 / 音频等真实数据，内核与硬解可点切换。

![播放](docs/screenshots/player.jpg)

### 追剧

观影时光、观影热力图、待看 / 收藏 / 在看、继续观看，数据真接通；横屏观影时光与热力图同行，竖屏上下排列。

![追剧](docs/screenshots/track.jpg)

### 设置

宽屏双栏、手机一级分组点进二级菜单：播放器设置三级菜单，订阅管理多订阅并存切换，网盘每家独立扫码登录，直播源导入，弹幕服务可添加多个 API，备份与恢复。

![设置](docs/screenshots/settings.jpg)

## 功能

- **只支持猫源**：单站 JS spider + Node 整包（CatPawOpen / CatPaw-UZN 协议），`.js.md5` 入口导入；CMS、网盘目录站等其他源类型已全部移除。支持在线订阅与本地包导入全流程、多订阅并存切换、猫源链接自动更新（md5 对比同步）。
- **0 内置源**：空壳发布，用户自行导入源；源配置中心恢复猫源内置原页原样打开（Mac / 安卓 / iOS 内建打开，不修改猫源页面），扫码登录夸克 / UC / 115 / 阿里等网盘。
- **安卓内嵌 Node**：digidem nodejs-mobile（Node 24）独立 `:node` 进程跑整包；桌面随包官方 Node 单二进制。
- **播放**：media_kit / libmpv 硬解，请求头透传，画质切换，续播；安卓 mpv + ExoPlayer（Media3）、苹果 mpv + AE 条件接入、Windows mpv，播放界面可切内核与硬解。
- **弹幕**：猫源自带弹幕源自动识别，自动匹配优先、手动搜索兜底，设置里可添加多个弹幕 API。
- **直播**：猫源自带直播自动识别进直播页，也可自导入 m3u/txt。
- **界面**：首页 / 直播 / 搜索 / 追剧 / 设置；真悬浮深色玻璃底栏按住左右滑动切页、宽屏毛玻璃左栏、TV 遥控焦点；黑曜石深色 + 红色点缀，横屏竖屏布局分别适配。
- **备份**：免费备份导入导出，可选 WebDAV；Cookie 与源列表上云须端到端加密。

## 平台

| 平台 | 说明 |
| --- | --- |
| Android 手机 / TV | arm64-v8a 与 armeabi-v7a 两架构分开发布（不含 x86_64），正式签名覆盖升级；新手机 / 新电视选 arm64-v8a，老电视盒子选 armeabi-v7a |
| Windows | x64 |
| macOS | arm64，未签名，首次右键打开；如提示损坏执行 `xattr -dr com.apple.quarantine /Applications/OnlyYingShi.app` |
| iOS | 未签名包，整包（Node）仍在适配中，单站 JS 源可正常使用 |

## 说明

- 本软件不内置、不分发任何影视源，源由用户自行导入，使用者自行承担合规责任。
- 截图中的片名、海报与弹幕来自用户自导入的源，仅作界面示意。

## 许可证

许可证原文见 [LICENSE](LICENSE)。
