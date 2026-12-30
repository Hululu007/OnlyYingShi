<div align="center">

<img src="assets/icon-src/icon-512.png" width="128" alt="Only影视 图标">

# Only影视

**只做猫源的极简影院播放器**

Android 手机 · Android TV · Windows · macOS · iOS（未签名）—— 一套 Flutter 代码，五平台

![Android](https://img.shields.io/badge/Android-arm64%20%2F%20armv7-green)
![Android TV](https://img.shields.io/badge/Android%20TV-遥控焦点-brightgreen)
![Windows](https://img.shields.io/badge/Windows-x64-blue)
![macOS](https://img.shields.io/badge/macOS-arm64-black)
![iOS](https://img.shields.io/badge/iOS-未签名%20IPA-lightgrey)
![Version](https://img.shields.io/badge/version-1.4.13-red)

**[⬇ 下载最新版 v1.4.13（Android / TV / Windows / Mac / iOS）](https://github.com/pidanmax/OnlyYingShi/releases/latest)**

</div>

---

Only影视只做一件事：把猫源播放做到全平台。单站 JS spider 与 Node 整包（CatPawOpen / CatPaw-UZN 协议）都能跑，`.js.md5` 入口导入，CMS、网盘目录站等其他源类型全部移除。软件 **0 内置源**，空壳发布，源由用户自行导入；界面是黑曜石深色 + 红色点缀的影院排版：大海报、横滑分类、真悬浮玻璃底栏，横屏竖屏分别适配。源配置中心恢复猫源内置原页原样打开，不修改猫源页面。

## 五个平台

| 平台 | 形态 | 说明 |
|---|---|---|
| **Android 手机** | 悬浮玻璃底栏 | 按住左右滑动切页；arm64-v8a 与 armeabi-v7a 两架构分开发布（不含 x86_64），正式签名覆盖升级；新手机选 arm64-v8a |
| **Android TV** | 遥控焦点 | TV 专属功能只在 TV 版显示，老电视盒子选 armeabi-v7a |
| **Windows** | 宽屏侧边栏 | x64，标题栏与界面同色系微浅区分，鼠标左键按住左右滑动快进快退 |
| **macOS** | 宽屏侧边栏 | arm64，未签名，首次右键打开；红绿灯右侧标准字体字标，配置中心内建打开猫源原页 |
| **iOS** | 未签名 IPA | 需自签或侧载工具安装；整包（Node）仍在适配中，单站 JS 源可正常使用 |

安卓内嵌 Node（digidem nodejs-mobile，Node 24）独立 `:node` 进程跑整包，桌面随包官方 Node 单二进制。播放内核：安卓 mpv + ExoPlayer（Media3）、苹果 mpv + AE 条件接入（老系统自动回退）、Windows mpv，播放界面可切内核与硬解。

## 特色

- **只支持猫源**：在线订阅与本地包导入全流程、多订阅并存切换、猫源链接自动更新（md5 对比同步），切换猫源列表选择确认、不无限读秒
- **首页推荐**：未添加猫源显示自带豆瓣推荐，添加猫源后默认显示猫源自带推荐页；热门分类左右滑动整页推拉，红胶囊逐个滑到标签正下方停稳；筛选只留右上角一个入口
- **聚合搜索**：点资讯站封面跳聚合搜索全部站源，左站栏按设置里已导入站源排序、渐进计数，右海报网格；固定单一站源点封面直接进详情；切换片源显示全部启用站源
- **播放**：media_kit / libmpv 硬解，请求头透传，画质切换，断点续播；音量条带百分比显示，按住鼠标左键左右滑动快进快退；媒体徽章显示编码 / 容器 / 帧率 / 音频等真实数据，只随控制栏显隐
- **弹幕**：猫源自带弹幕源自动识别，自动匹配优先、手动搜索兜底，搜索只留一个框并自动填当前片名；设置里可添加多个弹幕 API，弹幕贴屏幕最顶部滚动
- **直播**：猫源自带直播自动识别进直播页，也可自导入 m3u/txt，导入失败明确报错
- **追剧**：观影时光、观影热力图、待看 / 收藏 / 在看、继续观看，数据真接通；横屏观影时光与热力图同行，竖屏上下排列
- **设置**：宽屏双栏、手机一级分组点进二级菜单，播放器设置三级菜单；订阅管理、网盘每家独立扫码登录（夸克 / UC / 115 / 阿里等）、直播源导入、弹幕服务、备份与恢复，箭头入口全部真能点进
- **备份**：免费备份导入导出，可选 WebDAV；Cookie 与源列表上云须端到端加密

## 截图

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/home-movies.jpg" width="560" alt="首页热门电影"><br><b>首页 · 热门电影</b><br>大海报头图与分类胶囊</td>
    <td align="center"><img src="docs/screenshots/home-series.jpg" width="560" alt="首页热播剧集"><br><b>首页 · 热播剧集</b><br>猫源自带推荐与豆瓣热播</td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/aggregate-search.jpg" width="560" alt="聚合搜索"><br><b>聚合搜索</b><br>左站栏排序计数、右海报网格</td>
    <td align="center"><img src="docs/screenshots/detail.jpg" width="560" alt="详情"><br><b>详情</b><br>简介、演职员、线路与选集</td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/player.jpg" width="560" alt="播放"><br><b>播放</b><br>弹幕自动出、音量百分比、媒体徽章</td>
    <td align="center"><img src="docs/screenshots/track.jpg" width="560" alt="追剧"><br><b>追剧</b><br>观影时光与热力图同行</td>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="docs/screenshots/settings.jpg" width="560" alt="设置"><br><b>设置</b><br>宽屏双栏，播放器 / 订阅 / 网盘 / 直播 / 弹幕 / 备份</td>
  </tr>
</table>

## 下载安装

前往 [Releases](https://github.com/pidanmax/OnlyYingShi/releases/latest) 下载最新发行版 **v1.4.13**（五端齐发，与软件实际版本一致）：

- **Android 手机 / TV**：下载 `.apk` 直接安装。新手机 / 新电视选 **arm64-v8a**，老电视盒子选 **armeabi-v7a**；正式签名，覆盖升级不丢数据
- **Windows**：下载 Windows 压缩包，解压后运行主程序
- **macOS**：下载 Mac arm64 压缩包，解压后拖入「应用程序」；未签名，首次右键 App → 打开；如提示损坏，执行 `xattr -dr com.apple.quarantine /Applications/OnlyYingShi.app`
- **iOS（未签名）**：下载未签名 `.ipa`，用 AltStore / SideStore 等工具自签安装；免费账号签名 7 天有效，需定期续签

首次打开是空壳：在设置 → 订阅管理里导入你自己的猫源（在线订阅或本地包），添加后首页自动显示猫源自带推荐。

## 说明

- UI 界面部分参考 [CupO-X](https://github.com/kbykb/CupO-X)：基础应用壳、首页海报排版、详情与播放页布局等界面形态参考其设计
- 聚合搜索左站栏、宽屏侧边栏、设置双栏等界面为 Only影视自研，并按黑曜石深色 + 红色点缀风格统一适配
- 本软件不内置、不分发任何影视源，源由用户自行导入，使用者自行承担合规责任
- 截图中的片名、海报与弹幕来自用户自导入的源，仅作界面示意
- 源配置中心为猫源内置原页，软件不做任何修改

## 许可证

许可证原文见 [LICENSE](LICENSE)。
