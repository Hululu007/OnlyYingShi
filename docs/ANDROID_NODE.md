# 安卓/TV 内嵌 Node 集成计划（下一批）

状态：第一批只有 `:node` 独立进程 + MethodChannel 骨架，libnode 未集成，
`startNode` 明确返回 NODE_NOT_INTEGRATED，不假装成功。

## 选型（阶段0实查）
- digidem/nodejs-mobile Node 24 线（24.24.0-0），不用已 EOL 的上游 Node 18。
- full 口味（保留 ICU，猫源可能用 Intl/GBK）；三 ABI；宣称 16KB 对齐。
- 必须 pin 版本 + 自存镜像 + 校验哈希，防社区 fork 供应链风险；随包带 Node LICENSE。

## 集成步骤
1. 下载三 ABI libnode 产物，校验哈希，放入 `android/app/src/main/jniLibs/<abi>/`。
2. NodeService（:node 进程）内 JNI 启动 libnode，注入宿主全局
   （catServerFactory/catDartServerPort/messageToDart，契约同
   `assets/host/host_runner.js`），require 用户导入的整包并 start()。
3. 拿到 loopback 端口后经 Messenger 回 MainActivity，再回 Dart。
4. 换源/崩溃：杀 :node 进程重启（Node 同进程只能启动一次）。
5. 前台服务（mediaPlayback）保活策略按真机杀后台情况决定。

## 验证清单（真机，未过）
- [ ] CI 云构建量体积；ELF 16KB 对齐实测 + 16KB 设备/模拟器加载
- [ ] 安卓手机导入真实源：列站点 → 搜索 → 详情 → 播放（含请求头透传）
- [ ] TV 盒子（arm64 与 armeabi-v7a）：冷启动耗时、内存、hwdec 三档绿屏
- [ ] 体积二选一：stored 约 86~90MB 下载不双占 / 压缩约 33~35MB 下载
      安装解压约 86MB（参照 ReelFlow 库体积推算，构建实测为准）
