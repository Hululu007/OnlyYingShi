# Only影视 免费备份导入导出设计（排 v1.2.3）

状态：已实现（v1.2.3+24）：backup_service.dart + 设置「备份与恢复」分组，单测 test/backup_service_test.dart。免费功能，不做 VIP 墙（对标 UZN 备份恢复，VIP 功能默认免费可用）。

## 现状实查（2026-12-28，v1.2.2+23）

- `lib/core/storage/storage_service.dart:426-479` 已有 `exportBackupJson()` / `importBackupJson()` 雏形（backupVersion 1），但**全仓无任何 UI 调用**（grep lib+test 仅定义处），用户用不到。
- 雏形做法：把 SharedPreferences 全部 key 原样 dump 进 JSON；排除夸克/UC/百度 Cookie、TMDB token、订阅 URL、LAN 设备 ID。
- 缺陷：
  1. 订阅被整体排除——换机后猫源订阅要重新导入，备份价值打折（多订阅配置 `cupox.multi_repo_config_json` 反而被 dump，口径不一致）。
  2. 网盘 Cookie 在安全存储（`lib/host/credential_store.dart`，Keystore/Keychain/DPAPI）与 prefs 两处都有，雏形只排除了 prefs 里三家，八家网盘口径不全；且无加密选项，用户想带 Cookie 换机没路。
  3. 导入是整包覆盖写入，无预览、无合并策略、无版本校验（只查 `data` 是 Map），坏文件/旧版本可能写坏现数据；历史进度不走 `reconcileWatchHistory` 合并，会覆盖更新的进度。
  4. 无文件落盘/分享/选文件流程（`file_picker` 已有依赖 ^13.6.3；无 `share_plus`）。

## 设计

### 备份内容（默认全选，可逐项勾选）

| 类别 | 内容 | 数据源 |
|---|---|---|
| 历史与进度 | 观看历史（集数/进度/线路）、删除墓碑、跳过片头片尾设置 | `cupox.watch_history_json` 等 |
| 追剧 | 收藏/待看/在看 | `cupox.favorites_json` |
| 订阅 | 多订阅列表（在线 URL+本地包引用）、当前订阅、站源启停/改名/排序、直播源 | `cupox.multi_repo_config_json`、`cupox.site_overrides_json`、`cupox.live_sources_json` |
| 弹幕 API | 多弹幕 API 列表（增删改启停排序结果）+ 弹幕设置 | `cupox.player.danmaku_settings_json`（含 customApis） |
| 设置 | 播放器/弹幕/主题/导航等全部偏好、搜索历史 | `cupox.setting.*` 及播放器键 |
| 网盘 Cookie（可选，默认关） | 八家网盘登录凭据 | 安全存储 + prefs |

不备份：缓存（海报/元数据/首页快照）、LAN 同步设备 ID、TMDB token（与 Cookie 同级敏感，跟随 Cookie 开关一并决定，默认不带）。

### Cookie 加密开关（默认关）

- 设置页「备份与恢复」内开关：**包含网盘 Cookie（加密）**，默认关。
- 关：备份文件不含任何凭据，可放心分享/存网盘。
- 开：导出时弹窗设备份密码（两次确认，强度提示）；Cookie 段用密码派生密钥加密（PBKDF2-HMAC-SHA256 迭代 + AES-256-GCM，随机 salt/nonce 随文件存），其余数据段保持明文 JSON 可读。导入时检测到加密段才要求输密码，错密码只跳过 Cookie 段、其余照常恢复并明确提示。
- 需新增依赖：`encrypt` 或 `cryptography`（纯 Dart，跨五端；实现时选维护活跃者并锁版本）。不自研加密算法。
- 订阅 URL 可能内嵌 user:pass：含凭据的订阅 URL 按 Cookie 同级处理——开关关时导出剥离 userInfo 并在导出摘要里提示「N 条订阅含账号密码未带出」；开关开时整条进加密段。本地包订阅只记文件名/校验和，包文件本身不进备份（体积），导入后提示重新选择本地包文件。

### 文件格式（backupVersion 2，向后兼容导入 v1）

```json
{
  "app": "OnlyYingShi",
  "backupVersion": 2,
  "appVersion": "1.2.3",
  "exportedAt": "ISO8601",
  "device": "平台名（可选）",
  "sections": {
    "history": {...}, "favorites": [...], "subscriptions": {...},
    "danmaku": {...}, "settings": {...}
  },
  "encrypted": { "kdf": "pbkdf2-sha256", "iterations": 200000,
                 "salt": "b64", "nonce": "b64", "ciphertext": "b64" }
}
```

文件名：`OnlyYingShi-backup-YYYYMMDD-HHmm.json`。

### 导出流程

设置 → 备份与恢复（新二级菜单，与订阅管理/弹幕服务同级）→ 勾选类别 + Cookie 开关 → 导出：安卓/TV 走系统保存/分享（新增 `share_plus` 或用 file_picker 保存对话框，实现时二选一，优先 file_picker 已有依赖的 saveFile），桌面/iOS 保存对话框。导出后摘要：各类别条数、是否含加密 Cookie、剥离了几条订阅凭据。

### 导入流程

选文件 → 解析校验（app 标识、版本 ≤ 当前支持、结构完整；v1 旧格式兼容读）→ **预览页**：备份时间、来源版本、各类别条数、是否含加密段 → 选策略：**合并（默认）** / 覆盖 → 有加密段输密码 → 执行 → 结果摘要（恢复/合并/跳过条数）→ 订阅变更后自动刷新站源、历史/追剧 UI 即时刷新（复用 watchHistoryRevision 等现有通知）。

合并策略：
- 历史：走现有 `reconcileWatchHistory`（按 updatedAt+进度取新、墓碑防复活），不覆盖更新进度。
- 追剧：按 vodKey 并集，同片取 addedAt 新者。
- 订阅：按 URL 去重并集，不动当前启用订阅（覆盖模式才切换）。
- 弹幕 API：按 URL 去重并集，保留本地启停状态优先。
- 设置：合并模式只补本地未设置过的键；覆盖模式全量替换（执行前自动先导出一份当前数据到应用目录作回滚点，失败可还原）。

### 安全与红线

- 0 内置源红线不变：备份只含用户自己的订阅，软件不预置任何源。
- 凭据不进日志、不进明文段、不回显；密码不落盘。
- 导入文件大小上限（如 20MB）与 JSON 深度校验，防坏文件卡死/写坏 prefs；写入走现有原子写与串行锁。
- TV 端：遥控焦点序覆盖新菜单与预览页按钮；密码输入用系统键盘。

### 实现拆分（v1.2.3 一个包）

1. `lib/core/storage/backup_service.dart`：格式 v2 编解码、分类收集、合并策略、v1 兼容（纯逻辑可单测）。
2. 加密段：PBKDF2+AES-GCM 封装 + 单测（错密码、篡改密文、空 Cookie）。
3. 设置页「备份与恢复」二级菜单 + 导出勾选/导入预览 UI。
4. 订阅凭据剥离/加密段归集，复用 v1.1.9 已有剥离逻辑。
5. 测试：往返一致性、合并取新、墓碑、v1 导入、坏文件拒绝、Cookie 开关关时文件无凭据（断言明文不含 cookie 串）。
6. 版本三处同步 1.2.3+24，analyze+全量 test，CI 安卓+Windows 双过发包。

### 待 Navarro 拍板

1. Cookie 加密开关默认关、开时设密码——是否同意这个口径？
2. 导入默认「合并」而非覆盖——是否同意？
3. 本地包订阅只记引用不打包文件——是否接受（打包会让备份文件几十 MB）？
