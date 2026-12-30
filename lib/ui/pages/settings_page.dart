import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io' show IOException, Platform;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/cloud/baidu_drive.dart';
import '../../core/live/live_models.dart';
import '../../core/cloud/quark_drive.dart';
import '../../core/models/site_config.dart';
import '../../core/player/ae_kernel.dart';
import '../../core/player/danmaku.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/player/player_settings.dart';
import '../../core/sources/lan_push_server.dart';
import '../../core/sources/source_manager.dart';
import '../../core/sources/subscription_loader.dart';
import '../../core/storage/backup_service.dart';
import '../../core/storage/storage_service.dart';
import '../../core/update/update_service.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/http_client.dart';
import '../../host/bundle_host_graft.dart';
import '../../host/local_package.dart';
import '../../host/bundle_web_page.dart';
import '../../host/pan_providers.dart';
import '../theme/cupo_theme.dart';
import '../widgets/cupo_snackbar.dart';
import '../widgets/cupo_dialogs.dart';
import '../widgets/cupo_motion.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/settings_rows.dart';
import '../widgets/tv_focusable.dart';

/// Complete Cinema Settings Page:
/// 1. CatVod subscription import, custom site creation, site management.
/// 2. Quark Drive official QR login (`qr_flutter` + 2s auto-polling), manual
///    Cookie binding, UC Drive Cookie binding, and `/Only_Temp` cleanup.
/// 3. Keyless Douban & optional TMDB metadata scraper settings & cache stats.
/// 4. Native `libmpv` playback preferences & Only影视 about card.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.sourceManager, this.graft});

  final SourceManager sourceManager;

  /// Host graft for the source config center; null in direct widget
  /// tests (entry then explains itself instead of opening).
  final BundleHostGraft? graft;

  /// Resolves the subscription URL to submit from the settings text field:
  /// when the user leaves the masked echo (`https://user:***@host/...`)
  /// untouched, preserves [persistedRealUrl] so embedded credentials are not
  /// lost and plaintext passwords are never displayed on screen.
  @visibleForTesting
  static String resolveSubmittedSubscriptionUrl({
    required String inputText,
    required String persistedRealUrl,
  }) {
    final trimmedInput = inputText.trim();
    final trimmedPersisted = persistedRealUrl.trim();
    if (trimmedInput.isEmpty) return '';
    if (trimmedPersisted.isNotEmpty &&
        trimmedInput == HttpClient.maskUserInfoForDisplay(trimmedPersisted)) {
      return trimmedPersisted;
    }
    return trimmedInput;
  }

  @override
  State<SettingsPage> createState() => SettingsPageState();
}

class SettingsPageState extends State<SettingsPage> {
  final TextEditingController _subUrlController = TextEditingController();
  final TextEditingController _tmdbController = TextEditingController();
  final FocusNode _settingsRootFocus = FocusNode(debugLabel: 'SettingsRoot');

  String _persistedSubscriptionUrl = '';
  int _selectedSettingsGroup = 0;

  /// Wide (Mac/desktop) settings: right detail pane scrolls on its
  /// own; the left group menu stays fixed (v1.2.7).
  final ScrollController _settingsDetailScroll = ScrollController();

  /// Phone second-level menu: null = group list, else open group.
  int? _phoneGroupIndex;

  /// v1.3.3 播放器设置三级菜单子分组 (null = 分组列表).
  String? _playerSubgroup;

  /// Called by `CupoShell._handleBackAction` so system Back (Android
  /// back key / gesture, TV remote, Esc) from a phone second-level
  /// settings group returns to the first-level group list instead of
  /// falling through to the shell's "non-Home tab returns Home" layer.
  /// The second level is in-page state, not a Navigator route, so
  /// without this hook nothing intercepts the pop. Returns false at
  /// the first level so the shell keeps its normal back behaviour.
  bool handleBackPressed() {
    if (!mounted) return false;
    if (_playerSubgroup != null) {
      setState(() => _playerSubgroup = null);
      return true;
    }
    if (_phoneGroupIndex == null) return false;
    setState(() => _phoneGroupIndex = null);
    return true;
  }

  bool _isImporting = false;
  CloudAccountInfo? _quarkAccount;
  CloudAccountInfo? _ucAccount;
  CloudAccountInfo? _baiduAccount;
  bool _checkingQuark = false;
  bool _checkingUc = false;
  bool _checkingBaidu = false;
  Set<String> _panBoundIds = const {};
  int _metaCacheCount = 0;
  int? _playbackCacheBytes;

  void _syncSubscriptionUrlField(String realUrl) {
    final trimmed = realUrl.trim();
    _persistedSubscriptionUrl = trimmed;
    _subUrlController.text = HttpClient.maskUserInfoForDisplay(trimmed);
  }

  @override
  void initState() {
    super.initState();
    final storage = widget.sourceManager.storage;
    if (storage.isInitialized) {
      _syncSubscriptionUrlField(storage.subscriptionUrl);
      _tmdbController.text = storage.tmdbToken;
      _loadAsyncStatuses();
    }
    widget.sourceManager.addListener(_onManagerChanged);
    widget.sourceManager.updateService.addListener(_onManagerChanged);
    FocusManager.instance.addListener(_onGlobalFocusChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onGlobalFocusChanged);
    widget.sourceManager.updateService.removeListener(_onManagerChanged);
    widget.sourceManager.removeListener(_onManagerChanged);
    _settingsRootFocus.dispose();
    _settingsDetailScroll.dispose();
    _subUrlController.dispose();
    _tmdbController.dispose();
    super.dispose();
  }

