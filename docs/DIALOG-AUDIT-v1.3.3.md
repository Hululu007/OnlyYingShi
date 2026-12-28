# DIALOG-AUDIT v1.3.3

根源: 裸 AlertDialog 走主题半透明底 (0xF2) + maxWidth400, 大弹窗透字旧 UI; v1.3.2 只改主题没换壳, 用户截图导出备份/直播源/弹幕设置仍旧。

改法: 新增 CupoAlertDialog 毛玻璃壳 (maxWidth360, 近不透明渐变+BackdropBlur, 红标题条), 全仓 AlertDialog 逐个替换; 主题 dialog 不透明 0xFF14171F/maxWidth360/inset40; 玻璃壳渐变 alpha 提升防透字。

## 逐文件核销 (CupoAlertDialog / Glass / Choice)

- lib/ui/pages/library_page.dart: 1 / 0 / 0
- lib/ui/pages/live_page.dart: 1 / 0 / 0
- lib/ui/pages/player_page.dart: 4 / 0 / 0
- lib/ui/pages/settings_page.dart: 15 / 3 / 4
- lib/ui/shell/cupo_shell.dart: 4 / 0 / 0
- lib/ui/widgets/cupo_dialogs.dart: 1 / 1 / 2
- lib/ui/widgets/lan_push_qr_dialog.dart: 1 / 0 / 0

裸 AlertDialog 残留: 0 (grep 全仓)。showModalBottomSheet 残留: 0。
真机待验: 导出备份/直播源管理/弹幕设置弹窗窄、不透字。

- 添加订阅弹窗: CupoAlertDialog (settings_page _showAddSubscriptionDialog) 已换。
- 多仓切换弹窗: 收窄 maxWidth400/inset40, 不透明底, 金图标改红。
- 导入加载 Dialog: 透明壳 + CupoLoadingCard 毛玻璃卡, 保留。
- 播放面板: showGeneralDialog 中间窄弹窗 (v1.3.1) 保留。
