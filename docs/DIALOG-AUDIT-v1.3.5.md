# Dialog audit v1.3.5

All 54 dialog entry points enumerated; bare AlertDialog/SimpleDialog/showModalBottomSheet = 0.
Shells: CupoAlertDialog (glass), showCupoGlassDialog, showCupoChoiceDialog, player panel glass, multi-repo glass, popupMenuTheme.
v1.3.5 fixes: _textSettingRow (EPG屏蔽分类 etc) bare field -> showCupoGlassDialog; multi-repo raw Dialog -> glass gradient; player panel plain surface -> glass; PopupMenu theme added.

```
lib/ui/pages/library_page.dart:187:    final ok = await showDialog<bool>(
lib/ui/pages/library_page.dart:635:          final picked=await showDialog<int>(context:context, builder:(ctx)=>CupoAlertDialog(title:Text('${_month.month}月$day日更新 · ${items.length} 部'), content:SizedBox(width:320,child:Column(mainAxisSize:MainAxisSize.min,children:[for(var j=0;j<items.length;j++) ListTile(title:Text(items[j].title,maxLines:1,overflow:TextOverflow.ellipsis), subtitle:Text(items[j].note,maxLines:1,overflow:TextOverflow.ellipsis), trailing:const Icon(Icons.play_arrow_rounded,color:CupoColors.red), onTap:()=>Navigator.of(ctx).pop(j))])), actions:[TextButton(onPressed:()=>Navigator.of(ctx).pop(),child:const Text('关闭'))]));
lib/ui/pages/player_page.dart:1494:    final resume = await showDialog<bool>(
lib/ui/pages/player_page.dart:2937:  Future<T?> _showPlayerPanel<T>({
lib/ui/pages/player_page.dart:2941:    return showGeneralDialog<T>(
lib/ui/pages/player_page.dart:2998:    final device = await _showPlayerPanel<DlnaDevice>(
lib/ui/pages/player_page.dart:3218:    final exit = await showDialog<bool>(
lib/ui/pages/player_page.dart:3320:      final go = await showDialog<bool>(
lib/ui/pages/player_page.dart:3648:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:3811:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:3957:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:5211:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:5440:                            final value = await showDialog<String>(
lib/ui/pages/player_page.dart:5577:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:5643:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:5857:      await _showPlayerPanel<void>(
lib/ui/pages/player_page.dart:6402:    final picked = await _showPlayerPanel<int>(
lib/ui/pages/live_page.dart:142:    final confirmed = await showDialog<bool>(
lib/ui/pages/settings_page.dart:310:    final action = await showDialog<String>(
lib/ui/pages/settings_page.dart:400:      showDialog<void>(
lib/ui/pages/settings_page.dart:570:    final cookie = await showDialog<String>(
lib/ui/pages/settings_page.dart:593:    final raw = await showDialog<String>(
lib/ui/pages/settings_page.dart:654:    final cookie = await showDialog<String>(
lib/ui/pages/settings_page.dart:675:    final raw = await showDialog<String>(
lib/ui/pages/settings_page.dart:803:    final confirmed = await showDialog<bool>(
lib/ui/pages/settings_page.dart:978:    final confirmed = await showDialog<bool>(
lib/ui/pages/settings_page.dart:1100:    return showDialog<void>(
lib/ui/pages/settings_page.dart:1147:      final picked = await showDialog<String>(
lib/ui/pages/settings_page.dart:1183:      showDialog<void>(
lib/ui/pages/settings_page.dart:1293:        final picked = await showCupoChoiceDialog<T>(
lib/ui/pages/settings_page.dart:1330:        final picked = await showCupoChoiceDialog<String>(
lib/ui/pages/settings_page.dart:1362:        final picked = await showCupoChoiceDialog<String>(
lib/ui/pages/settings_page.dart:1379:    final confirmed = await showDialog<bool>(
lib/ui/pages/settings_page.dart:1431:        final saved = await showCupoGlassDialog<bool>(
lib/ui/pages/settings_page.dart:2648:                await showDialog<void>(
lib/ui/pages/settings_page.dart:2986:    await showCupoGlassDialog<void>(
lib/ui/pages/settings_page.dart:3136:    final picked = await showCupoChoiceDialog<String>(
lib/ui/pages/settings_page.dart:3178:    final result = await showCupoGlassDialog<DanmakuApiSource>(
lib/ui/pages/settings_page.dart:3237:    await showCupoGlassDialog<void>(
lib/ui/pages/settings_page.dart:3407:    await showDialog<void>(
lib/ui/pages/settings_page.dart:5196:    final action = await showDialog<String>(
lib/ui/pages/settings_page.dart:5257:    final confirmed = await showDialog<bool>(
lib/ui/pages/settings_page.dart:5575:          PopupMenuButton<String>(
lib/ui/shell/cupo_shell.dart:724:      await showDialog<void>(
lib/ui/shell/cupo_shell.dart:875:    final result = await showDialog<bool>(
lib/ui/shell/cupo_shell.dart:1296:      showDialog<void>(
lib/ui/shell/cupo_shell.dart:1361:    await showDialog<void>(
lib/ui/widgets/lan_push_qr_dialog.dart:22:  return showDialog<void>(
lib/ui/widgets/multi_repo_switcher_dialog.dart:20:  return showDialog<String?>(
lib/ui/widgets/cupo_dialogs.dart:19:/// [showCupoChoiceDialog] for form/list dialogs (e.g. danmaku API
lib/ui/widgets/cupo_dialogs.dart:21:Future<T?> showCupoGlassDialog<T>({
lib/ui/widgets/cupo_dialogs.dart:27:  return showGeneralDialog<T>(
lib/ui/widgets/cupo_dialogs.dart:155:Future<T?> showCupoChoiceDialog<T>({
lib/ui/widgets/cupo_dialogs.dart:162:  return showGeneralDialog<T>(
```
