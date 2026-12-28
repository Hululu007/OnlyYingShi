# 弹窗 UI 核销清单 v1.3.2

根源：ChoiceChip 未设 selectedColor，Material 默认取 colorScheme.secondary（金色），
所以弹幕来源/添加订阅选中态是黄色；多个 AlertDialog 内容写死宽 420–460。

全局修复（主题层，一处覆盖全部）：
- chipTheme.selectedColor = 红，checkmark 白，未选深灰面。
- dialogTheme.insetPadding 横 36，constraints maxWidth 400。
- 写死宽 420/440/460 的弹窗内容改 360（settings/live）。

逐文件核销（showDialog/showCupo* 调用数）：
- settings_page 24：弹幕设置、添加订阅、备份、网盘、站源等，全部走主题弹窗+红 chip；弹幕 API 走毛玻璃壳。
- player_page 4：确认类 AlertDialog 走主题；9 个播放面板中间窄弹窗（v1.3.1）。
- cupo_shell 4：切换片源（宽 380）、导入提示、退出确认，走主题。
- library_page 1 / live_page 1：确认弹窗走主题，live 宽改 360。
- lan_push_qr_dialog 1 / multi_repo_switcher_dialog 1：走主题。
- cupo_dialogs：毛玻璃/选择弹窗 maxWidth 400 红选中。
- 无 showModalBottomSheet 残留于播放页；全仓底部面板继承主题。

箭头核销：SettingsRow 箭头仅 onTap 非空显示；全仓 SettingsRow 均有 onTap，
无 onTap:null 占位行。
