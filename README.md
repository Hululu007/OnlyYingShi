# Only影视

只做猫源的五端极简影院播放器：Android 手机 / Android TV 盒子 /
Windows / macOS / iOS，Flutter 一套代码。界面学 CupO-X（黑曜石画布、
毛玻璃左栏、剧照舞台羽化、海报墙、沉浸详情、聚合搜索），使用逻辑
参考 ReelFlow（配置中心、猫源 JS/MD5 导入、凭据本地加密）。

**纯空壳，0 内置源。** 本仓库不包含、不提供、不托管任何影视内容或
站源。所有内容来自用户自己导入的猫源，在本地内嵌 Node 运行时中以
本地服务方式运行。请只导入你信任且合法合规的来源，并支持正版。

## 当前状态：v1.0.0 第一批可测骨架（安卓+桌面先行）

已完成：
- 五端工程结构（安卓含 TV 声明 LEANBACK_LAUNCHER + banner，
  leanback/touchscreen required=false 同包兼手机/TV）
- 宿主层：.md5 导入校验与缓存决策、专属数据目录、NodeHost 抽象
  （桌面子进程已实测、安卓 :node 独立进程骨架、iOS 占位）、
  CatClient 本地 HTTP（config/home/category/search/detail/play）、
  配置中心（多源、站点开关）、凭据系统安全存储
- 界面第一版：首页海报墙/频道胶囊、聚合搜索、沉浸详情选集、
  片库（历史/收藏）、配置中心、设置；无源空状态引导导入，无假数据
- 播放页：media_kit/libmpv 接入、请求头透传设计、选集/续播结构
- CI 供稿在 `ci/`（安卓+Windows、Mac+iOS），需经网页同步到
  `.github/workflows/` 后生效

未验证（明示，不宣称可用）：
- 安卓 libnode 未集成（骨架返回明确错误），真机搜索/播放未过，
  见 `docs/ANDROID_NODE.md`
- iOS 内嵌 Node 未集成未真机验证，见 `docs/IOS_NODE.md`
- TV 盒子冷启动/内存/硬解、播放请求头对 m3u8 分片透传，未真机验证
- 桌面随包 node 打包未完成（开发期用 PATH 中的 node 或
  ONLY_NODE_BINARY 环境变量）

## 导入方式

打开「配置」页，粘贴你自己的猫源地址（通常以 `.md5` 结尾），
点「导入并启动」。软件先拉校验值、与本地缓存比对，变化才下载整包
并校验后保存到专属目录；地址中的凭据只存系统安全存储，界面与日志
永不显示原文。校验只保证与入口声明一致，引导壳类源真身可被作者
更换，请只导入信任的源。

## 体积说明

猫源是 Node.js 整包，必须内嵌 Node 运行时，安装包明显大于普通
Flutter 应用。安卓 arm64 推算：原生库不压缩存放约 86~90MB 下载、
安装不双占；压缩存放约 33~35MB 下载、安装解压约 86MB。桌面端
随包 Node 约 +30~45MB（压缩）。以构建实测为准。

## 签名

安卓 release 签名只从 CI Secrets 读取（ONLY_KEYSTORE_B64 /
ONLY_KEYSTORE_PASSWORD / ONLY_KEY_ALIAS / ONLY_KEY_PASSWORD），
密钥绝不进仓库。未配置 Secrets 时 release 用 debug 签名，不是正式包。

## 本地构建

```bash
bash tool/decode_binary_assets.sh   # 还原图标/gradle wrapper 等二进制资产
flutter pub get
flutter analyze
flutter test
flutter build apk --release --split-per-abi   # 安卓手机/TV
flutter build windows --release               # Windows
flutter build macos --release                 # Mac
flutter build ios --release --no-codesign     # iOS 未签名
```

包名：`com.onlyyingshi.only_yingshi`（iOS/macOS Bundle ID
`com.onlyyingshi.onlyYingshi`）。版本 1.0.0+1 起，每发一版后延。

## 边界

只做猫源。弹幕、网盘、直播、Python 源、多播放内核不进首版。