  void _onGlobalFocusChanged() {
    if (!mounted) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null || primary.context == null) return;
    var cur = primary.parent;
    var insideSettings = false;
    while (cur != null) {
      if (cur == _settingsRootFocus) {
        insideSettings = true;
        break;
      }
      cur = cur.parent;
    }
    if (!insideSettings) return;
    if (!CupoFocusNavigationTracker.isRecentDirectionalNavigation) return;
    final ctx = primary.context!;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !ctx.mounted) return;
      if (Scrollable.maybeOf(ctx) != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.35,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  /// Cache stats and each cloud-account verification load independently
  /// and concurrently: they used to run strictly sequentially, so slow
  /// cache IO (or one hung provider check) delayed — and on error,
  /// permanently blocked — the Baidu/Quark/UC status badges behind it.
  void _loadAsyncStatuses() {
    unawaited(_loadCacheStats());
    unawaited(_verifyQuarkStatus());
    unawaited(_verifyUcStatus());
    unawaited(_verifyBaiduStatus());
    unawaited(_loadPanBoundIds());
  }

  /// Bound status for bundle pan providers beyond the shell-native
  /// 夸克/UC/百度 cards (115/阿里/天翼/移动/123): credential presence
  /// in secure storage only, values never read into UI state.
  Future<void> _loadPanBoundIds() async {
    final graft = widget.graft;
    if (graft == null) return;
    final bound = <String>{};
    for (final provider in kPanProviders) {
      try {
        final v = await graft.credentials.read(provider.storageKey);
        if (v != null && v.trim().isNotEmpty) bound.add(provider.id);
      } catch (_) {}
    }
    if (mounted) setState(() => _panBoundIds = bound);
  }

  Future<void> _unbindPanProvider(PanProvider provider) async {
    final graft = widget.graft;
    if (graft == null) return;
    await graft.credentials.delete(provider.storageKey);
    if (!mounted) return;
    setState(() => _panBoundIds = {..._panBoundIds}..remove(provider.id));
    _toast('已解绑${provider.name}（已运行整包重启源后失效）');
  }

  Future<void> _loadCacheStats() async {
    final storage = widget.sourceManager.storage;
    try {
      final count = await widget.sourceManager.mediaMetaService
          .getDiskCacheCount();
      final cacheBytes = await storage.playbackCacheUsageBytes().catchError(
        (_) => 0,
      );
      if (!mounted) return;
      setState(() {
        _metaCacheCount = count;
        _playbackCacheBytes = cacheBytes;
      });
    } catch (_) {
      // Cache stats are informational; never block account badges.
    }
  }

  Future<void> _verifyQuarkStatus() async {
    final storage = widget.sourceManager.storage;
    if (storage.quarkCookie.trim().isEmpty) return;
    setState(() => _checkingQuark = true);
    CloudAccountInfo? info;
    try {
      info = await widget.sourceManager.panResolver.quark.verifyCookie(
        storage.quarkCookie,
      );
    } catch (_) {
      info = null;
    }
    if (!mounted) return;
    setState(() {
      _quarkAccount = info;
      _checkingQuark = false;
    });
  }

  Future<void> _verifyUcStatus() async {
    final storage = widget.sourceManager.storage;
    if (storage.ucCookie.trim().isEmpty) return;
    setState(() => _checkingUc = true);
    CloudAccountInfo? info;
    try {
      info = await widget.sourceManager.panResolver.uc.verifyCookie(
        storage.ucCookie,
      );
    } catch (_) {
      info = null;
    }
    if (!mounted) return;
    setState(() {
      _ucAccount = info;
      _checkingUc = false;
    });
  }

  Future<void> _verifyBaiduStatus() async {
    final storage = widget.sourceManager.storage;
    if (storage.baiduCookie.trim().isEmpty) return;
    setState(() => _checkingBaidu = true);
    CloudAccountInfo? info;
    try {
      info = await widget.sourceManager.panResolver.baidu.verifyCookie(
        storage.baiduCookie,
      );
    } catch (_) {
      info = null;
    }
    if (!mounted) return;
    setState(() {
      _baiduAccount = info;
      _checkingBaidu = false;
    });
  }

  // ---------------------------------------------------------------------------
  // Subscription & Site Management Actions
  // ---------------------------------------------------------------------------

  /// Add-subscription dialog (v1.2.0): the subscription group no
  /// longer keeps a permanent URL text field; tap + and choose
  /// 在线订阅 (paste cat-source link) or 本地包 (pick file).
  /// 切换猫源：毛玻璃列表选择弹窗（新 UI），先选再确认切换，
  /// 不再点一行就生硬切换。
  Future<void> _showSwitchSubscriptionDialog() async {
    final subs = widget.sourceManager.savedSubscriptions;
    if (subs.isEmpty) return;
    var selectedUrl =
        subs.where((s) => s.isCurrent).map((s) => s.url).firstOrNull ??
        subs.first.url;
    final picked = await showCupoGlassDialog<String>(
      context: context,
      title: '切换猫源',
      subtitle: '选择要使用的订阅，确认后切换',
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: ListView(
                key: const ValueKey('subscription_switch_list'),
                shrinkWrap: true,
                children: [
                  for (final sub in subs)
                    ListTile(
                      key: ValueKey('subscription_switch_${sub.url}'),
                      leading: Icon(
                        sub.isCurrent
                            ? Icons.check_circle_rounded
                            : Icons.rss_feed_rounded,
                        color: sub.url == selectedUrl
                            ? CupoColors.red
                            : CupoColors.textSecondary,
                      ),
                      title: Text(
                        sub.name,
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontWeight: sub.url == selectedUrl
                              ? FontWeight.w800
                              : FontWeight.w500,
                        ),
                      ),
                      subtitle: Text(
                        '${sub.siteCount} 个站源 · ${HttpClient.maskUserInfoForDisplay(sub.url)}${sub.isCurrent ? ' · 当前使用' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                      trailing: sub.url == selectedUrl
                          ? const Icon(
                              Icons.radio_button_checked_rounded,
                              color: CupoColors.red,
                            )
                          : const Icon(
                              Icons.radio_button_unchecked_rounded,
                              color: CupoColors.textMuted,
                            ),
                      onTap: () => setLocal(() => selectedUrl = sub.url),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('subscription_switch_confirm_btn'),
                    onPressed: () => Navigator.of(ctx).pop(selectedUrl),
                    child: const Text('切换到所选'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    final current = widget.sourceManager.savedSubscriptions
        .where((s) => s.isCurrent)
        .map((s) => s.url)
        .firstOrNull;
    if (picked == current) {
      _toast('已是当前猫源');
      return;
    }
    try {
      final ok = await _runImportLoading('正在切换订阅…', (setStage) async {
        setStage('启动站点并加载首页…');
        return widget.sourceManager.switchSavedSubscription(picked);
      });
      if (!mounted) return;
      if (ok) _syncSubscriptionUrlField(picked);
      _toast(ok ? '已切换订阅，首页为猫源自带推荐' : '切换失败');
    } catch (e) {
      if (!mounted) return;
      _toast(
        '切换失败：${HttpClient.redactCredentialsInText('$e'.replaceFirst('Bad state: ', '').replaceFirst('FormatException: ', ''))}',
      );
    }
    if (mounted) setState(() {});
  }

  Future<void> _showAddSubscriptionDialog() async {
    final controller = TextEditingController();
    var online = true;
    // v1.4.1: new-UI glass dialog (same as 切换猫源), not old alert.
    final action = await showCupoGlassDialog<String>(
      context: context,
      title: '添加订阅',
      subtitle: '在线订阅粘贴猫源链接，或选择本地包导入',
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  key: const ValueKey('subscription_add_online_chip'),
                  label: const Text('在线订阅'),
                  selected: online,
                  onSelected: (_) => setLocal(() => online = true),
                ),
                ChoiceChip(
                  key: const ValueKey('subscription_add_local_chip'),
                  label: const Text('本地包'),
                  selected: !online,
                  onSelected: (_) => setLocal(() => online = false),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (online)
              CupoTvTextField(
                key: const ValueKey('subscription_add_url_field'),
                controller: controller,
                decoration: const InputDecoration(
                  hintText: '猫源链接（index.js.md5 / .js / JSON）',
                  prefixIcon: Icon(
                    Icons.link_rounded,
                    color: CupoColors.textSecondary,
                  ),
                ),
                onSubmitted: (_) => Navigator.of(context).pop('online'),
              )
            else
              const Text(
                '选择 zip（含 index.js）/ index.js / json 本地包，校验后安装启动',
                style: TextStyle(color: CupoColors.textSecondary),
              ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey('subscription_add_confirm_btn'),
                    onPressed: () =>
                        Navigator.of(context).pop(online ? 'online' : 'local'),
                    icon: Icon(
                      online
                          ? Icons.download_rounded
                          : Icons.folder_zip_rounded,
                      size: 18,
                    ),
                    label: Text(online ? '导入' : '选择本地包'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    final input = controller.text;
    controller.dispose();
    if (!mounted || action == null) return;
    if (action == 'local') {
      await _importLocalPackage();
    } else {
      _subUrlController.text = input;
      await _importSubscription();
    }
  }

  /// Runs a long import behind an animated, non-dismissible
  /// loading dialog with stage text + elapsed seconds (v1.2.7:
  /// imports used to show nothing for 10s+ then suddenly appear).
  Future<T> _runImportLoading<T>(
    String title,
    Future<T> Function(void Function(String stage) setStage) action,
  ) async {
    final stage = ValueNotifier<String>('正在连接…');
    var dialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            child: ValueListenableBuilder<String>(
              valueListenable: stage,
              builder: (_, value, _) =>
                  CupoLoadingCard(title: title, detail: value),
            ),
          ),
        ),
      ).whenComplete(() => dialogOpen = false),
    );
    // Let the dialog paint before the heavy work starts.
    await Future<void>.delayed(const Duration(milliseconds: 60));
    try {
      return await action((value) => stage.value = value);
    } finally {
      if (dialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      stage.dispose();
    }
  }

  Future<void> _importSubscription() async {
    final persisted = _persistedSubscriptionUrl.isNotEmpty
        ? _persistedSubscriptionUrl
        : (widget.sourceManager.storage.isInitialized
              ? widget.sourceManager.storage.subscriptionUrl
              : '');
    final url = SettingsPage.resolveSubmittedSubscriptionUrl(
      inputText: _subUrlController.text,
      persistedRealUrl: persisted,
    );
    if (url.isEmpty) {
      _toast('请先输入订阅或站源 URL');
      return;
    }
    setState(() => _isImporting = true);
    try {
      final res = await _runImportLoading('正在导入猫源…', (setStage) async {
        setStage('下载并解析订阅…');
        final result = await widget.sourceManager.importSubscription(url);
        setStage('启动站点并加载首页…');
        return result;
      });
      if (!mounted) return;
      final now = DateTime.now();
      await widget.sourceManager.storage.setStringSetting(
        'subscription.updated_at',
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
            '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}',
      );
      _syncSubscriptionUrlField(
        widget.sourceManager.storage.isInitialized
            ? widget.sourceManager.storage.subscriptionUrl
            : url,
      );
      final multi = res.multiRepo;
      if (multi != null && multi.isMultiRepo) {
        if (res.sites.isEmpty) {
          final hint = res.isAndroidJarOnly
              ? SubscriptionLoader.kAndroidJarOnlyMessage
              : '默认线路暂不可用，请点击「切换线路 / 仓库」选择其他线路';
          _toast('已保存多仓列表，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint');
        } else {
          _toast(
            '已加载多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}',
          );
        }
      } else if (res.isAndroidJarOnly) {
        _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
      } else {
        final msg = res.usable
            ? res.loadSummary
            : (res.warnings.firstOrNull ?? '未发现可用站源');
        _toast(msg);
      }
    } catch (e) {
      if (mounted) _toast('导入失败：${HttpClient.redactCredentialsInText('$e')}');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _importLocalPackage({String? replaceEntryUrl}) async {
    if (_isImporting) {
      _toast('正在导入中，请稍候');
      return;
    }
    // v1.4.3: pickFile used to run outside any try/catch. On macOS
    // the sandboxed app lacked the user-selected files entitlement,
    // so file_picker threw ENTITLEMENT_NOT_FOUND before the panel
    // ever appeared and the tap looked like "no response at all".
    // The entitlement is now declared; still surface every picker
    // failure/cancel as a toast so this can never fail silently.
    PlatformFile? picked;
    try {
      picked = await FilePicker.pickFile(
        dialogTitle: replaceEntryUrl == null ? '选择本地包' : '选择新版本地包更新',
        type: FileType.custom,
        allowedExtensions: const ['zip', 'js', 'mjs', 'json'],
      );
    } catch (e) {
      if (mounted) {
        _toast('打开文件选择失败：${HttpClient.redactCredentialsInText('$e')}');
      }
      return;
    }
    if (!mounted) return;
    final path = picked?.path;
    if (picked == null) {
      _toast('未选择本地包文件，已取消导入');
      return;
    }
    if (path == null || path.isEmpty) {
      _toast('所选文件没有可读取的路径，请重新选择本地包');
      return;
    }
    setState(() => _isImporting = true);
    late final ({dynamic install, dynamic res}) imported;
    String? installedId;
    try {
      imported = await _runImportLoading('正在导入本地包…', (setStage) async {
        setStage('校验并安装本地包…');
        final install = await LocalPackageService.install(
          path,
          replaceId: replaceEntryUrl == null
              ? null
              : LocalPackageService.idFromEntryUrl(replaceEntryUrl),
        );
        installedId = install.id;
        setStage('启动站点并加载首页…');
        final res = await widget.sourceManager.importSubscription(
          install.entryUrl,
        );
        if (!res.usable) {
          throw FormatException(res.warnings.firstOrNull ?? '本地包未解析出可用站源');
        }
        return (install: install, res: res);
      });
      // Booted + imported: the previous install can go.
      if (installedId != null) {
        await LocalPackageService.commitInstall(installedId!);
      }
      final install = imported.install;
      final res = imported.res;
      if (!mounted) return;
      _syncSubscriptionUrlField(install.entryUrl);
      _toast(
        res.usable
            ? '本地包「${install.name}」已${replaceEntryUrl == null ? '导入' : '更新'}，'
                  '${res.sites.length} 个站源，首页为猫源自带推荐'
            : '本地包已安装但未解析出站源：${res.warnings.firstOrNull ?? ''}',
      );
      setState(() {});
    } catch (e) {
      // Restore the previous package (update) or remove the orphan
      // (fresh import) so a failed import leaves no half state.
      if (installedId != null) {
        await LocalPackageService.rollbackInstall(installedId!);
      }
      if (mounted) {
        _toast(
          '本地包导入失败：${HttpClient.redactCredentialsInText('$e'.replaceFirst('Bad state: ', '').replaceFirst('FormatException: ', ''))}',
        );
      }
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _deleteLocalPackage(String entryUrl) async {
    await widget.sourceManager.deleteSavedSubscription(entryUrl);
    await LocalPackageService.deleteByEntryUrl(entryUrl);
    if (!mounted) return;
    _toast('本地包已删除（文件与订阅记录）');
    setState(() {});
  }

  Future<void> _showLanPushQrDialog() async {
    await showLanPushQrDialog(
      context,
      sourceManager: widget.sourceManager,
      onPushApplied: (payload, result) {
        if (!mounted || !result.ok) return;
        final storage = widget.sourceManager.storage;
        if (payload.type == LanPushType.subscriptionUrl) {
          _syncSubscriptionUrlField(storage.subscriptionUrl);
        } else if (payload.type == LanPushType.tmdbToken) {
          _tmdbController.text = storage.tmdbToken;
        } else if (payload.type == LanPushType.quarkCookie ||
            payload.type == LanPushType.ucCookie) {
          _loadAsyncStatuses();
        }
        setState(() {});
        _toast('扫码推送成功：${HttpClient.redactCredentialsInText(result.message)}');
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Quark QR Login & Cookie Actions
  // ---------------------------------------------------------------------------

  Future<void> _showQuarkQrLoginDialog() async {
    final cookie = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _QuarkQrLoginDialog(
        quarkEngine: widget.sourceManager.panResolver.quark,
      ),
    );
    if (cookie != null && cookie.isNotEmpty) {
      await widget.sourceManager.storage.setQuarkCookie(cookie);
      final info = await widget.sourceManager.panResolver.quark.verifyCookie(
        cookie,
      );
      if (mounted) {
        setState(() => _quarkAccount = info);
        _toast(info != null ? '夸克网盘绑定成功：${info.nickname}' : '夸克 Cookie 已保存');
      }
    }
  }

  Future<void> _showPasteCookieDialog({required bool isQuark}) async {
    final initialValue = isQuark
        ? widget.sourceManager.storage.quarkCookie
        : widget.sourceManager.storage.ucCookie;
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => _PasteCookieDialog(
        title: isQuark ? '手动绑定夸克 Cookie' : '手动绑定 UC 网盘 Cookie',
        initialCookie: initialValue,
      ),
    );
    if (!mounted || raw == null) return;

    final trimmed = raw.trim();
    if (isQuark) {
      await widget.sourceManager.storage.setQuarkCookie(trimmed);
      final info = trimmed.isEmpty
          ? null
          : await widget.sourceManager.panResolver.quark.verifyCookie(trimmed);
      if (mounted) {
        setState(() => _quarkAccount = info);
        _toast(
          trimmed.isEmpty
              ? '已解绑夸克网盘'
              : (info != null
                    ? '夸克验证通过：${info.nickname}'
                    : 'Cookie 已保存，但未能验证昵称，请确认是否完整有效'),
        );
      }
    } else {
      await widget.sourceManager.storage.setUcCookie(trimmed);
      final info = trimmed.isEmpty
          ? null
          : await widget.sourceManager.panResolver.uc.verifyCookie(trimmed);
      if (mounted) {
        setState(() => _ucAccount = info);
        _toast(
          trimmed.isEmpty
              ? '已解绑 UC 网盘'
              : (info != null
                    ? 'UC 验证通过：${info.nickname}'
                    : 'Cookie 已保存，但未能验证账号状态，请确认是否完整有效'),
        );
      }
    }
  }

  Future<void> _clearCloudTemp({required bool isQuark}) async {
    try {
      final count = isQuark
          ? await widget.sourceManager.panResolver.quark.clearTempFolder(
              widget.sourceManager.storage.quarkCookie,
            )
          : await widget.sourceManager.panResolver.uc.clearTempFolder(
              widget.sourceManager.storage.ucCookie,
            );
      _toast(
        count > 0 ? '已清理 /Only_Temp 内 $count 个临时转存文件' : '/Only_Temp 目录已为空',
      );
    } catch (e) {
      _toast('清理失败：$e');
    }
  }

  Future<void> _showBaiduQrLoginDialog() async {
    final cookie = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _BaiduQrLoginDialog(
        baiduEngine: widget.sourceManager.panResolver.baidu,
      ),
    );
    if (cookie != null && cookie.isNotEmpty) {
      await widget.sourceManager.storage.setBaiduCookie(cookie);
      final info = await widget.sourceManager.panResolver.baidu.verifyCookie(
        cookie,
      );
      if (mounted) {
        setState(() => _baiduAccount = info);
        _toast(info != null ? '百度网盘绑定成功：${info.nickname}' : '百度 Cookie 已保存');
      }
    }
  }

  Future<void> _showPasteBaiduCookieDialog() async {
    final initialValue = widget.sourceManager.storage.baiduCookie;
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => _PasteCookieDialog(
        title: '手动绑定百度网盘 Cookie',
        initialCookie: initialValue,
      ),
    );
    if (!mounted || raw == null) return;

    final cleaned = BaiduDriveEngine.normalizeCookieInput(raw);
    await widget.sourceManager.storage.setBaiduCookie(cleaned);
    final info = cleaned.isEmpty
        ? null
        : await widget.sourceManager.panResolver.baidu.verifyCookie(cleaned);
    if (mounted) {
      setState(() => _baiduAccount = info);
      _toast(
        cleaned.isEmpty
            ? '已解绑百度网盘'
            : (info != null
                  ? '百度验证通过：${info.nickname}'
                  : 'Cookie 已保存，但未能验证账号状态，请确认 BDUSS / STOKEN 完整'),
      );
    }
  }

  Future<void> _clearBaiduTemp() async {
    try {
      final count = await widget.sourceManager.panResolver.baidu
          .clearTempFolder(widget.sourceManager.storage.baiduCookie);
      _toast(count > 0 ? '已清理 /Only_Temp 内 $count 个临时目录' : '/Only_Temp 目录已为空');
    } catch (e) {
      _toast('清理失败：$e');
    }
  }

  String _formatBaiduStatusText(bool initialized, String rawCookie) {
    if (_checkingBaidu) return '正在校验账号与会员状态...';
    if (_baiduAccount != null) {
      final acc = _baiduAccount!;
      final vipLabel = acc.vipType >= 2
          ? 'SVIP 超级会员 · 自动原画极速'
          : (acc.vipType == 1
                ? 'VIP 会员 · 自动 1080P 免限速'
                : '普通免费用户 · 自动 1080P 免限速');
      final quota = acc.totalBytes > 0
          ? ' · 已用 ${formatBytes(acc.usedBytes)} / ${formatBytes(acc.totalBytes)}'
          : '';
      return '已绑定：${acc.nickname} · $vipLabel$quota';
    }
    if (initialized && rawCookie.trim().isNotEmpty) {
      return '已保存 Cookie（点击刷新或重新绑定）';
    }
    return '未绑定 · 零 AppKey 扫码 / 粘贴 Cookie（SVIP 原画 + 普通号免限速 1080P）';
  }

  void _toast(String text) {
    if (!mounted) return;
    showCupoSnackBar(context, text);
  }

  // --- 备份与恢复 (v1.2.3) -------------------------------------------------
  // Plaintext sections never carry credentials; the optional encrypted
  // section (pan cookies / TMDB / credential URLs) is password-locked
  // and off by default. See docs/BACKUP-DESIGN-v1.2.3.md.

  BackupService _backupService() {
    final graft = widget.graft;
    return BackupService(
      widget.sourceManager.storage,
      hooks: BackupCredentialHooks(
        readPanCredentials: graft == null
            ? null
            : () async {
                final out = <String, String>{};
                for (final provider in kPanProviders) {
                  try {
                    final value = await graft.credentials.read(
                      provider.storageKey,
                    );
                    if (value != null && value.trim().isNotEmpty) {
                      out[provider.id] = value.trim();
                    }
                  } catch (_) {}
                }
                return out;
              },
        writePanCredentials: graft == null
            ? null
            : (values) async {
                for (final entry in values.entries) {
                  final provider = panProviderById(entry.key);
                  if (provider == null) continue;
                  await graft.credentials.save(
                    provider.storageKey,
                    entry.value,
                  );
                }
              },
        resolveCredentialUrl: graft?.vault.resolve,
        rememberCredentialUrl: graft == null
            ? null
            : (url) async {
                await graft.vault.remember(url);
              },
      ),
    );
  }

  String _backupCountsText(Map<BackupCategory, int> counts) {
    if (counts.isEmpty) return '（无内容）';
    return [
      for (final c in BackupCategory.values)
        if (counts.containsKey(c)) '${c.label} ${counts[c]} 条',
    ].join(' · ');
  }

  Future<void> _exportBackup() async {
    final storage = widget.sourceManager.storage;
    if (!storage.isInitialized) {
      _toast('数据尚未初始化，请稍后再试');
      return;
    }
    final selected = BackupCategory.values.toSet();
    var includeCredentials = false;
    final passwordController = TextEditingController();
    final confirmController = TextEditingController();
    String? errorText;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => CupoAlertDialog(
          title: const Text('导出备份'),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('勾选要备份的类别（默认全选）：'),
                  for (final category in BackupCategory.values)
                    CheckboxListTile(
                      key: ValueKey('backup_export_${category.name}'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(category.label),
                      value: selected.contains(category),
                      onChanged: (v) => setDialogState(() {
                        if (v == true) {
                          selected.add(category);
                        } else {
                          selected.remove(category);
                        }
                      }),
                    ),
                  const Divider(),
                  SwitchListTile(
                    key: const ValueKey('backup_export_credentials_switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('包含网盘 Cookie（加密）'),
                    subtitle: const Text(
                      '默认关：文件不含任何凭据，可放心分享。开启后八家网盘登录凭据、'
                      'TMDB 与带账号密码的订阅链接只进密码加密段。',
                    ),
                    value: includeCredentials,
                    onChanged: (v) =>
                        setDialogState(() => includeCredentials = v),
                  ),
                  if (includeCredentials) ...[
                    TextField(
                      key: const ValueKey('backup_export_password'),
                      controller: passwordController,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: '备份密码',
                        helperText: '至少 6 位，建议 8 位以上字母+数字；忘记将无法恢复 Cookie 段',
                      ),
                    ),
                    TextField(
                      key: const ValueKey('backup_export_password_confirm'),
                      controller: confirmController,
                      obscureText: true,
                      decoration: const InputDecoration(labelText: '再次输入备份密码'),
                    ),
                  ],
                  if (errorText != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorText!,
                      style: const TextStyle(color: CupoColors.red),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('backup_export_confirm'),
              onPressed: () {
                String? error;
                if (selected.isEmpty) {
                  error = '至少勾选一个类别';
                } else if (includeCredentials &&
                    passwordController.text.length < 6) {
                  error = '备份密码至少 6 位';
                } else if (includeCredentials &&
                    passwordController.text != confirmController.text) {
                  error = '两次输入的备份密码不一致';
                }
                if (error != null) {
                  setDialogState(() => errorText = error);
                  return;
                }
                Navigator.of(ctx).pop(true);
              },
              child: const Text('导出'),
            ),
          ],
        ),
      ),
    );
    final password = passwordController.text;
    passwordController.dispose();
    confirmController.dispose();
    if (confirmed != true || !mounted) return;
    try {
      final result = await _backupService().export(
        categories: selected,
        includeCredentials: includeCredentials,
        password: includeCredentials ? password : null,
      );
      if (!mounted) return;
      final saved = await FilePicker.saveFile(
        dialogTitle: '保存 Only影视 备份',
        fileName: result.fileName,
        bytes: utf8.encode(result.json),
        mimeType: 'application/json',
      );
      if (!mounted) return;
      if (saved == null) {
        _toast('已取消导出');
        return;
      }
      await _showBackupSummary('备份已导出', [
        _backupCountsText(result.counts),
        if (result.hasEncryptedSection)
          '含加密 Cookie 段（导入时需输入备份密码）'
        else if (result.credentialsRequestedButEmpty)
          '未发现可带出的网盘凭据，文件不含加密段'
        else
          '不含任何凭据，可放心分享/存网盘',
        if (result.strippedCredentialCount > 0)
          '${result.strippedCredentialCount} 条订阅含账号密码未带出（开启「包含网盘 Cookie」可加密带出）',
        if (result.localPackageNames.isNotEmpty)
          '本地包只记引用未打包：${result.localPackageNames.join('、')}（导入后需重新选择本地包文件）',
      ]);
    } catch (e) {
      if (mounted) {
        _toast('导出失败：${HttpClient.redactCredentialsInText('$e')}');
      }
    }
  }

  Future<void> _importBackup() async {
    final storage = widget.sourceManager.storage;
    if (!storage.isInitialized) {
      _toast('数据尚未初始化，请稍后再试');
      return;
    }
    // Same v1.4.3 guard as local-package import: a picker failure
    // (e.g. macOS sandbox entitlement) must toast, never vanish.
    PlatformFile? picked;
    try {
      picked = await FilePicker.pickFile(
        dialogTitle: '选择 Only影视 备份文件',
        type: FileType.custom,
        allowedExtensions: const ['json'],
      );
    } catch (e) {
      if (mounted) {
        _toast('打开文件选择失败：${HttpClient.redactCredentialsInText('$e')}');
      }
      return;
    }
    if (!mounted) return;
    if (picked == null) {
      _toast('未选择备份文件，已取消导入');
      return;
    }
    final service = _backupService();
    BackupPreview preview;
    try {
      final bytes = await picked.readAsBytes();
      if (bytes.length > BackupService.maxBackupBytes) {
        _toast('备份文件过大（上限 20MB），已拒绝导入');
        return;
      }
      preview = service.parse(utf8.decode(bytes));
    } on FormatException catch (e) {
      if (mounted) _toast('导入失败：${e.message}');
      return;
    } catch (e) {
      if (mounted) {
        _toast('导入失败：${HttpClient.redactCredentialsInText('$e')}');
      }
      return;
    }
    if (!mounted) return;

    var mode = BackupImportMode.merge;
    final passwordController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => CupoAlertDialog(
          title: const Text('导入备份预览'),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '备份时间：${preview.exportedAt.isEmpty ? '未知' : preview.exportedAt}',
                  ),
                  Text(
                    '来源版本：${preview.appVersion.isEmpty ? '旧版' : 'v${preview.appVersion}'}'
                    '（备份格式 v${preview.backupVersion}）',
                  ),
                  const SizedBox(height: 6),
                  Text(_backupCountsText(preview.counts)),
                  if (preview.skippedKeyCount > 0)
                    Text('旧版备份中 ${preview.skippedKeyCount} 个敏感/未知键已跳过'),
                  if (preview.localPackageNames.isNotEmpty)
                    Text(
                      '含本地包引用：${preview.localPackageNames.join('、')}'
                      '（导入后需重新选择本地包文件）',
                    ),
                  const Divider(),
                  RadioListTile<BackupImportMode>(
                    key: const ValueKey('backup_import_merge'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('合并（推荐）'),
                    subtitle: const Text('历史按进度取新、追剧/订阅/弹幕取并集、设置只补未设置项，不动当前订阅'),
                    value: BackupImportMode.merge,
                    // ignore: deprecated_member_use
                    groupValue: mode,
                    // ignore: deprecated_member_use
                    onChanged: (v) => setDialogState(() => mode = v!),
                  ),
                  RadioListTile<BackupImportMode>(
                    key: const ValueKey('backup_import_overwrite'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('覆盖'),
                    subtitle: const Text('以备份为准全量替换所含类别；执行前自动在应用目录留一份当前数据回滚点'),
                    value: BackupImportMode.overwrite,
                    // ignore: deprecated_member_use
                    groupValue: mode,
                    // ignore: deprecated_member_use
                    onChanged: (v) => setDialogState(() => mode = v!),
                  ),
                  if (preview.hasEncryptedSection) ...[
                    const Divider(),
                    const Text('此备份含加密 Cookie 段：'),
                    TextField(
                      key: const ValueKey('backup_import_password'),
                      controller: passwordController,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: '备份密码（留空则跳过 Cookie）',
                        helperText: '密码错误只跳过 Cookie 段，其余照常恢复',
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('backup_import_confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('开始导入'),
            ),
          ],
        ),
      ),
    );
    final password = passwordController.text;
    passwordController.dispose();
    if (confirmed != true || !mounted) return;
    try {
      final result = await service.import(
        preview,
        mode: mode,
        password: password.isEmpty ? null : password,
      );
      if (result.subscriptionsChanged) {
        // Reload persisted catalog so in-memory state cannot overwrite
        // the imported subscriptions on the next publish.
        await widget.sourceManager.init();
      }
      if (!mounted) return;
      setState(() {});
      await _showBackupSummary('备份导入完成', [
        '${mode == BackupImportMode.merge ? '合并' : '覆盖'}恢复：'
            '${_backupCountsText(result.appliedCounts)}',
        if (result.skippedSettingsKeys > 0)
          '设置 ${result.skippedSettingsKeys} 项本地已设置，保持本地值',
        switch (result.credentialStatus) {
          BackupCredentialStatus.restored => '网盘 Cookie 已恢复',
          BackupCredentialStatus.wrongPassword =>
            '备份密码错误，Cookie 段已跳过（其余已恢复），可重新导入并输入正确密码',
          BackupCredentialStatus.skippedNoPassword => '未输入备份密码，Cookie 段已跳过',
          BackupCredentialStatus.none => '备份不含凭据段',
        },
        if (result.localPackagesNeedingReimport.isNotEmpty)
          '本地包需重新选择文件导入：${result.localPackagesNeedingReimport.join('、')}',
        if (result.rollbackPath != null) '覆盖前回滚点已保存：${result.rollbackPath}',
      ]);
    } catch (e) {
      if (mounted) {
        _toast('导入失败：${HttpClient.redactCredentialsInText('$e')}');
      }
    }
  }

  Future<void> _showBackupSummary(String title, List<String> lines) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => CupoAlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in lines) ...[
                  Text(line),
                  const SizedBox(height: 6),
                ],
              ],
            ),
          ),
        ),
        actions: [
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  bool _openingConfigCenter = false;

  /// Source config center: the running bundle's own web page
  /// (pan QR login / site toggles). The port is taken fresh from the
  /// host on every open — never cached, it changes across restarts.
  /// Desktop multi-bundle installs pick which bundle to configure;
  /// Android only ever has one.
  Future<void> _openBundleConfigCenter({String? providerId}) async {
    if (_openingConfigCenter) return;
    final graft = widget.graft;
    final bundleUrls = widget.sourceManager.bundleUrls;
    if (graft == null || bundleUrls.isEmpty) {
      _toast('导入并启动猫源整包（index.js.md5）后，可在源配置中心扫码登录网盘');
      return;
    }
    var target = widget.sourceManager.activeBundleUrl ?? bundleUrls.first;
    if (bundleUrls.length > 1) {
      final picked = await showDialog<String>(
        context: context,
        builder: (ctx) => CupoAlertDialog(
          title: const Text('选择要配置的猫源整包'),
          content: SizedBox(
            width: 360,
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: bundleUrls.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (_, i) => ListTile(
                autofocus: bundleUrls[i] == target,
                leading: const Icon(Icons.settings_input_component_rounded),
                title: Text(
                  HttpClient.maskUserInfoForDisplay(bundleUrls[i]),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => Navigator.of(ctx).pop(bundleUrls[i]),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
          ],
        ),
      );
      if (!mounted || picked == null) return;
      target = picked;
    }
    _openingConfigCenter = true;
    var dialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const CupoAlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 16),
              Expanded(child: Text('正在启动猫源服务…')),
            ],
          ),
        ),
      ).whenComplete(() => dialogOpen = false),
    );
    try {
      final url = await graft.ensureConfigCenterUrl(target);
      if (!mounted) return;
      if (dialogOpen) Navigator.of(context, rootNavigator: true).pop();
      final port = Uri.parse(url).port;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) =>
              providerId != null ||
                  url.startsWith(
                    '${BundleHostGraft.configCenterFallbackScheme}://',
                  )
              // v1.4.11: an http(s) URL is the bundle's ORIGINAL
              // config center and is always opened as-is —
              // embedded on Android/iOS/Mac, and on
              // Windows/Linux BundleWebPage hands the same
              // original URL to the system browser. The
              // self-written native page is ONLY for the
              // only-config sentinel (trimmed bundle with no
              // config website at all).
              ? BundleConfigCenterPage(
                  graft: graft,
                  port: port,
                  focusProviderId: providerId,
                  sourceManager: widget.sourceManager,
                  onClosed: () =>
                      unawaited(graft.syncPanCredentialsFromBundle(port)),
                )
              : BundleWebPage(
                  url: url,
                  title: '源配置中心',
                  onClosed: () =>
                      unawaited(graft.syncPanCredentialsFromBundle(port)),
                ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      if (dialogOpen) Navigator.of(context, rootNavigator: true).pop();
      _toast('源配置中心打开失败：${HttpClient.redactCredentialsInText('$e')}');
    } finally {
      _openingConfigCenter = false;
      unawaited(_loadPanBoundIds());
    }
  }

  // --- UZN-style generic preference rows (persisted + instant) ---
  Widget _boolSettingRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String settingKey,
    bool defaultValue = false,
    Key? rowKey,
  }) {
    final storage = widget.sourceManager.storage;
    return SettingsSwitchRow(
      key: rowKey,
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: storage.boolSetting(settingKey, defaultValue: defaultValue),
      onChanged: (v) async {
        await storage.setBoolSetting(settingKey, v);
        if (mounted) setState(() {});
      },
    );
  }

  // --- Danmaku rows bound to the unified DanmakuSettings (the old
  // generic danmaku.* keys were persisted but never consumed; legacy
  // values are migrated in StorageService.danmakuSettings). ---
  Widget _danmakuBoolRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool Function(DanmakuSettings settings) read,
    required DanmakuSettings Function(DanmakuSettings settings, bool value)
    write,
  }) {
    final storage = widget.sourceManager.storage;
    return SettingsSwitchRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: read(storage.danmakuSettings),
      onChanged: (v) async {
        await storage.setDanmakuSettings(write(storage.danmakuSettings, v));
        if (mounted) setState(() {});
      },
    );
  }

  Widget _danmakuChoiceRow<T>({
    required IconData icon,
    required String title,
    required String subtitle,
    required T Function(DanmakuSettings settings) read,
    required DanmakuSettings Function(DanmakuSettings settings, T value) write,
    required Map<T, String> options,
  }) {
    final storage = widget.sourceManager.storage;
    final current = read(storage.danmakuSettings);
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: options[current] ?? '$current',
      onTap: () async {
        final picked = await showCupoChoiceDialog<T>(
          context: context,
          title: title,
          subtitle: subtitle,
          options: options,
          current: current,
        );
        if (picked != null) {
          await storage.setDanmakuSettings(
            write(storage.danmakuSettings, picked),
          );
          if (mounted) setState(() {});
        }
      },
    );
  }

  Widget _choiceSettingRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String settingKey,
    required Map<String, String> options,
    required String defaultValue,
    String? currentOverride,
    Future<void> Function(String picked)? onPicked,
  }) {
    final storage = widget.sourceManager.storage;
    final current =
        currentOverride ??
        storage.stringSetting(settingKey, defaultValue: defaultValue);
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: options[current] ?? current,
      onTap: () async {
        final picked = await showCupoChoiceDialog<String>(
          context: context,
          title: title,
          subtitle: subtitle,
          options: options,
          current: current,
        );
        if (picked != null) {
          await storage.setStringSetting(settingKey, picked);
          await onPicked?.call(picked);
          if (mounted) setState(() {});
        }
      },
    );
  }

  /// Choice row backed by a dedicated storage field (not the generic
  /// `cupox.setting.` prefix), e.g. preferred audio/subtitle language.
  Widget _storageChoiceRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String current,
    required Map<String, String> options,
    required Future<void> Function(String picked) onPicked,
  }) {
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: options[current] ?? current,
      onTap: () async {
        final picked = await showCupoChoiceDialog<String>(
          context: context,
          title: title,
          subtitle: subtitle,
          options: options,
          current: current,
        );
        if (picked != null) {
          await onPicked(picked);
          if (mounted) setState(() {});
        }
      },
    );
  }

  Future<void> _clearPlaybackCache() async {
    final storage = widget.sourceManager.storage;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupoAlertDialog(
        title: const Text('清理缓冲缓存'),
        content: Text(
          '将删除剧照/首页缓存、海报图片缓存与内核磁盘缓存'
          '（当前约 ${formatBytes(_playbackCacheBytes ?? 0)}），'
          '不影响观看历史、收藏与站源配置。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final freed = await storage.clearPlaybackCache();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    if (!mounted) return;
    setState(() {
      _playbackCacheBytes = 0;
      _metaCacheCount = 0;
    });
    _toast('已清理缓冲缓存，释放 ${formatBytes(freed)}');
  }

  Widget _textSettingRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String settingKey,
    String hint = '',
  }) {
    final storage = widget.sourceManager.storage;
    final current = storage.stringSetting(settingKey);
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: current.isEmpty ? '未设置' : current,
      onTap: () async {
        final controller = TextEditingController(text: current);
        // v1.3.5: text-setting dialogs (EPG屏蔽分类 etc) use the same
        // obsidian frosted-glass shell as every other dialog.
        final saved = await showCupoGlassDialog<bool>(
          context: context,
          title: title,
          subtitle: subtitle,
          builder: (ctx) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                style: const TextStyle(color: CupoColors.textPrimary),
                decoration: InputDecoration(
                  hintText: hint,
                  labelText: title,
                  prefixIcon: Icon(icon, color: CupoColors.red, size: 18),
                ),
                autofocus: true,
                onSubmitted: (_) => Navigator.of(ctx).pop(true),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(true),
                    child: const Text('保存'),
                  ),
                ],
              ),
            ],
          ),
        );
        if (saved == true) {
          await storage.setStringSetting(settingKey, controller.text.trim());
          if (mounted) setState(() {});
        }
        controller.dispose();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final storage = widget.sourceManager.storage;
    final initialized = storage.isInitialized;
    final sync = widget.sourceManager.lanHistorySync;
    final sites = widget.sourceManager.sites;

    final quarkBound = initialized && storage.quarkCookie.trim().isNotEmpty;
    final viewPadding = MediaQuery.paddingOf(context);

    // UZN-style settings order, identical on every platform with playback
    // first: 播放器设置 / 站源与订阅 / 网盘 / 界面与导航（仅手机）/ 关于与更新.
    // Wide screens render Master-Detail (group list left, selected group
    // right); phones render the same groups in the same order stacked.
    final settingsGroups = <({String title, IconData icon, Widget child})>[
      (
        title: '播放器设置',
        icon: Icons.play_circle_outline_rounded,
        child: SettingsGroupCard(
          title: '播放器设置',
          subtitle: '播放与内核 · 画面 · 音频字幕 · 手势续播 · 缓冲网络',
          children: [
            // v1.3.3 三级菜单: 播放器设置一级分组 -> 子分组 -> 选项.
            // 弹幕已删 (只留设置里的弹幕服务).
            if (_playerSubgroup == null) ...[
              SettingsRow(
                key: const ValueKey('player_subgroup_kernel'),
                icon: Icons.memory_rounded,
                title: '播放与内核',
                subtitle: '内核 · 硬解 · 倍速 · 内核高级',
                onTap: () => setState(() => _playerSubgroup = 'kernel'),
              ),
              SettingsRow(
                key: const ValueKey('player_subgroup_picture'),
                icon: Icons.aspect_ratio_rounded,
                title: '画面与显示',
                subtitle: '比例 · 横屏 · 徽章 · 剧照刮削',
                onTap: () => setState(() => _playerSubgroup = 'picture'),
              ),
              SettingsRow(
                key: const ValueKey('player_subgroup_audio'),
                icon: Icons.subtitles_rounded,
                title: '音频与字幕',
                subtitle: '字幕样式 · 默认音轨/字幕语言',
                onTap: () => setState(() => _playerSubgroup = 'audio'),
              ),
              SettingsRow(
                key: const ValueKey('player_subgroup_gesture'),
                icon: Icons.touch_app_rounded,
                title: '手势与续播',
                subtitle: '快进 · 长按倍速 · 续播 · 自动下一集',
                onTap: () => setState(() => _playerSubgroup = 'gesture'),
              ),
              SettingsRow(
                key: const ValueKey('player_subgroup_buffer'),
                icon: Icons.network_check_rounded,
                title: '缓冲与网络',
                subtitle: '预加载 · 缓冲 · SSL · 缓存清理',
                onTap: () => setState(() => _playerSubgroup = 'buffer'),
              ),
            ] else
              SettingsRow(
                key: const ValueKey('player_subgroup_back'),
                icon: Icons.arrow_back_rounded,
                title: '返回播放器设置分组',
                onTap: () => setState(() => _playerSubgroup = null),
              ),
            if (_playerSubgroup == 'picture')
              SettingsSwitchRow(
                icon: Icons.image_search_rounded,
                title: '启用豆瓣免 Key 高清剧照刮削',
                subtitle: '自动拉取 16:9 横版剧照、评分与简介，本地磁盘缓存 30 天',
                value: initialized ? storage.doubanScrapeEnabled : true,
                onChanged: (v) async {
                  await storage.setDoubanScrapeEnabled(v);
                  if (mounted) setState(() {});
                },
              ),
            if (_playerSubgroup == 'picture')
              SettingsCustomRow(
                child: Row(
                  children: [
                    Expanded(
                      child: CupoTvTextField(
                        controller: _tmdbController,
                        decoration: const InputDecoration(
                          labelText: '可选 TMDB API Key / Bearer Token',
                          hintText: '留空则纯免 Key 走豆瓣高清剧照（按确定编辑）',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton(
                      onPressed: () async {
                        await storage.setTmdbToken(_tmdbController.text.trim());
                        _toast('TMDB 配置已保存');
                      },
                      child: const Text('保存'),
                    ),
                  ],
                ),
              ),
            if (_playerSubgroup == 'picture')
              SettingsRow(
                icon: Icons.cleaning_services_outlined,
                title: '清空剧照缓存',
                subtitle: '清除本地缓存的剧照、评分与简介，下次自动重新刮削',
                value: '$_metaCacheCount 条',
                onTap: () async {
                  await widget.sourceManager.mediaMetaService.clearAllCache();
                  if (mounted) {
                    setState(() => _metaCacheCount = 0);
                    _toast('已清空全部本地剧照缓存');
                  }
                },
              ),

            if (_playerSubgroup == 'kernel')
              SettingsRow(
                key: const ValueKey('settings_playback_kernel_row'),
                icon: Icons.memory_rounded,
                title: '播放内核',
                subtitle: Platform.isAndroid
                    ? 'MPV / ExoPlayer（Media3）双内核，播放界面「内核」切换'
                    : Platform.isIOS || Platform.isMacOS
                    ? (AeKernel.isSupported(
                            isIOS: Platform.isIOS,
                            isMacOS: Platform.isMacOS,
                            osVersion: Platform.operatingSystemVersion,
                          )
                          ? 'AetherEngine（ae）当前系统可用，播放界面「内核」切换，不兼容自动回退 MPV'
                          : '当前系统过旧无 AetherEngine（需 iOS 17.4 / macOS 14.4+），自动回退 MPV')
                    : '当前 MPV；AetherEngine（ae）仅支持苹果平台，本平台维持 MPV',
                value: storage.playerKernel == 'exoplayer'
                    ? 'ExoPlayer'
                    : storage.playerKernel == 'ae'
                    ? 'AetherEngine'
                    : 'MPV',
                onTap: _showKernelInfo,
              ),
            if (_playerSubgroup == 'kernel')
              SettingsSwitchRow(
                icon: Icons.speed_rounded,
                title: '启用 GPU 硬件解码 (VideoToolbox / D3D11 / MediaCodec)',
                value: initialized ? storage.hardwareDecode : true,
                onChanged: (v) async {
                  await storage.setHardwareDecode(v);
                  if (mounted) setState(() {});
                },
              ),
            if (_playerSubgroup == 'gesture')
              ListenableBuilder(
                listenable: sync,
                builder: (context, _) {
                  final enabled = initialized && storage.lanHistorySyncEnabled;
                  final count = sync.onlinePeerCount;
                  return Row(
                    children: [
                      Expanded(
                        child: SettingsSwitchRow(
                          icon: Icons.sync_rounded,
                          title: '局域网自动同步观看进度',
                          subtitle: !enabled
                              ? '同 Wi-Fi 下自动双向同步观影历史与续播进度'
                              : count == 0
                              ? '等待发现同 Wi-Fi 设备'
                              : '已发现 $count 台局域网设备',
                          value: enabled,
                          onChanged: sync.setEnabled,
                        ),
                      ),
                      TextButton(
                        onPressed: !enabled || sync.isSyncing
                            ? null
                            : () async {
                                await sync.start();
                                final synced = await sync.syncNow();
                                if (!mounted) return;
                                _toast(
                                  synced > 0
                                      ? '已同步 $synced 台设备'
                                      : sync.onlinePeerCount == 0
                                      ? '等待发现同 Wi-Fi 设备'
                                      : '同步未成功，请检查网络',
                                );
                              },
                        child: Text(sync.isSyncing ? '同步中' : '立即同步'),
                      ),
                    ],
                  );
                },
              ),
            if (_playerSubgroup == 'kernel')
              SettingsCustomRow(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.fast_forward_rounded,
                      size: 19,
                      color: CupoColors.red,
                    ),
                    const SizedBox(width: 12),
                    const Text(
                      '默认倍速',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          children: [
                            for (final rate in const [1.0, 1.25, 1.5, 2.0])
                              CupoFocusPill(
                                label: '${rate}x',
                                selected:
                                    initialized &&
                                    (storage.defaultSpeed - rate).abs() < 0.01,
                                fontSize: 12,
                                borderRadius: 10,
                                backgroundColor: CupoColors.surfaceElevated,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                                onSelect: () async {
                                  await storage.setDefaultSpeed(rate);
                                  if (mounted) setState(() {});
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_playerSubgroup == 'picture')
              SettingsCustomRow(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.aspect_ratio_rounded,
                      size: 19,
                      color: CupoColors.red,
                    ),
                    const SizedBox(width: 12),
                    const Text(
                      '默认画面比例',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          children: [
                            for (final spec in PlayerAspectSpec.cycleOrder)
                              CupoFocusPill(
                                label: spec.shortLabel,
                                selected:
                                    initialized &&
                                    storage.aspectRatioMode == spec.id,
                                fontSize: 12,
                                borderRadius: 10,
                                backgroundColor: CupoColors.surfaceElevated,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                                onSelect: () async {
                                  await storage.setAspectRatioMode(spec.id);
                                  await storage.setStringSetting(
                                    PlayerSettingKeys.aspectFill,
                                    PlayerSettings.specIdToAspectFill(spec.id),
                                  );
                                  if (mounted) setState(() {});
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_playerSubgroup == 'picture')
              _choiceSettingRow(
                icon: Icons.aspect_ratio_rounded,
                title: '画面填充 / 调整比例',
                subtitle: '视频画面适配方式，播放页切换画面也会同步到这里',
                settingKey: 'player.aspect_fill',
                options: const {
                  'fit': '适应屏幕',
                  'fill': '填充裁剪',
                  'stretch': '拉伸铺满',
                  'original': '原始比例',
                },
                defaultValue: 'fit',
                currentOverride:
                    initialized &&
                        !storage.hasSetting(PlayerSettingKeys.aspectFill)
                    ? PlayerSettings.specIdToAspectFill(storage.aspectRatioMode)
                    : null,
                onPicked: (picked) => storage.setAspectRatioMode(
                  PlayerSettings.aspectFillToSpecId(picked),
                ),
              ),
            if (_playerSubgroup == 'picture')
              _boolSettingRow(
                icon: Icons.screen_rotation_rounded,
                title: '优先横屏播放',
                subtitle: '进入播放页自动横屏，退出恢复',
                settingKey: 'player.prefer_landscape',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.subtitles_rounded,
                title: '字幕大小',
                subtitle: '外挂/内封字幕字号档位，与播放页字幕缩放同步',
                settingKey: 'player.subtitle_size',
                options: const {
                  'small': '小',
                  'medium': '中',
                  'large': '大',
                  'xlarge': '特大',
                },
                defaultValue: 'medium',
                currentOverride:
                    initialized &&
                        !storage.hasSetting(PlayerSettingKeys.subtitleSize)
                    ? PlayerSettings.subtitleScaleToSizeKey(
                        storage.subtitleScale,
                      )
                    : null,
                onPicked: (picked) => storage.setSubtitleScale(
                  PlayerSettings.subtitleSizeScale(picked),
                ),
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.opacity_rounded,
                title: '字幕透明度',
                subtitle: '字幕文字不透明度',
                settingKey: 'player.subtitle_opacity',
                options: const {'100': '100%', '85': '85%', '70': '70%'},
                defaultValue: '100',
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.format_color_text_rounded,
                title: '字幕颜色',
                subtitle: '字幕文字颜色（播放页覆盖层与内核渲染同步）',
                settingKey: 'player.subtitle_color',
                options: const {
                  'white': '白色',
                  'yellow': '黄色',
                  'cyan': '青色',
                  'green': '绿色',
                },
                defaultValue: 'white',
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.border_color_rounded,
                title: '字幕描边',
                subtitle: '字幕文字描边粗细',
                settingKey: 'player.subtitle_border',
                options: const {'none': '无描边', 'thin': '细描边', 'thick': '粗描边'},
                defaultValue: 'thin',
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.rectangle_rounded,
                title: '字幕底框',
                subtitle: '字幕文字背景框',
                settingKey: 'player.subtitle_background',
                options: const {
                  'none': '无底框',
                  'translucent': '半透明黑',
                  'solid': '不透明黑',
                },
                defaultValue: 'none',
              ),
            if (_playerSubgroup == 'audio')
              _choiceSettingRow(
                icon: Icons.vertical_align_bottom_rounded,
                title: '字幕底部位置',
                subtitle: '字幕距画面底部的距离，与播放页字幕位置同步',
                settingKey: 'player.subtitle_bottom',
                options: const {'low': '靠下', 'default': '默认', 'high': '靠上'},
                defaultValue: 'default',
                currentOverride:
                    initialized &&
                        !storage.hasSetting(PlayerSettingKeys.subtitleBottom)
                    ? PlayerSettings.subtitleMarginToBottomKey(
                        storage.subtitleBottomMargin,
                      )
                    : null,
                onPicked: (picked) => storage.setSubtitleBottomMargin(
                  PlayerSettings.subtitleBottomMargin(picked),
                ),
              ),
            if (_playerSubgroup == 'gesture')
              _choiceSettingRow(
                icon: Icons.fast_forward_rounded,
                title: '快进 / 快退秒数',
                subtitle: '双击或方向键单次跳转时长',
                settingKey: 'player.seek_seconds',
                options: const {
                  '5': '5 秒',
                  '10': '10 秒',
                  '15': '15 秒',
                  '30': '30 秒',
                },
                defaultValue: '10',
              ),
            if (_playerSubgroup == 'gesture')
              _choiceSettingRow(
                icon: Icons.speed_rounded,
                title: '长按倍速',
                subtitle: '长按画面临时加速的倍率',
                settingKey: 'player.long_press_speed',
                options: const {'1.5': '1.5x', '2': '2x', '3': '3x'},
                defaultValue: '2',
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.pause_circle_outline_rounded,
                title: '切后台自动暂停',
                subtitle: '切到后台或锁屏时暂停，回来手动继续',
                settingKey: 'player.background_pause',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.history_rounded,
                title: '续播弹窗提示',
                subtitle: '有历史进度时弹窗确认从上次位置继续',
                settingKey: 'player.resume_prompt',
                defaultValue: false,
              ),
            if (_playerSubgroup == 'buffer')
              _boolSettingRow(
                icon: Icons.skip_next_rounded,
                title: '预加载下一集',
                subtitle: '接近播完时提前缓冲下一集，减少切集等待',
                settingKey: 'player.preload_next',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'buffer')
              _choiceSettingRow(
                icon: Icons.timelapse_rounded,
                title: '预加载触发进度',
                subtitle: '播放进度达到该比例时开始预加载下一集',
                settingKey: 'player.preload_trigger',
                options: const {'70': '70%', '80': '80%', '90': '90%'},
                defaultValue: '80',
              ),
            if (_playerSubgroup == 'buffer')
              _choiceSettingRow(
                icon: Icons.storage_rounded,
                title: '缓冲上限',
                subtitle: '前向缓冲时长（传内核 cache-secs），越大越抗抖动越占内存',
                settingKey: 'player.buffer_limit',
                options: const {
                  'auto': '自动（按设备）',
                  '30': '30 秒',
                  '60': '60 秒',
                  '120': '120 秒',
                  '300': '300 秒',
                },
                defaultValue: 'auto',
              ),
            if (_playerSubgroup == 'buffer')
              _choiceSettingRow(
                icon: Icons.history_rounded,
                title: '向后缓冲时长',
                subtitle: '回退时保留的已缓冲内容（传内核 demuxer-max-back-bytes）',
                settingKey: 'player.back_buffer',
                options: const {
                  'auto': '自动（按设备）',
                  '10': '10 秒',
                  '30': '30 秒',
                  '60': '60 秒',
                  '120': '120 秒',
                },
                defaultValue: 'auto',
              ),
            if (_playerSubgroup == 'buffer')
              _boolSettingRow(
                icon: Icons.wifi_rounded,
                title: '仅 Wi-Fi 预加载',
                subtitle: '移动网络下不预加载下一集，省流量',
                settingKey: 'player.preload_wifi_only',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'picture')
              _boolSettingRow(
                icon: Icons.info_outline_rounded,
                title: '播放信息显示',
                subtitle: '播放页顶栏显示网速与缓冲进度信息',
                settingKey: 'player.show_info',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.bookmark_rounded,
                title: '记忆播放进度',
                subtitle: '关闭后不保存进度、也不从上次位置续播',
                settingKey: 'player.remember_progress',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.skip_next_rounded,
                title: '自动播放下一集',
                subtitle: '播完或到片尾时倒计时自动切下一集',
                settingKey: 'player.auto_next_episode',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.fast_forward_rounded,
                title: '自动跳片头片尾',
                subtitle: '按播放页为该剧设置的片头/片尾时长自动跳过',
                settingKey: 'player.auto_skip_intro_outro',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'gesture')
              _boolSettingRow(
                icon: Icons.volume_up_rounded,
                title: '系统音量手势',
                subtitle: '开启：右侧上下滑调系统音量；关闭：调应用内音量',
                settingKey: 'player.system_volume',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'audio')
              _storageChoiceRow(
                icon: Icons.audiotrack_rounded,
                title: '默认音轨语言',
                subtitle: '多音轨时优先选择该语言（播放页选音轨也会更新）',
                current: initialized ? storage.preferredAudioLang : '',
                options: const {
                  '': '自动',
                  'zh': '中文',
                  'yue': '粤语',
                  'en': '英语',
                  'ja': '日语',
                  'ko': '韩语',
                },
                onPicked: storage.setPreferredAudioLang,
              ),
            if (_playerSubgroup == 'audio')
              _storageChoiceRow(
                icon: Icons.subtitles_rounded,
                title: '默认字幕语言',
                subtitle: '多字幕时优先选择该语言；选关闭则默认不显示字幕',
                current: initialized ? storage.preferredSubtitleLang : '',
                options: const {
                  '': '自动',
                  'zh': '中文',
                  'yue': '粤语',
                  'en': '英语',
                  'ja': '日语',
                  'ko': '韩语',
                  'off': '关闭字幕',
                },
                onPicked: storage.setPreferredSubtitleLang,
              ),
            if (_playerSubgroup == 'picture')
              _boolSettingRow(
                icon: Icons.badge_rounded,
                title: '媒体徽章显示',
                subtitle: '播放页顶栏显示清晰度与硬解/软解徽章',
                settingKey: 'player.show_media_badges',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'buffer')
              SettingsSwitchRow(
                key: const ValueKey('settings_ignore_ssl_switch'),
                icon: Icons.lock_open_rounded,
                title: '忽略 SSL 证书错误',
                subtitle: '证书过期/自签名的 HTTPS 源也能加载（UZN 同款，默认关，开启有安全风险）',
                value: initialized && storage.boolSetting('player.ignore_ssl'),
                onChanged: (v) async {
                  HttpClient.ignoreSslErrors = v;
                  await storage.setBoolSetting('player.ignore_ssl', v);
                  if (mounted) setState(() {});
                },
              ),
            if (_playerSubgroup == 'picture')
              _boolSettingRow(
                icon: Icons.title_rounded,
                title: '标题与 Logo 显示',
                subtitle: '播放页顶栏显示 Only Logo 与片名',
                settingKey: 'player.show_title_logo',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'buffer')
              SettingsRow(
                key: const ValueKey('settings_playback_cache_row'),
                icon: Icons.cleaning_services_outlined,
                title: '缓冲文件管理',
                subtitle: '剧照/首页/海报图片/内核磁盘缓存，点击清理',
                value: _playbackCacheBytes == null
                    ? '计算中'
                    : formatBytes(_playbackCacheBytes!),
                onTap: _clearPlaybackCache,
              ),
            if (_playerSubgroup == 'kernel')
              _choiceSettingRow(
                icon: Icons.memory_rounded,
                title: '内核高级 · 解码模式',
                subtitle: '传内核 hwdec；自动跟随上方硬件解码开关，其余为强制模式',
                settingKey: 'player.hwdec_mode',
                options: const {
                  'auto': '自动',
                  'direct': '硬解直出',
                  'copy': '硬解拷贝',
                  'software': '软件解码',
                },
                defaultValue: 'auto',
              ),
            if (_playerSubgroup == 'kernel')
              _boolSettingRow(
                icon: Icons.cached_rounded,
                title: '内核高级 · 启用缓存',
                subtitle: '传内核 cache；关闭后边下边播不预缓冲（弱网易卡）',
                settingKey: 'player.mpv_cache',
                defaultValue: true,
              ),
            if (_playerSubgroup == 'kernel')
              _boolSettingRow(
                icon: Icons.folder_rounded,
                title: '内核高级 · 磁盘缓存',
                subtitle: '传内核 cache-on-disk/cache-dir，缓冲落盘（可在上方清理）',
                settingKey: 'player.mpv_disk_cache',
                defaultValue: false,
              ),
            if (_playerSubgroup == 'kernel')
              _choiceSettingRow(
                icon: Icons.timer_outlined,
                title: '内核高级 · 网络超时',
                subtitle: '传内核 network-timeout，超时后自动重试/切线路',
                settingKey: 'player.mpv_network_timeout',
                options: const {
                  '10': '10 秒',
                  '20': '20 秒',
                  '30': '30 秒',
                  '60': '60 秒',
                },
                defaultValue: '20',
              ),
            if (_playerSubgroup == 'kernel')
              _choiceSettingRow(
                icon: Icons.speed_rounded,
                title: '内核高级 · 掉帧策略',
                subtitle: '传内核 framedrop；解码跟不上时如何丢帧保流畅',
                settingKey: 'player.mpv_framedrop',
                options: const {
                  'vo': '丢显示帧（推荐）',
                  'decoder': '丢解码帧',
                  'no': '不丢帧',
                },
                defaultValue: 'vo',
              ),
            if (_playerSubgroup == 'kernel')
              _choiceSettingRow(
                icon: Icons.volume_up_rounded,
                title: '内核高级 · 音量上限',
                subtitle: '传内核 volume-max，播放页音量滑杆上限同步',
                settingKey: 'player.mpv_volume_max',
                options: const {'100': '100%', '130': '130%', '150': '150%'},
                defaultValue: '130',
              ),
            if (_playerSubgroup == 'kernel')
              _storageChoiceRow(
                icon: Icons.speaker_rounded,
                title: '内核高级 · 音频声道',
                subtitle: '传内核 audio-channels；环绕声异常时可强制立体声',
                current: initialized ? storage.audioChannelMode : 'auto-safe',
                options: const {'auto-safe': '自动', 'stereo': '强制立体声'},
                onPicked: storage.setAudioChannelMode,
              ),
          ],
        ),
      ),
      (
        title: '订阅管理',
        icon: Icons.rss_feed_rounded,
        child: SettingsGroupCard(
          title: '订阅管理',
          subtitle: '多订阅并存 · 列表选择切换',
          children: [
            SettingsRow(
              key: const ValueKey('settings_subscription_add_btn'),
              icon: Icons.add_circle_rounded,
              title: '添加订阅',
              subtitle: '点加号弹窗输入猫源链接（在线订阅）或选择本地包',
              value: '添加',
              onTap: _isImporting ? null : _showAddSubscriptionDialog,
            ),
            SettingsRow(
              key: const ValueKey('settings_subscription_switch_btn'),
              icon: Icons.swap_horiz_rounded,
              title: '切换猫源',
              subtitle: widget.sourceManager.savedSubscriptions.isEmpty
                  ? '尚未添加订阅'
                  : '当前：${widget.sourceManager.savedSubscriptions.where((s) => s.isCurrent).map((s) => s.name).firstOrNull ?? '未选择'} · 点开列表自己选',
              value: '${widget.sourceManager.savedSubscriptions.length} 个',
              onTap:
                  _isImporting ||
                      widget.sourceManager.savedSubscriptions.isEmpty
                  ? null
                  : _showSwitchSubscriptionDialog,
            ),
            for (final sub in widget.sourceManager.savedSubscriptions.where(
              (s) => s.url.startsWith('file://'),
            ))
              SettingsRow(
                icon: Icons.inventory_2_rounded,
                title: '本地包 · ${sub.name}',
                subtitle: '${sub.siteCount} 个站源 · 点按选择新包更新',
                value: sub.isCurrent ? '当前' : '更新',
                onTap: _isImporting
                    ? null
                    : () => _importLocalPackage(replaceEntryUrl: sub.url),
              ),
            for (final sub in widget.sourceManager.savedSubscriptions.where(
              (s) => s.url.startsWith('file://'),
            ))
              SettingsRow(
                icon: Icons.delete_outline_rounded,
                title: '删除本地包 · ${sub.name}',
                subtitle: '删除安装文件与订阅记录，不影响其他订阅',
                accent: CupoColors.red,
                onTap: () => _deleteLocalPackage(sub.url),
              ),
            SettingsRow(
              key: const ValueKey('settings_bundle_config_center_btn'),
              icon: Icons.settings_input_component_rounded,
              title: '源配置中心（网盘扫码登录）',
              subtitle: '整包自带配置页 · 网盘扫码登录与站源开关',
              accent: const Color(0xFF38BDF8),
              value: widget.sourceManager.bundleUrls.isEmpty
                  ? '未启动'
                  : '${widget.sourceManager.bundleUrls.length} 个整包',
              onTap: _openBundleConfigCenter,
            ),
            _boolSettingRow(
              rowKey: const ValueKey('settings_share_pan_cookie_row'),
              icon: Icons.cookie_outlined,
              title: '跨订阅共享网盘 Cookie',
              subtitle:
                  '免费默认开启：夸克/UC/百度等网盘登录凭据存入系统安全存储，'
                  '换订阅/线路自动复用、免重复扫码；关闭后每个订阅相互隔离，'
                  '新订阅不会拿到其他订阅的凭据（已运行整包重启源后生效）',
              settingKey: StorageService.sharePanCookieSettingKey,
              defaultValue: true,
            ),
            SettingsRow(
              key: const ValueKey('settings_site_list_btn'),
              icon: Icons.list_alt_rounded,
              title: '已导入站源',
              subtitle: sites.isEmpty
                  ? (widget.sourceManager.deletedSiteCount > 0
                        ? '站源已全部删除，点开可恢复'
                        : '尚未导入站源')
                  : '当前：${widget.sourceManager.activeSite?.name ?? '豆瓣发现'} · 点开启停/改名/拖拽排序/删除',
              value: '${sites.length} 个',
              onTap: sites.isEmpty && widget.sourceManager.deletedSiteCount == 0
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => _SiteListPage(
                          sourceManager: widget.sourceManager,
                          onOpenConfigCenter: _openBundleConfigCenter,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
      (
        title: '网盘',
        icon: Icons.cloud_outlined,
        child: SettingsGroupCard(
          title: '网盘',
          subtitle: '夸克 / UC / 百度 / 115 / 阿里 / 天翼 / 移动 / 123 · 原画转存',
          children: [
            SettingsCustomRow(
              child: _CloudBindCard(
                title: '夸克网盘 (Quark)',
                statusText: _checkingQuark
                    ? '正在校验账号状态...'
                    : _quarkAccount != null
                    ? '已绑定：${_quarkAccount!.nickname}'
                          '${_quarkAccount!.totalBytes > 0 ? ' · 已用 ${formatBytes(_quarkAccount!.usedBytes)} / ${formatBytes(_quarkAccount!.totalBytes)}' : ''}'
                    : (initialized && storage.quarkCookie.isNotEmpty
                          ? '已保存 Cookie（点击刷新或重新绑定）'
                          : '未绑定 · 扫码即享 4K 原画秒播'),
                bound: initialized && storage.quarkCookie.isNotEmpty,
                actions: [
                  FilledButton.icon(
                    onPressed: _showQuarkQrLoginDialog,
                    icon: const Icon(Icons.qr_code_rounded, size: 18),
                    label: const Text('扫码登录'),
                  ),
                  OutlinedButton(
                    onPressed: () => _showPasteCookieDialog(isQuark: true),
                    child: const Text('手动粘贴 Cookie'),
                  ),
                  if (initialized && storage.quarkCookie.isNotEmpty)
                    OutlinedButton(
                      onPressed: () => _clearCloudTemp(isQuark: true),
                      child: const Text('清理 /Only_Temp'),
                    ),
                ],
              ),
            ),
            SettingsCustomRow(
              child: _CloudBindCard(
                title: 'UC 网盘 (drive.uc.cn)',
                statusText: _checkingUc
                    ? '正在校验账号状态...'
                    : _ucAccount != null
                    ? '已绑定：${_ucAccount!.nickname}'
                          '${_ucAccount!.totalBytes > 0 ? ' · 已用 ${formatBytes(_ucAccount!.usedBytes)} / ${formatBytes(_ucAccount!.totalBytes)}' : ''}'
                    : (initialized && storage.ucCookie.isNotEmpty
                          ? '已保存 Cookie'
                          : '未绑定 · 支持 UC 分享链接原画直链'),
                bound: initialized && storage.ucCookie.isNotEmpty,
                actions: [
                  FilledButton.icon(
                    key: const ValueKey('settings_uc_qr_btn'),
                    onPressed: () => _openBundleConfigCenter(providerId: 'uc'),
                    icon: const Icon(Icons.qr_code_rounded, size: 18),
                    label: const Text('扫码登录'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _showPasteCookieDialog(isQuark: false),
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('手动粘贴 Cookie'),
                  ),
                  if (initialized && storage.ucCookie.isNotEmpty)
                    OutlinedButton(
                      onPressed: () => _clearCloudTemp(isQuark: false),
                      child: const Text('清理 /Only_Temp'),
                    ),
                ],
              ),
            ),
            SettingsCustomRow(
              child: _CloudBindCard(
                key: const ValueKey('settings_baidu_card'),
                title: '百度网盘 (pan.baidu.com)',
                statusText: _formatBaiduStatusText(
                  initialized,
                  initialized ? storage.baiduCookie : '',
                ),
                bound: initialized && storage.baiduCookie.trim().isNotEmpty,
                actions: [
                  FilledButton.icon(
                    key: const ValueKey('settings_baidu_qr_btn'),
                    onPressed: _showBaiduQrLoginDialog,
                    icon: const Icon(Icons.qr_code_rounded, size: 18),
                    label: const Text('百度官方扫码'),
                  ),
                  OutlinedButton(
                    key: const ValueKey('settings_baidu_paste_btn'),
                    onPressed: _showPasteBaiduCookieDialog,
                    child: const Text('粘贴 Cookie'),
                  ),
                  if (initialized && storage.baiduCookie.trim().isNotEmpty)
                    OutlinedButton(
                      key: const ValueKey('settings_baidu_clear_temp_btn'),
                      onPressed: _clearBaiduTemp,
                      child: const Text('清理 /Only_Temp'),
                    ),
                ],
              ),
            ),
            for (final provider in kPanProviders.where(
              (p) => !const {'quark', 'uc', 'baidu'}.contains(p.id),
            ))
              SettingsCustomRow(
                child: _CloudBindCard(
                  key: ValueKey('settings_pan_card_${provider.id}'),
                  title: provider.name,
                  statusText: _panBoundIds.contains(provider.id)
                      ? '已绑定（凭据在安全存储，整包播放时自动注入）'
                      : '未绑定 · ${provider.hint.isEmpty ? '扫码或粘贴凭据登录' : provider.hint}',
                  bound: _panBoundIds.contains(provider.id),
                  actions: [
                    FilledButton.icon(
                      key: ValueKey('settings_pan_login_${provider.id}'),
                      onPressed: () =>
                          _openBundleConfigCenter(providerId: provider.id),
                      icon: const Icon(Icons.qr_code_rounded, size: 18),
                      label: const Text('扫码登录'),
                    ),
                    OutlinedButton(
                      key: ValueKey('settings_pan_paste_${provider.id}'),
                      onPressed: () =>
                          _openBundleConfigCenter(providerId: provider.id),
                      child: Text(
                        provider.field == 'account'
                            ? '账号密码 / 粘贴登录'
                            : '粘贴 Cookie',
                      ),
                    ),
                    if (_panBoundIds.contains(provider.id))
                      OutlinedButton(
                        onPressed: () => _unbindPanProvider(provider),
                        child: const Text('解绑'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
      (
        title: '直播',
        icon: Icons.live_tv_rounded,
        child: SettingsGroupCard(
          title: '直播',
          subtitle: '猫源直播 / m3u 导入 · EPG 节目单',
          children: [
            SettingsRow(
              icon: Icons.live_tv_rounded,
              title: '直播源',
              subtitle: '猫源自带直播自动识别，也可在直播页导入 m3u/txt',
              value: '${storage.getLiveSources().length} 个自导入',
              onTap: () => _showLiveSourcesDialog(storage),
            ),
            _boolSettingRow(
              icon: Icons.event_note_rounded,
              title: 'EPG 节目单',
              subtitle: '直播频道显示当前/下一节目信息（源提供时）',
              settingKey: 'live.epg_enabled',
              defaultValue: true,
            ),
            _textSettingRow(
              icon: Icons.visibility_off_rounded,
              title: 'EPG 屏蔽分类',
              subtitle: '逗号分隔的分类名，这些分类不显示节目单',
              settingKey: 'live.epg_blocked_categories',
              hint: '如：购物,广告',
            ),
            _boolSettingRow(
              icon: Icons.refresh_rounded,
              title: '进入直播自动刷新',
              subtitle: '每次进入直播页重新拉取频道列表，失败用上次缓存',
              settingKey: 'live.auto_refresh',
              defaultValue: true,
            ),
            _boolSettingRow(
              icon: Icons.history_rounded,
              title: '记住上次分类与频道',
              subtitle: '下次进入直播回到上次看的分类和频道',
              settingKey: 'live.remember_last',
              defaultValue: true,
            ),
          ],
        ),
      ),
      (
        title: '弹幕服务',
        icon: Icons.subtitles_rounded,
        child: SettingsGroupCard(
          title: '弹幕服务',
          subtitle: '来源 · 样式 · 屏蔽词',
          children: [
            _danmakuBoolRow(
              icon: Icons.play_circle_outline_rounded,
              title: '启用弹幕',
              subtitle: '开启后点进播放直接自动出弹幕，不用手动搜索',
              read: (s) => s.enabled,
              write: (s, v) => s.copyWith(enabled: v),
            ),
            _danmakuChoiceRow<DanmakuSourceMode>(
              icon: Icons.source_rounded,
              title: '弹幕来源',
              subtitle: '猫源自带自动加载、外接弹幕源（自定义 API），或两者都试',
              read: (s) => s.sourceMode,
              write: (s, v) => s.copyWith(sourceMode: v),
              options: {
                for (final mode in DanmakuSourceMode.values) mode: mode.label,
              },
            ),
            SettingsRow(
              key: const ValueKey('settings_danmaku_api_add'),
              icon: Icons.add_link_rounded,
              title: '第三方弹幕 API',
              subtitle:
                  '点此管理多个弹幕 API：添加/编辑/删除/启停/排序，搜索时多源并发；已添加 ${initialized ? storage.danmakuSettings.customApis.length : 0} 个',
              value:
                  '${initialized ? storage.danmakuSettings.customApis.length : 0} 个',
              onTap: _showDanmakuApiManager,
            ),
            SettingsRow(
              icon: Icons.tune_rounded,
              title: '弹幕详细设置',
              subtitle: '显示 · 颜色字体 · 花样 · 屏蔽词（与外面不重复）',
              value: initialized && storage.danmakuSettings.enabled
                  ? '已开启'
                  : '已关闭',
              onTap: _showDanmakuSettings,
            ),
          ],
        ),
      ),
      if (!isWide)
        (
          title: '界面与导航',
          icon: Icons.swap_vert_rounded,
          child: SettingsGroupCard(
            title: '界面与导航',
            subtitle: '悬浮底栏 · 按住左右滑动切页',
            children: [
              SettingsSwitchRow(
                key: const ValueKey('settings_nav_auto_hide_switch'),
                icon: Icons.swap_vert_rounded,
                title: '滑动时隐藏悬浮底栏',
                subtitle: '上滑浏览时底栏滑出让出画面，停下或下滑时自动回来；关闭则常驻。按住底栏左右滑动切页不受影响',
                value: initialized && storage.navAutoHide,
                onChanged: (v) async {
                  await widget.sourceManager.setNavAutoHide(v);
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),
        ),
      (
        title: '备份与恢复',
        icon: Icons.backup_rounded,
        child: SettingsGroupCard(
          title: '备份与恢复',
          subtitle: '免费 · 历史/追剧/订阅/弹幕/设置，Cookie 可选加密',
          children: [
            SettingsRow(
              key: const ValueKey('settings_backup_export_row'),
              icon: Icons.upload_file_rounded,
              title: '导出备份',
              subtitle: '勾选类别后保存为 JSON 文件；网盘 Cookie 默认不带，开启后用备份密码加密',
              value: '导出',
              onTap: _exportBackup,
            ),
            SettingsRow(
              key: const ValueKey('settings_backup_import_row'),
              icon: Icons.download_rounded,
              title: '导入备份',
              subtitle: '选择备份文件，先预览再选合并（默认）或覆盖；含加密 Cookie 时输备份密码',
              value: '导入',
              onTap: _importBackup,
            ),
          ],
        ),
      ),
      (
        title: '关于与更新',
        icon: Icons.info_outline_rounded,
        child: SettingsGroupCard(
          title: '关于与更新',
          subtitle: '版本、更新与诊断',
          children: [
            SettingsCustomRow(child: _buildAboutAndUpdateCard()),
            SettingsRow(
              icon: Icons.bug_report_outlined,
              title: '崩溃诊断日志',
              subtitle: CrashBlackBox.instance.hadAbnormalPreviousExit
                  ? '检测到上次异常退出，可查看或扫码导出'
                  : '查看本机日志或扫码导出诊断报告',
              value: CrashBlackBox.instance.hadAbnormalPreviousExit
                  ? '上次异常退出'
                  : null,
              onTap: () async {
                await showDialog<void>(
                  context: context,
                  builder: (_) => const _CrashDiagnosticsDialog(),
                );
                if (mounted) setState(() {});
              },
            ),
          ],
        ),
      ),
    ];
    final selectedGroup = _selectedSettingsGroup.clamp(
      0,
      settingsGroups.length - 1,
    );

    if (isWide) {
      // v1.2.7 Mac/desktop: header + left group menu fixed, only
      // the right second-level content scrolls (independent area).
      return Focus(
        focusNode: _settingsRootFocus,
        canRequestFocus: false,
        skipTraversal: true,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            36,
            22 + viewPadding.top,
            36 + viewPadding.right,
            24 + viewPadding.bottom,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1180),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '影院设置',
                    style: TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '播放器 · 订阅管理 · 直播 · 弹幕服务 · 网盘 · 备份与恢复 · 关于',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (widget.sourceManager.updateService.hasUpdate &&
                      widget.sourceManager.updateService.latestRelease !=
                          null) ...[
                    _buildTopUpdateBanner(),
                    const SizedBox(height: 16),
                  ],
                  if (CupoDeviceProfile.isTvMode(context)) ...[
                    _buildTvQuickActionsCard(
                      quarkBound: quarkBound,
                      quarkAccount: _quarkAccount,
                    ),
                    const SizedBox(height: 18),
                  ],
                  Expanded(
                    child: Row(
                      key: const ValueKey('settings_master_detail'),
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 216,
                          child: SingleChildScrollView(
                            key: const ValueKey('settings_group_nav_scroll'),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < settingsGroups.length; i++)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 6),
                                    child: CupoFocusableBox(
                                      key: ValueKey('settings_group_nav_$i'),
                                      onTap: () {
                                        setState(
                                          () => _selectedSettingsGroup = i,
                                        );
                                        if (_settingsDetailScroll.hasClients) {
                                          _settingsDetailScroll.jumpTo(0);
                                        }
                                      },
                                      builder: (_, focused, hovered) =>
                                          AnimatedContainer(
                                            duration: const Duration(
                                              milliseconds: 140,
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 12,
                                            ),
                                            decoration: BoxDecoration(
                                              color: i == selectedGroup
                                                  ? CupoColors.red.withValues(
                                                      alpha: 0.20,
                                                    )
                                                  : (focused || hovered
                                                        ? Colors.white
                                                              .withValues(
                                                                alpha: 0.07,
                                                              )
                                                        : Colors.transparent),
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              border: Border.all(
                                                color: focused
                                                    ? Colors.white
                                                    : (i == selectedGroup
                                                          ? CupoColors.red
                                                                .withValues(
                                                                  alpha: 0.55,
                                                                )
                                                          : CupoColors
                                                                .hairline),
                                                width: focused ? 1.6 : 1,
                                              ),
                                            ),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  settingsGroups[i].icon,
                                                  size: 19,
                                                  color: i == selectedGroup
                                                      ? CupoColors.red
                                                      : CupoColors
                                                            .textSecondary,
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Text(
                                                    settingsGroups[i].title,
                                                    style: TextStyle(
                                                      color: i == selectedGroup
                                                          ? Colors.white
                                                          : CupoColors
                                                                .textPrimary,
                                                      fontSize: 14,
                                                      fontWeight:
                                                          i == selectedGroup
                                                          ? FontWeight.w800
                                                          : FontWeight.w500,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          child: SingleChildScrollView(
                            key: const ValueKey('settings_detail_scroll'),
                            controller: _settingsDetailScroll,
                            padding: const EdgeInsets.only(bottom: 24),
                            child: CupoFadeSlideSwitcher(
                              rise: 0,
                              child: KeyedSubtree(
                                key: ValueKey('settings_group_$selectedGroup'),
                                child: settingsGroups[selectedGroup].child,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Focus(
      focusNode: _settingsRootFocus,
      canRequestFocus: false,
      skipTraversal: true,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          isWide ? 36 : 16,
          22 + viewPadding.top,
          (isWide ? 36 : 16) + viewPadding.right,
          (isWide ? 42 : 156) + viewPadding.bottom,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: isWide ? 1180 : 920),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '影院设置',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '播放器 · 订阅管理 · 直播 · 弹幕服务 · 网盘 · 备份与恢复 · 关于',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 18),

                // Top update banner when a newer release is available so TV users
                // reach one-click update in 1 press instead of scrolling 25+ rows.
                if (widget.sourceManager.updateService.hasUpdate &&
                    widget.sourceManager.updateService.latestRelease !=
                        null) ...[
                  _buildTopUpdateBanner(),
                  const SizedBox(height: 16),
                ],

                // TV-only quick actions (first D-Pad focus landing target);
                // phones/desktops never see TV/遥控-specific entries. The
                // same functions remain reachable below in their groups.
                if (CupoDeviceProfile.isTvMode(context)) ...[
                  _buildTvQuickActionsCard(
                    quarkBound: quarkBound,
                    quarkAccount: _quarkAccount,
                  ),
                  const SizedBox(height: 18),
                ],

                if (_phoneGroupIndex == null)
                  // Phone first level: group list only — tap into the
                  // second-level page instead of one endless scroll.
                  for (var i = 0; i < settingsGroups.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: CupoFocusableBox(
                        key: ValueKey('settings_group_entry_$i'),
                        onTap: () => setState(() => _phoneGroupIndex = i),
                        builder: (_, focused, hovered) => Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 16,
                          ),
                          decoration: BoxDecoration(
                            color: CupoColors.surface,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: focused
                                  ? Colors.white
                                  : CupoColors.hairline,
                              width: focused ? 1.6 : 1,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                settingsGroups[i].icon,
                                size: 22,
                                color: CupoColors.red,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Text(
                                  settingsGroups[i].title,
                                  style: const TextStyle(
                                    color: CupoColors.textPrimary,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              const Icon(
                                Icons.chevron_right_rounded,
                                color: CupoColors.textMuted,
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                else ...[
                  Row(
                    children: [
                      IconButton(
                        key: const ValueKey('settings_group_back'),
                        icon: const Icon(Icons.arrow_back_rounded),
                        color: CupoColors.textPrimary,
                        onPressed: () =>
                            setState(() => _phoneGroupIndex = null),
                      ),
                      Text(
                        settingsGroups[_phoneGroupIndex!].title,
                        style: const TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  CupoFadeSlideSwitcher(
                    rise: 0,
                    child: KeyedSubtree(
                      key: ValueKey('settings_phone_group_$_phoneGroupIndex'),
                      child: settingsGroups[_phoneGroupIndex!].child,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// v1.3.3: settings live-source manager (was info-only dialog):
  /// list/delete self-imported sources and add m3u/txt playlists,
  /// validated by fetching channels before persisting (same path
  /// as the live page import).
  Future<void> _showLiveSourcesDialog(dynamic storage) async {
    final nameController = TextEditingController();
    final urlController = TextEditingController();
    var busy = false;
    String? error;
    await showCupoGlassDialog<void>(
      context: context,
      title: '直播源管理',
      subtitle: '猫源自带直播自动识别；也可添加 m3u/txt 播放列表',
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setLocal) {
          final manual = storage.getLiveSources() as List;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (manual.isEmpty)
                  const Text(
                    '暂无自导入直播源，在下方添加 m3u/txt 链接。',
                    style: TextStyle(color: CupoColors.textSecondary),
                  )
                else
                  for (final source in manual)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.live_tv_rounded,
                        color: CupoColors.red,
                        size: 20,
                      ),
                      title: Text('${source.name}'),
                      subtitle: Text(
                        '${source.url}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        key: ValueKey('live_source_delete_${source.url}'),
                        tooltip: '删除直播源',
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: busy
                            ? null
                            : () async {
                                await widget.sourceManager.removeLiveSource(
                                  '${source.url}',
                                );
                                if (mounted) setState(() {});
                                setLocal(() {});
                              },
                      ),
                    ),
                const SizedBox(height: 12),
                TextField(
                  controller: nameController,
                  decoration: const InputDecoration(
                    labelText: '名称（可选）',
                    hintText: '如：我的直播',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('settings_live_import_url_field'),
                  controller: urlController,
                  decoration: const InputDecoration(
                    labelText: 'm3u / txt 播放列表链接',
                    hintText: 'https://example.com/live.m3u',
                  ),
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(error!, style: const TextStyle(color: CupoColors.red)),
                ],
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => Navigator.of(dialogContext).pop(),
                      child: const Text('关闭'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('settings_live_import_confirm_btn'),
                      onPressed: busy
                          ? null
                          : () async {
                              final url = urlController.text.trim();
                              if (url.isEmpty) {
                                setLocal(() => error = '请填写 m3u/txt 链接');
                                return;
                              }
                              setLocal(() {
                                busy = true;
                                error = null;
                              });
                              try {
                                final probe = LiveSourceConfig(
                                  name: nameController.text.trim(),
                                  url: url,
                                );
                                final channels = await widget.sourceManager
                                    .fetchLiveChannels(probe);
                                if (channels.isEmpty) {
                                  setLocal(() {
                                    busy = false;
                                    error = '该链接未解析到频道，未导入。';
                                  });
                                  return;
                                }
                                await widget.sourceManager.addLiveSource(
                                  nameController.text.trim(),
                                  url,
                                );
                                if (mounted) setState(() {});
                                nameController.clear();
                                urlController.clear();
                                setLocal(() => busy = false);
                                _toast('已添加直播源（${channels.length} 个频道）');
                              } catch (e) {
                                setLocal(() {
                                  busy = false;
                                  error = '导入失败：$e';
                                });
                              }
                            },
                      child: Text(busy ? '校验中…' : '添加直播源'),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
    nameController.dispose();
    urlController.dispose();
  }

  Future<void> _showKernelInfo() async {
    // v1.2.8: real kernel selector (was info-only dialog).
    final storage = widget.sourceManager.storage;
    final options = <String, String>{
      'mpv': 'MPV（libmpv）· 格式兼容最强',
      if (Platform.isAndroid) 'exoplayer': 'ExoPlayer（Media3）· 省电流畅',
      if (Platform.isIOS || Platform.isMacOS)
        'ae':
            AeKernel.isSupported(
              isIOS: Platform.isIOS,
              isMacOS: Platform.isMacOS,
              osVersion: Platform.operatingSystemVersion,
            )
            ? 'AetherEngine（ae）· 当前系统可用，不兼容自动回退 MPV'
            : 'AetherEngine（ae）· 当前系统过旧，选后自动回退 MPV',
    };
    final picked = await showCupoChoiceDialog<String>(
      context: context,
      title: '播放内核',
      subtitle: Platform.isAndroid
          ? '切换后下次播放生效，失败自动回退 MPV'
          : '切换后下次播放生效，不支持时自动回退 MPV',
      options: options,
      current: options.containsKey(storage.playerKernel)
          ? storage.playerKernel
          : 'mpv',
    );
    if (picked == null || !mounted) return;
    await storage.setPlayerKernel(picked);
    if (mounted) {
      setState(() {});
      _toast('播放内核已切换为 ${options[picked]}');
    }
  }

  Future<DanmakuApiSource?> _editDanmakuApi(DanmakuApiSource? existing) async {
    final nameController = TextEditingController(text: existing?.name ?? '');
    final urlController = TextEditingController(text: existing?.url ?? '');
    InputDecoration deco(String label, [String? hint]) => InputDecoration(
      labelText: label,
      hintText: hint,
      labelStyle: const TextStyle(color: CupoColors.textSecondary),
      hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 12.5),
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.05),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: CupoColors.hairline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: CupoColors.hairline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: CupoColors.red),
      ),
    );
    final result = await showCupoGlassDialog<DanmakuApiSource>(
      context: context,
      title: existing == null ? '添加弹幕 API' : '编辑弹幕 API',
      subtitle: '支持 {title} {episode} {episodeName} {id} 占位',
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: nameController,
            style: const TextStyle(color: CupoColors.textPrimary),
            decoration: deco('名称（可选）'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: urlController,
            style: const TextStyle(color: CupoColors.textPrimary),
            decoration: deco(
              'API 地址',
              'https://…?title={title}&episode={episode}',
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: CupoColors.red),
                onPressed: () {
                  final url = urlController.text.trim();
                  if (url.isEmpty) return;
                  Navigator.of(context).pop(
                    DanmakuApiSource(
                      name: nameController.text.trim(),
                      url: url,
                      enabled: existing?.enabled ?? true,
                    ),
                  );
                },
                child: const Text('保存'),
              ),
            ],
          ),
        ],
      ),
    );
    nameController.dispose();
    urlController.dispose();
    return result;
  }

  /// Danmaku API manager (v1.3.1): clear entry listing every API
  /// with add / edit / delete / enable / reorder in one glass dialog.
  Future<void> _showDanmakuApiManager() async {
    final storage = widget.sourceManager.storage;
    await showCupoGlassDialog<void>(
      context: context,
      title: '第三方弹幕 API',
      subtitle: '可添加多个，搜索时多源并发，顺序即优先级',
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final apis = storage.danmakuSettings.customApis;
          Future<void> save(List<DanmakuApiSource> list) async {
            await storage.setDanmakuSettings(
              storage.danmakuSettings.copyWith(customApis: list),
            );
            if (mounted) setState(() {});
            if (ctx.mounted) setLocal(() {});
          }

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (apis.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 18),
                          child: Text(
                            '还没有添加弹幕 API，点下方按钮添加第一个',
                            style: TextStyle(
                              color: CupoColors.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      for (var i = 0; i < apis.length; i++)
                        Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.04),
                            borderRadius: BorderRadius.circular(13),
                            border: Border.all(color: CupoColors.hairline),
                          ),
                          child: Row(
                            children: [
                              Switch(
                                value: apis[i].enabled,
                                onChanged: (v) {
                                  final list = [...apis];
                                  list[i] = list[i].copyWith(enabled: v);
                                  save(list);
                                },
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      apis[i].displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: CupoColors.textPrimary,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      apis[i].url,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: CupoColors.textSecondary,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.arrow_upward, size: 16),
                                tooltip: '上移',
                                onPressed: i == 0
                                    ? null
                                    : () {
                                        final list = [...apis];
                                        list.insert(i - 1, list.removeAt(i));
                                        save(list);
                                      },
                              ),
                              IconButton(
                                icon: const Icon(
                                  Icons.arrow_downward,
                                  size: 16,
                                ),
                                tooltip: '下移',
                                onPressed: i == apis.length - 1
                                    ? null
                                    : () {
                                        final list = [...apis];
                                        list.insert(i + 1, list.removeAt(i));
                                        save(list);
                                      },
                              ),
                              IconButton(
                                icon: const Icon(Icons.edit_outlined, size: 16),
                                tooltip: '编辑',
                                onPressed: () async {
                                  final edited = await _editDanmakuApi(apis[i]);
                                  if (edited == null) return;
                                  final list = [...apis];
                                  list[i] = edited;
                                  await save(list);
                                },
                              ),
                              IconButton(
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 16,
                                ),
                                tooltip: '删除',
                                onPressed: () => save([...apis]..removeAt(i)),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 6),
              FilledButton.icon(
                key: const ValueKey('danmaku_api_add_button'),
                style: FilledButton.styleFrom(backgroundColor: CupoColors.red),
                onPressed: () async {
                  final added = await _editDanmakuApi(null);
                  if (added == null) return;
                  await save([...apis, added]);
                },
                icon: const Icon(Icons.add, size: 18),
                label: const Text('添加弹幕 API'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showDanmakuSettings() async {
    final storage = widget.sourceManager.storage;
    var settings = storage.danmakuSettings;
    final blockedController = TextEditingController(
      text: settings.blockedWords.join('，'),
    );
    final roleController = TextEditingController(text: settings.fancyRoleName);
    final customColorController = TextEditingController(
      text:
          '#${(settings.customColorArgb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}',
    );
    const colorSwatches = <int>[
      0xFFFFCC00,
      0xFFFF6B9D,
      0xFFFF5252,
      0xFF69F0AE,
      0xFF40C4FF,
      0xFFB388FF,
      0xFFFFAB40,
      0xFFFFFFFF,
    ];
    await showCupoGlassDialog<void>(
      context: context,
      title: '弹幕详细设置',
      subtitle: '显示 · 颜色字体 · 花样 · 屏蔽词',
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          Future<void> save(DanmakuSettings next) async {
            settings = next;
            await storage.setDanmakuSettings(next);
            if (mounted) setState(() {});
            setLocal(() {});
          }

          Widget sectionTitle(String text) => Padding(
            padding: const EdgeInsets.only(top: 18, bottom: 6),
            child: Row(
              children: [
                Container(
                  width: 4,
                  height: 15,
                  decoration: BoxDecoration(
                    color: CupoColors.red,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  text,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontWeight: FontWeight.w800,
                    fontSize: 14,
                  ),
                ),
              ],
            ),
          );

          Widget switchRow(
            String title,
            String subtitle,
            bool value,
            ValueChanged<bool> onChanged,
          ) => SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(title),
            subtitle: Text(subtitle),
            value: value,
            onChanged: onChanged,
          );

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      switchRow(
                        '启用弹幕',
                        '总开关，关闭后不加载也不显示',
                        settings.enabled,
                        (v) => save(settings.copyWith(enabled: v)),
                      ),
                      sectionTitle('显示'),
                      _DanmakuSlider(
                        label: '显示行数',
                        value: settings.maxLines.toDouble(),
                        min: 0,
                        max: 20,
                        divisions: 20,
                        display: settings.maxLines == 0
                            ? '自动'
                            : '${settings.maxLines} 行',
                        onChanged: (v) => setLocal(
                          () =>
                              settings = settings.copyWith(maxLines: v.round()),
                        ),
                        onChangeEnd: (v) =>
                            save(settings.copyWith(maxLines: v.round())),
                      ),
                      _DanmakuSlider(
                        label: '顶部边距',
                        value: settings.topMargin,
                        min: 0,
                        max: 240,
                        display: '${settings.topMargin.round()}',
                        onChanged: (v) => setLocal(
                          () => settings = settings.copyWith(topMargin: v),
                        ),
                        onChangeEnd: (v) =>
                            save(settings.copyWith(topMargin: v)),
                      ),
                      _DanmakuSlider(
                        label: '透明度',
                        value: settings.opacity,
                        min: 0.1,
                        max: 1,
                        display: '${(settings.opacity * 100).round()}%',
                        onChanged: (v) => setLocal(
                          () => settings = settings.copyWith(opacity: v),
                        ),
                        onChangeEnd: (v) => save(settings.copyWith(opacity: v)),
                      ),
                      _DanmakuSlider(
                        label: '字号',
                        value: settings.fontSize,
                        min: 12,
                        max: 36,
                        display: settings.fontSize.round().toString(),
                        onChanged: (v) => setLocal(
                          () => settings = settings.copyWith(fontSize: v),
                        ),
                        onChangeEnd: (v) =>
                            save(settings.copyWith(fontSize: v)),
                      ),
                      _DanmakuSlider(
                        label: '速度',
                        value: settings.speed,
                        min: 0.5,
                        max: 2.5,
                        display: '${settings.speed.toStringAsFixed(1)}x',
                        onChanged: (v) => setLocal(
                          () => settings = settings.copyWith(speed: v),
                        ),
                        onChangeEnd: (v) => save(settings.copyWith(speed: v)),
                      ),
                      _DanmakuSlider(
                        label: '同屏上限',
                        value: settings.maxOnScreen.toDouble(),
                        min: 0,
                        max: 200,
                        divisions: 40,
                        display: '${settings.maxOnScreen}',
                        onChanged: (v) => setLocal(
                          () => settings = settings.copyWith(
                            maxOnScreen: v.round(),
                          ),
                        ),
                        onChangeEnd: (v) =>
                            save(settings.copyWith(maxOnScreen: v.round())),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final area in DanmakuArea.values)
                            ChoiceChip(
                              label: Text(area.label),
                              selected: settings.area == area,
                              onSelected: (_) =>
                                  save(settings.copyWith(area: area)),
                            ),
                        ],
                      ),
                      sectionTitle('颜色与字体'),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final mode in DanmakuColorMode.values)
                            ChoiceChip(
                              label: Text(mode.label),
                              selected: settings.colorMode == mode,
                              onSelected: (_) =>
                                  save(settings.copyWith(colorMode: mode)),
                            ),
                        ],
                      ),
                      if (settings.colorMode == DanmakuColorMode.custom) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          children: [
                            for (final argb in colorSwatches)
                              InkWell(
                                onTap: () {
                                  customColorController.text =
                                      '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
                                  save(
                                    settings.copyWith(customColorArgb: argb),
                                  );
                                },
                                child: Container(
                                  width: 30,
                                  height: 30,
                                  decoration: BoxDecoration(
                                    color: Color(argb),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: settings.customColorArgb == argb
                                          ? CupoColors.red
                                          : Colors.black26,
                                      width: settings.customColorArgb == argb
                                          ? 2.5
                                          : 1,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        TextField(
                          controller: customColorController,
                          decoration: const InputDecoration(
                            labelText: '自定义颜色（#RRGGBB）',
                            hintText: '#FFCC00',
                          ),
                          onSubmitted: (v) {
                            final parsed = DanmakuParser.parseColorValue(v);
                            if (parsed != null) {
                              save(settings.copyWith(customColorArgb: parsed));
                            }
                          },
                        ),
                      ],
                      sectionTitle('花样弹幕'),
                      _DanmakuSlider(
                        label: '触发概率',
                        value: settings.fancyProbability,
                        min: 0,
                        max: 1,
                        display:
                            '${(settings.fancyProbability * 100).round()}%',
                        onChanged: (v) => setLocal(
                          () =>
                              settings = settings.copyWith(fancyProbability: v),
                        ),
                        onChangeEnd: (v) =>
                            save(settings.copyWith(fancyProbability: v)),
                      ),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final style in DanmakuFancyStyle.values)
                            ChoiceChip(
                              label: Text(style.label),
                              selected: settings.fancyStyle == style,
                              onSelected: (_) =>
                                  save(settings.copyWith(fancyStyle: style)),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: roleController,
                        decoration: const InputDecoration(
                          labelText: '角色名（可选）',
                          hintText: '例如：阿甘，花样弹幕前加【阿甘】',
                        ),
                        onSubmitted: (v) =>
                            save(settings.copyWith(fancyRoleName: v.trim())),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          children: [
                            TextButton(
                              onPressed: () {
                                roleController.text = '';
                                save(settings.resetFancy());
                              },
                              child: const Text('花样恢复默认'),
                            ),
                            TextButton(
                              onPressed: () => save(
                                settings.copyWith(
                                  fancyRoleName: roleController.text.trim(),
                                ),
                              ),
                              child: const Text('保存角色名'),
                            ),
                          ],
                        ),
                      ),
                      sectionTitle('屏蔽词'),
                      TextField(
                        controller: blockedController,
                        decoration: const InputDecoration(
                          labelText: '屏蔽词（逗号分隔）',
                          hintText: '例如：剧透，广告',
                        ),
                        onSubmitted: (v) => save(
                          settings.copyWith(
                            blockedWords: DanmakuSettings.parseBlockedWords(v),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: () => save(
                            settings.copyWith(
                              blockedWords: DanmakuSettings.parseBlockedWords(
                                blockedController.text,
                              ),
                            ),
                          ),
                          child: const Text('保存屏蔽词'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () async {
                      blockedController.text = '';
                      roleController.text = '';
                      await save(DanmakuSettings.defaults);
                    },
                    child: const Text('全部恢复默认'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('完成'),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
    blockedController.dispose();
    roleController.dispose();
    customColorController.dispose();
  }

  Future<void> _handleCheckUpdate() async {
    final updateService = widget.sourceManager.updateService;
    if (updateService.isBusy) return;
    await updateService.checkForUpdate(silent: false);
    if (!mounted) return;
    if (updateService.statusMessage.isNotEmpty) {
      _toast(updateService.statusMessage);
    }
  }

  Future<void> _handleInstallOrOpenUpdate() async {
    final updateService = widget.sourceManager.updateService;
    if (updateService.isBusy) return;
    if (!kIsWeb && Platform.isAndroid) {
      final outcome = await updateService.downloadAndInstallAndroidUpdate();
      if (!mounted) return;
      _toast(outcome.message);
      return;
    }

    final url =
        updateService.latestRelease?.releaseUrl ??
        UpdateService.releasesPageUrl;
    final opened = await updateService.openReleasePage(url);
    if (!mounted) return;
    if (opened) {
      _toast('已在浏览器打开最新版下载页');
    } else {
      await Clipboard.setData(ClipboardData(text: url));
      _toast('已复制更新链接：$url');
    }
  }

  Widget _downloadLabel(UpdateService updater, bool isAndroid) =>
      ValueListenableBuilder<double>(
        valueListenable: updater.progress,
        builder: (_, _, _) =>
            Text(_installUpdateButtonLabel(updater, isAndroid)),
      );

  Widget _downloadStatus(
    UpdateService updater, {
    required bool banner,
  }) => ValueListenableBuilder<double>(
    valueListenable: updater.progress,
    builder: (_, progress, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LinearProgressIndicator(
          value: updater.status == UpdateActionStatus.verifying
              ? null
              : progress.clamp(0.0, 1.0),
          color: CupoColors.red,
          backgroundColor: Colors.white.withValues(alpha: banner ? 0.14 : 0.12),
        ),
        SizedBox(height: banner ? 5 : 6),
        Text(
          updater.status == UpdateActionStatus.verifying
              ? '正在校验安装包 SHA-256 完整性...'
              : '下载进度 ${(progress * 100).round()}%'
                    '${updater.totalBytes > 0 ? ' (${(updater.downloadedBytes / (1024 * 1024)).toStringAsFixed(1)} / ${(updater.totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB)' : ''}',
          style: TextStyle(
            color: banner ? CupoColors.textPrimary : CupoColors.textMuted,
            fontSize: 11.5,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    ),
  );

  String _installUpdateButtonLabel(UpdateService updater, bool isAndroid) {
    if (updater.status == UpdateActionStatus.downloading) {
      return '下载中 ${(updater.downloadProgress * 100).round()}%';
    }
    if (updater.status == UpdateActionStatus.verifying) {
      return '正在校验...';
    }
    if (updater.status == UpdateActionStatus.permissionRequired) {
      return '已授权，立即安装';
    }
    return isAndroid ? '立即更新' : '前往下载新版';
  }

  Widget _buildTopUpdateBanner() {
    final updater = widget.sourceManager.updateService;
    final latest = updater.latestRelease!;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final showProgress =
        updater.status == UpdateActionStatus.downloading ||
        updater.status == UpdateActionStatus.verifying;

    return Container(
      key: const ValueKey('settings_top_update_banner'),
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [CupoColors.red.withValues(alpha: 0.24), CupoColors.surface],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: CupoColors.red.withValues(alpha: 0.65),
          width: 1.4,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.system_update_rounded,
                color: CupoColors.red,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '发现新版本 v${latest.version}（当前 v${updater.currentVersion}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (updater.activeChannelLabel.isNotEmpty) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    updater.activeChannelLabel,
                    style: const TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 11,
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (latest.notes.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              latest.notes,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ],
          if (showProgress) ...[
            const SizedBox(height: 10),
            _downloadStatus(updater, banner: true),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              // Keep onPressed non-null while busy so TV D-Pad focus never
              // drops and jumps away from the download progress bar!
              FilledButton.icon(
                key: const ValueKey('settings_top_install_update_btn'),
                onPressed: _handleInstallOrOpenUpdate,
                icon: showProgress
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        isAndroid
                            ? Icons.download_for_offline_rounded
                            : Icons.open_in_new_rounded,
                        size: 17,
                      ),
                label: _downloadLabel(updater, isAndroid),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAboutAndUpdateCard() {
    final updater = widget.sourceManager.updateService;
    final latest = updater.latestRelease;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final showProgress =
        updater.status == UpdateActionStatus.downloading ||
        updater.status == UpdateActionStatus.verifying;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const OnlyBrandMark(logoSize: 36, fontSize: 19),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Only影视 v${updater.currentVersion} · 猫源播放器',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          key: const ValueKey('settings_about_update_card'),
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: CupoColors.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: updater.hasUpdate
                  ? CupoColors.red.withValues(alpha: 0.55)
                  : CupoColors.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    updater.hasUpdate
                        ? Icons.system_update_rounded
                        : Icons.verified_outlined,
                    size: 18,
                    color: updater.hasUpdate
                        ? CupoColors.red
                        : CupoColors.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '关于与更新',
                    style: TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (updater.hasUpdate && latest != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: CupoColors.red,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '新版 v${latest.version}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  const Spacer(),
                  if (updater.activeChannelLabel.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        updater.activeChannelLabel,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 11,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                '0 内置源，站源由用户自行导入',
                style: TextStyle(
                  color: CupoColors.textMuted,
                  fontSize: 12,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                updater.statusMessage.isNotEmpty
                    ? updater.statusMessage
                    : '当前版本 v${updater.currentVersion} · 支持国内多镜像加速检测与 SHA-256 校验更新',
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                  height: 1.45,
                ),
              ),
              if (updater.hasUpdate &&
                  latest != null &&
                  latest.notes.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: CupoColors.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Text(
                    latest.notes,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: CupoColors.textMuted,
                      fontSize: 12,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
              if (showProgress) ...[
                const SizedBox(height: 10),
                _downloadStatus(updater, banner: false),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  // Keep onPressed non-null while busy (guarded inside handler)
                  // so TV D-Pad focus stays locked on the button and never jumps
                  // back to the top of SettingsPage while checking/downloading.
                  OutlinedButton.icon(
                    key: const ValueKey('settings_check_update_btn'),
                    onPressed: _handleCheckUpdate,
                    icon: updater.status == UpdateActionStatus.checking
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: CupoColors.red,
                            ),
                          )
                        : const Icon(Icons.refresh_rounded, size: 17),
                    label: Text(
                      updater.status == UpdateActionStatus.checking
                          ? '正在检查...'
                          : '检查更新',
                    ),
                  ),
                  if (updater.hasUpdate)
                    FilledButton.icon(
                      key: const ValueKey('settings_install_update_btn'),
                      onPressed: _handleInstallOrOpenUpdate,
                      icon: showProgress
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              isAndroid
                                  ? Icons.download_for_offline_rounded
                                  : Icons.open_in_new_rounded,
                              size: 17,
                            ),
                      label: _downloadLabel(updater, isAndroid),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTvQuickActionsCard({
    required bool quarkBound,
    required CloudAccountInfo? quarkAccount,
  }) {
    final quarkSubtitle = quarkBound
        ? (quarkAccount != null
              ? '已绑定：${quarkAccount.nickname} · 按确定重新扫码'
              : '已绑定夸克网盘 · 按确定刷新或重新扫码')
        : '手机夸克扫码 · 免填 Cookie 秒开 4K 无损原画';

    return SettingsGroupCard(
      title: 'TV / 快捷操作',
      subtitle: '遥控器首屏直达',
      children: [
        SettingsCustomRow(
          child: LayoutBuilder(
            builder: (_, constraints) {
              final sideBySide = constraints.maxWidth >= 520;
              final leftCard = _TvQuickActionTile(
                key: const ValueKey('settings_quick_quark_qr'),
                icon: quarkBound
                    ? Icons.verified_rounded
                    : Icons.qr_code_scanner_rounded,
                accentColor: quarkBound ? CupoColors.success : CupoColors.red,
                badgeText: quarkBound ? '已绑定' : '4K 推荐',
                title: '夸克扫码登录（4K 原盘）',
                subtitle: quarkSubtitle,
                onTap: _showQuarkQrLoginDialog,
              );
              final rightCard = _TvQuickActionTile(
                key: const ValueKey('settings_quick_lan_push'),
                icon: Icons.qr_code_2_rounded,
                accentColor: CupoColors.gold,
                badgeText: 'TV 导源',
                title: '手机扫码推送订阅',
                subtitle: '手机浏览器扫码 · 推送订阅、Cookie 或 TMDB',
                onTap: _showLanPushQrDialog,
              );
              final configCard = _TvQuickActionTile(
                key: const ValueKey('settings_quick_bundle_config'),
                icon: Icons.settings_input_component_rounded,
                accentColor: const Color(0xFF38BDF8),
                badgeText: '猫源整包',
                title: '源配置中心',
                subtitle: '整包自带配置页 · 夸克/UC/115/阿里扫码登录入库',
                onTap: _openBundleConfigCenter,
              );

              if (sideBySide) {
                return Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: leftCard),
                        const SizedBox(width: 14),
                        Expanded(child: rightCard),
                      ],
                    ),
                    const SizedBox(height: 14),
                    configCard,
                  ],
                );
              }
              return Column(
                children: [
                  leftCard,
                  const SizedBox(height: 12),
                  rightCard,
                  const SizedBox(height: 12),
                  configCard,
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _TvQuickActionTile extends StatelessWidget {
  const _TvQuickActionTile({
    super.key,
    required this.icon,
    required this.accentColor,
    required this.badgeText,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color accentColor;
  final String badgeText;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: onTap,
      builder: (_, focused, hovered) => AnimatedScale(
        scale: focused ? 1.02 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                accentColor.withValues(alpha: focused ? 0.26 : 0.14),
                CupoColors.surfaceElevated,
              ],
            ),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: focused
                  ? Colors.white
                  : accentColor.withValues(alpha: hovered ? 0.72 : 0.45),
              width: focused ? 2.2 : 1.2,
            ),
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.2),
                      blurRadius: 14,
                    ),
                  ]
                : const [],
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: accentColor.withValues(alpha: 0.45),
                  ),
                ),
                child: Icon(icon, color: accentColor, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: accentColor.withValues(alpha: 0.22),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: accentColor.withValues(alpha: 0.55),
                            ),
                          ),
                          child: Text(
                            badgeText,
                            style: TextStyle(
                              color: accentColor,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CloudBindCard extends StatelessWidget {
  const _CloudBindCard({
    super.key,
    required this.title,
    required this.statusText,
    required this.bound,
    required this.actions,
  });

  final String title;
  final String statusText;
  final bool bound;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    // v1.4.7 pan settings new UI: each provider is its own obsidian-red
    // frosted-glass card (not a plain row in one big grey card), with a
    // red icon tile and a status pill. Same layout portrait/landscape;
    // actions wrap so narrow screens never overflow.
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          key: const ValueKey('pan_settings_glass_card'),
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                CupoColors.red.withValues(alpha: bound ? 0.16 : 0.10),
                const Color(0xFF121218).withValues(alpha: 0.92),
              ],
            ),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: bound
                  ? CupoColors.success.withValues(alpha: 0.55)
                  : CupoColors.red.withValues(alpha: 0.38),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: CupoColors.red.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: CupoColors.red.withValues(alpha: 0.42),
                      ),
                    ),
                    child: Icon(
                      bound ? Icons.check_circle_rounded : Icons.cloud_outlined,
                      color: bound ? CupoColors.success : CupoColors.red,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: (bound ? CupoColors.success : CupoColors.red)
                          .withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: (bound ? CupoColors.success : CupoColors.red)
                            .withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      bound ? '已绑定' : '未绑定',
                      style: TextStyle(
                        color: bound
                            ? CupoColors.success
                            : CupoColors.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                statusText,
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(spacing: 10, runSpacing: 8, children: actions),
            ],
          ),
        ),
      ),
    );
  }
}

class _CrashDiagnosticsDialog extends StatefulWidget {
  const _CrashDiagnosticsDialog();

  @override
  State<_CrashDiagnosticsDialog> createState() =>
      _CrashDiagnosticsDialogState();
}

class _CrashDiagnosticsDialogState extends State<_CrashDiagnosticsDialog> {
  final box = CrashBlackBox.instance;
  CrashDiagnosticsSnapshot? snapshot;
  String status = '正在读取本机日志…';
  late final server = LanPushServer(
    onPush: (_) async => const LanPushResult(ok: false, message: '只读'),
    crashReportProvider: () async => snapshot?.formatMarkdownReport() ?? '',
  );

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool clear = false}) async {
    var message = clear ? '已清空应用日志，系统退出记录由 Android 管理' : '同一局域网扫码导出 · 关闭后链接失效';
    try {
      if (clear) {
        setState(() {
          snapshot = null;
          status = '正在清空…';
        });
        await box.clearAllLogs();
      } else {
        final data = await box.collectDiagnostics();
        if (!mounted) return;
        setState(() {
          snapshot = data;
          status = '正在启动局域网导出…';
        });
        await server.start();
        if (!mounted) {
          await server.stop();
          return;
        }
      }
    } on IOException catch (e) {
      debugPrint('[Crash] diagnostics: ${e.runtimeType}');
      message = clear ? '部分日志未能清空' : '局域网不可用，可复制摘要';
    }
    final data = clear ? await box.collectDiagnostics() : snapshot;
    if (mounted) {
      setState(() {
        snapshot = data;
        status = message;
      });
    }
  }

  @override
  void dispose() {
    unawaited(server.stop());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final url = server.crashUrl;
    final summary = snapshot?.summary;
    return CupoAlertDialog(
      backgroundColor: CupoColors.canvas,
      title: const Text('崩溃诊断日志'),
      scrollable: true,
      content: SizedBox(
        width: 620,
        child: Wrap(
          spacing: 16,
          runSpacing: 10,
          children: [
            if (url != null)
              QrImageView(data: url, size: 174, backgroundColor: Colors.white),
            if (summary != null)
              SizedBox(
                width: 380,
                child: Text(summary, style: const TextStyle(fontSize: 13)),
              ),
            Text(status, style: const TextStyle(fontSize: 14)),
            if (url != null)
              Text(
                url,
                style: const TextStyle(
                  fontSize: 12,
                  color: CupoColors.textSecondary,
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (summary != null)
          CupoFocusPill(
            label: '复制摘要',
            selected: false,
            onSelect: () async {
              await Clipboard.setData(ClipboardData(text: summary));
              if (mounted) setState(() => status = '摘要已复制');
            },
          ),
        if (summary != null)
          CupoFocusPill(
            label: '清空日志',
            selected: false,
            onSelect: () => _load(clear: true),
          ),
        CupoFocusPill(
          label: '关闭',
          selected: false,
          autofocus: true,
          onSelect: () => Navigator.pop(context),
        ),
      ],
    );
  }
}

/// Real Quark official QR code login modal with 2-second automatic polling.
class _QuarkQrLoginDialog extends StatefulWidget {
  const _QuarkQrLoginDialog({required this.quarkEngine});

  final QuarkDriveEngine quarkEngine;

  @override
  State<_QuarkQrLoginDialog> createState() => _QuarkQrLoginDialogState();
}

class _QuarkQrLoginDialogState extends State<_QuarkQrLoginDialog> {
  QuarkQrSession? _session;
  String _statusText = '正在生成夸克官方登录二维码...';
  bool _loading = true;
  bool _expired = false;
  bool _isPolling = false;
  bool _completed = false;
  int _sessionSeq = 0;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _initQrSession();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _initQrSession() async {
    _pollTimer?.cancel();
    final seq = ++_sessionSeq;
    setState(() {
      _loading = true;
      _expired = false;
      _completed = false;
      _isPolling = false;
      _statusText = '正在生成夸克官方登录二维码...';
    });

    try {
      final session = await widget.quarkEngine.createQrLoginSession();
      if (!mounted || _completed || seq != _sessionSeq) return;
      setState(() {
        _session = session;
        _loading = false;
        _statusText = '请使用手机夸克 App 扫描下方二维码';
      });
      _pollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _pollStatus(),
      );
    } catch (e) {
      if (!mounted || _completed || seq != _sessionSeq) return;
      setState(() {
        _loading = false;
        _expired = true;
        _statusText = '生成二维码失败：$e';
      });
    }
  }

  Future<void> _pollStatus() async {
    final session = _session;
    if (_isPolling || _completed || session == null || !mounted) return;
    _isPolling = true;
    final seq = _sessionSeq;
    try {
      final res = await widget.quarkEngine.pollQrLogin(session.token);
      if (!mounted || _completed || seq != _sessionSeq) return;

      switch (res.status) {
        case QuarkQrStatus.pending:
          setState(() => _statusText = '请使用手机夸克 App 扫描下方二维码');
        case QuarkQrStatus.scanned:
          setState(() => _statusText = '已扫码，请在手机上点击「确认登录」');
        case QuarkQrStatus.confirmed:
          _completed = true;
          _pollTimer?.cancel();
          Navigator.of(context).pop(res.cookie);
        case QuarkQrStatus.expired:
          _pollTimer?.cancel();
          setState(() {
            _expired = true;
            _statusText = '二维码已过期，请点击刷新重新生成';
          });
        case QuarkQrStatus.error:
          setState(() => _statusText = res.message);
      }
    } finally {
      _isPolling = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return CupoAlertDialog(
      title: const Text('夸克网盘官方扫码登录'),
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 224,
              height: 224,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: CupoColors.red, width: 2),
              ),
              alignment: Alignment.center,
              child: _loading
                  ? const CircularProgressIndicator(color: CupoColors.red)
                  : (_session != null
                        ? QrImageView(
                            data: _session!.qrUrl,
                            version: QrVersions.auto,
                            size: 200,
                            backgroundColor: Colors.white,
                          )
                        : const Icon(
                            Icons.error_outline_rounded,
                            color: CupoColors.red,
                            size: 48,
                          )),
            ),
            const SizedBox(height: 14),
            Text(
              _statusText,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 13.5,
              ),
            ),
            if (_expired) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _initQrSession,
                icon: const Icon(Icons.refresh_rounded, size: 17),
                label: const Text('刷新二维码'),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

/// Zero-AppKey official Baidu Passport QR login modal with 2s polling & TV D-Pad close.
class _BaiduQrLoginDialog extends StatefulWidget {
  const _BaiduQrLoginDialog({required this.baiduEngine});

  final BaiduDriveEngine baiduEngine;

  @override
  State<_BaiduQrLoginDialog> createState() => _BaiduQrLoginDialogState();
}

class _BaiduQrLoginDialogState extends State<_BaiduQrLoginDialog> {
  BaiduQrSession? _session;
  String _statusText = '正在生成百度网盘官方登录二维码...';
  bool _loading = true;
  bool _expired = false;
  bool _isPolling = false;
  bool _completed = false;
  int _sessionSeq = 0;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _initQrSession();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _initQrSession() async {
    _pollTimer?.cancel();
    final seq = ++_sessionSeq;
    setState(() {
      _loading = true;
      _expired = false;
      _completed = false;
      _isPolling = false;
      _statusText = '正在生成百度网盘官方登录二维码...';
    });

    try {
      final session = await widget.baiduEngine.createQrLoginSession();
      if (!mounted || _completed || seq != _sessionSeq) return;
      setState(() {
        _session = session;
        _loading = false;
        _statusText = '请使用手机百度 / 百度网盘 App 扫描下方二维码';
      });
      _pollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _pollStatus(),
      );
    } catch (e) {
      if (!mounted || _completed || seq != _sessionSeq) return;
      setState(() {
        _loading = false;
        _expired = true;
        _statusText = '生成二维码失败：$e';
      });
    }
  }

  Future<void> _pollStatus() async {
    final session = _session;
    if (_isPolling || _completed || session == null || !mounted) return;
    _isPolling = true;
    final seq = _sessionSeq;
    try {
      final res = await widget.baiduEngine.pollQrLogin(session);
      if (!mounted || _completed || seq != _sessionSeq) return;

      switch (res.status) {
        case BaiduQrStatus.pending:
          setState(() => _statusText = '请使用手机百度 / 百度网盘 App 扫描下方二维码');
        case BaiduQrStatus.scanned:
          setState(() => _statusText = '已扫码，请在手机端点击「确认登录」');
        case BaiduQrStatus.confirmed:
          _completed = true;
          _pollTimer?.cancel();
          Navigator.of(context).pop(res.cookie);
        case BaiduQrStatus.expired:
          _pollTimer?.cancel();
          setState(() {
            _expired = true;
            _statusText = '二维码已过期，请点击刷新重新生成';
          });
        case BaiduQrStatus.error:
          setState(() => _statusText = res.message);
      }
    } finally {
      _isPolling = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.browserBack): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.goBack): () =>
            Navigator.of(context).pop(),
      },
      child: CupoAlertDialog(
        title: const Text('百度网盘官方扫码登录（零 AppKey）'),
        content: SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 224,
                height: 224,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: CupoColors.red, width: 2),
                ),
                alignment: Alignment.center,
                child: _loading
                    ? const CircularProgressIndicator(color: CupoColors.red)
                    : (_session != null
                          ? Image.network(
                              _session!.qrImageUrl,
                              width: 200,
                              height: 200,
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) => const Icon(
                                Icons.qr_code_2_rounded,
                                color: CupoColors.red,
                                size: 64,
                              ),
                            )
                          : const Icon(
                              Icons.error_outline_rounded,
                              color: CupoColors.red,
                              size: 48,
                            )),
              ),
              const SizedBox(height: 14),
              Text(
                _statusText,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 13.5,
                ),
              ),
              if (_expired) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _initQrSession,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('刷新二维码'),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

class _PasteCookieDialog extends StatefulWidget {
  const _PasteCookieDialog({required this.title, required this.initialCookie});

  final String title;
  final String initialCookie;

  @override
  State<_PasteCookieDialog> createState() => _PasteCookieDialogState();
}

class _PasteCookieDialogState extends State<_PasteCookieDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialCookie);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CupoAlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        child: TextField(
          controller: _ctrl,
          maxLines: 5,
          decoration: const InputDecoration(hintText: '粘贴完整的网页端 Cookie 字符串...'),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          child: const Text('校验并保存'),
        ),
      ],
    );
  }
}

/// Standalone StatefulWidget modal for pasting full subscription JSON text
/// (e.g. `cupo_x_sources.json` or Base64 TVBox config) with self-managed controller.
class _DanmakuSlider extends StatelessWidget {
  const _DanmakuSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.display,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String display;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(width: 64, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ),
        SizedBox(width: 44, child: Text(display, textAlign: TextAlign.end)),
      ],
    );
  }
}

/// Independent imported-sites page （站源管理）: search, enable/disable,
/// rename, drag reorder and delete. Every edit goes through
/// SourceManager's persisted override layer, so it survives restart
/// and subscription refresh, and drives the aggregate-search site
/// set/order. Config-center / info / live pseudo-sites are labelled
/// and never set as current or toggled.
class _SiteListPage extends StatefulWidget {
  const _SiteListPage({
    required this.sourceManager,
    required this.onOpenConfigCenter,
  });

  final SourceManager sourceManager;
  final VoidCallback onOpenConfigCenter;

  @override
  State<_SiteListPage> createState() => _SiteListPageState();
}

class _SiteListPageState extends State<_SiteListPage> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _restoring = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    showCupoSnackBar(context, message);
  }

  Future<void> _renameSite(SiteConfig site) async {
    final manager = widget.sourceManager;
    final original = manager.originalSiteName(site);
    final controller = TextEditingController(text: site.name);
    final action = await showDialog<String>(
      context: context,
      builder: (context) => CupoAlertDialog(
        title: const Text('改名'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('settings_site_rename_field'),
              controller: controller,
              autofocus: true,
              maxLength: 60,
              decoration: const InputDecoration(labelText: '站源名称'),
              onSubmitted: (_) => Navigator.of(context).pop('save'),
            ),
            if (original != null)
              Text(
                '订阅原名：$original',
                style: const TextStyle(
                  color: CupoColors.textMuted,
                  fontSize: 12,
                ),
              ),
          ],
        ),
        actions: [
          if (original != null)
            TextButton(
              onPressed: () => Navigator.of(context).pop('restore'),
              child: const Text('恢复原名'),
            ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop('save'),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final name = controller.text;
    controller.dispose();
    if (action == 'restore') {
      if (await manager.restoreSiteName(site.key)) {
        _toast('已恢复原名「${original ?? ''}」');
      }
    } else if (action == 'save') {
      if (name.trim().isEmpty) {
        _toast('名称不能为空');
      } else if (await manager.renameSite(site.key, name)) {
        _toast('已改名为「${name.trim()}」，刷新订阅后保留');
      } else if (name.trim() != site.name) {
        _toast('该名称不可用（不能与配置中心/资讯站等系统站重名）');
      }
    }
  }

  Future<void> _deleteSite(SiteConfig site) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => CupoAlertDialog(
        title: const Text('删除站源'),
        content: Text(
          '确定删除「${site.name}」？\n刷新订阅也不会自动恢复；'
          '误删可在本页「恢复已删除站源」找回。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.sourceManager.removeSite(site.key);
      _toast('已删除「${site.name}」');
    }
  }

  Future<void> _restoreDeleted() async {
    if (_restoring) return;
    setState(() => _restoring = true);
    try {
      final cleared = await widget.sourceManager.restoreDeletedSites();
      if (cleared == 0) return;
      // Tombstones lifted; a refresh brings the sites back into the
      // list. Without a subscription URL there is nothing to refresh
      // from — they return on the next import of that subscription.
      final result = await widget.sourceManager.refreshSubscription();
      _toast(
        result != null && result.usable
            ? '已恢复 $cleared 个已删除站源'
            : '已解除 $cleared 个站源的删除标记，下次导入/刷新订阅时恢复',
      );
    } catch (e) {
      _toast('恢复失败：${HttpClient.redactCredentialsInText('$e')}');
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  Future<void> _moveSite(List<SiteConfig> all, int index, int delta) async {
    final target = index + delta;
    if (target < 0 || target >= all.length) return;
    final next = List<SiteConfig>.from(all);
    final site = next.removeAt(index);
    next.insert(target, site);
    await widget.sourceManager.reorderSites(next);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: CupoColors.canvas,
      appBar: AppBar(
        backgroundColor: CupoColors.canvas,
        title: const Text('已导入站源'),
      ),
      body: ListenableBuilder(
        listenable: widget.sourceManager,
        builder: (context, _) {
          final manager = widget.sourceManager;
          final activeKey = manager.activeSite?.key ?? '';
          // Manager list is already in user order; no pinning, so the
          // displayed sequence is exactly the drag/search sequence.
          final all = manager.sites;
          final q = _query.trim().toLowerCase();
          final searching = q.isNotEmpty;
          final sites = !searching
              ? all
              : all
                    .where(
                      (s) =>
                          s.name.toLowerCase().contains(q) ||
                          s.key.toLowerCase().contains(q),
                    )
                    .toList();
          final enabledCount = all.where((s) => s.enabled).length;
          final viewPadding = MediaQuery.paddingOf(context);
          final listPadding = EdgeInsets.fromLTRB(
            16,
            8,
            16 + viewPadding.right,
            24 + viewPadding.bottom,
          );
          return Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16 + viewPadding.right, 8),
                child: CupoTvTextField(
                  key: const ValueKey('settings_site_search_field'),
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: '搜索站源（共 ${all.length} 个）',
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      color: CupoColors.textSecondary,
                    ),
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16 + viewPadding.right, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        searching
                            ? '搜索中不可拖拽排序，清空搜索后可拖动左侧把手排序'
                            : '已启用 $enabledCount/${all.length} · '
                                  '拖动把手排序，顺序影响聚合搜索；停用站源不参与搜索',
                        style: const TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    if (manager.deletedSiteCount > 0)
                      TextButton.icon(
                        key: const ValueKey('settings_site_restore_deleted'),
                        onPressed: _restoring ? null : _restoreDeleted,
                        icon: const Icon(Icons.restore_rounded, size: 16),
                        label: Text('恢复已删除（${manager.deletedSiteCount}）'),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: sites.isEmpty
                    ? const Center(
                        child: Text(
                          '没有匹配的站源',
                          style: TextStyle(color: CupoColors.textSecondary),
                        ),
                      )
                    : searching
                    ? ListView.separated(
                        padding: listPadding,
                        itemCount: sites.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (_, idx) => _buildSiteTile(
                          sites[idx],
                          activeKey,
                          all: all,
                          index: all.indexOf(sites[idx]),
                          draggable: false,
                        ),
                      )
                    : ReorderableListView.builder(
                        padding: listPadding,
                        itemCount: sites.length,
                        buildDefaultDragHandles: false,
                        onReorderItem: (oldIndex, newIndex) async {
                          final next = List<SiteConfig>.from(all);
                          final site = next.removeAt(oldIndex);
                          next.insert(newIndex, site);
                          await manager.reorderSites(next);
                        },
                        itemBuilder: (_, idx) => Padding(
                          key: ValueKey('settings_site_tile_${sites[idx].key}'),
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _buildSiteTile(
                            sites[idx],
                            activeKey,
                            all: all,
                            index: idx,
                            draggable: true,
                          ),
                        ),
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSiteTile(
    SiteConfig site,
    String activeKey, {
    required List<SiteConfig> all,
    required int index,
    required bool draggable,
  }) {
    final manager = widget.sourceManager;
    final isCurrent = site.key == activeKey;
    final kindLabel = site.isConfigCenterSite
        ? '配置中心'
        : site.isLiveSite
        ? '直播源'
        : !site.isContentSite
        ? '资讯站'
        : null;
    final dimmed = !site.enabled;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: isCurrent
            ? CupoColors.red.withValues(alpha: 0.12)
            : CupoColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isCurrent ? CupoColors.red : CupoColors.hairline,
        ),
      ),
      child: Row(
        children: [
          if (draggable)
            ReorderableDragStartListener(
              index: index,
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                child: Icon(
                  Icons.drag_handle_rounded,
                  size: 20,
                  color: CupoColors.textMuted,
                ),
              ),
            )
          else
            const SizedBox(width: 28),
          Icon(
            site.isConfigCenterSite
                ? Icons.settings_input_component_rounded
                : site.isLiveSite
                ? Icons.live_tv_rounded
                : SourceManager.isPanPrioritySite(site)
                ? Icons.cloud_done_rounded
                : Icons.code_rounded,
            size: 18,
            color: dimmed
                ? CupoColors.textMuted
                : SourceManager.isPanPrioritySite(site)
                ? CupoColors.gold
                : const Color(0xFF38BDF8),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  site.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: dimmed
                        ? CupoColors.textMuted
                        : CupoColors.textPrimary,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  kindLabel ?? (dimmed ? '已停用' : '片源站'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textMuted,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          if (site.isConfigCenterSite)
            TextButton(
              onPressed: widget.onOpenConfigCenter,
              child: const Text('打开配置中心'),
            )
          else if (isCurrent)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: CupoColors.red,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                '当前',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            )
          else if (site.isContentSite && site.enabled)
            IconButton(
              tooltip: '设为当前',
              visualDensity: VisualDensity.compact,
              onPressed: () => manager.setActiveSite(site.key),
              icon: const Icon(Icons.radio_button_unchecked_rounded, size: 20),
            ),
          if (site.isContentSite)
            Transform.scale(
              scale: 0.75,
              child: Switch(
                key: ValueKey('settings_site_enabled_${site.key}'),
                value: site.enabled,
                onChanged: (v) async {
                  await manager.setSiteEnabled(site.key, v);
                  _toast(
                    v
                        ? '已启用「${site.name}」，参与聚合搜索'
                        : '已停用「${site.name}」，不参与聚合搜索',
                  );
                },
              ),
            ),
          PopupMenuButton<String>(
            key: ValueKey('settings_site_menu_${site.key}'),
            icon: const Icon(
              Icons.more_vert_rounded,
              size: 18,
              color: CupoColors.textMuted,
            ),
            tooltip: '站源操作',
            onSelected: (action) async {
              switch (action) {
                case 'rename':
                  await _renameSite(site);
                case 'up':
                  await _moveSite(all, index, -1);
                case 'down':
                  await _moveSite(all, index, 1);
                case 'delete':
                  await _deleteSite(site);
              }
            },
            itemBuilder: (_) => [
              if (site.isContentSite)
                const PopupMenuItem(value: 'rename', child: Text('改名')),
              if (!draggable || index > 0)
                const PopupMenuItem(value: 'up', child: Text('上移')),
              if (!draggable || index < all.length - 1)
                const PopupMenuItem(value: 'down', child: Text('下移')),
              const PopupMenuItem(value: 'delete', child: Text('删除站源')),
            ],
          ),
        ],
      ),
    );
  }
}
