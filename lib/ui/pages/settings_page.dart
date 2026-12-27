import 'dart:async';
import 'dart:io' show IOException, Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/cloud/baidu_drive.dart';
import '../../core/cloud/quark_drive.dart';
import '../../core/models/site_config.dart';
import '../../core/player/danmaku.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/sources/catpaw_bundle_host.dart';
import '../../core/sources/lan_push_server.dart';
import '../../core/sources/source_manager.dart';
import '../../core/sources/subscription_loader.dart';
import '../../core/update/update_service.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/http_client.dart';
import '../../host/bundle_host_graft.dart';
import '../../host/bundle_web_page.dart';
import '../theme/cupo_theme.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/settings_rows.dart';
import '../widgets/multi_repo_switcher_dialog.dart';
import '../widgets/tv_focusable.dart';

/// Complete Cinema Settings Page:
/// 1. CatVod subscription import, custom site creation, site management.
/// 2. Quark Drive official QR login (`qr_flutter` + 2s auto-polling), manual
///    Cookie binding, UC Drive Cookie binding, and `/CupO-X_Temp` cleanup.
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
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final TextEditingController _subUrlController = TextEditingController();
  final TextEditingController _tmdbController = TextEditingController();
  final FocusNode _settingsRootFocus = FocusNode(debugLabel: 'SettingsRoot');

  String _persistedSubscriptionUrl = '';
  int _selectedSettingsGroup = 0;

  /// Phone second-level menu: null = group list, else open group.
  int? _phoneGroupIndex;
  bool _isImporting = false;
  bool _isRefreshingRepo = false;
  CloudAccountInfo? _quarkAccount;
  CloudAccountInfo? _ucAccount;
  CloudAccountInfo? _baiduAccount;
  bool _checkingQuark = false;
  bool _checkingUc = false;
  bool _checkingBaidu = false;
  int _metaCacheCount = 0;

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

  Future<void> _loadAsyncStatuses() async {
    final storage = widget.sourceManager.storage;
    final count = await widget.sourceManager.mediaMetaService
        .getDiskCacheCount();
    if (!mounted) return;
    setState(() => _metaCacheCount = count);

    if (storage.quarkCookie.trim().isNotEmpty) {
      if (!mounted) return;
      setState(() => _checkingQuark = true);
      final info = await widget.sourceManager.panResolver.quark.verifyCookie(
        storage.quarkCookie,
      );
      if (!mounted) return;
      setState(() {
        _quarkAccount = info;
        _checkingQuark = false;
      });
    }

    if (storage.ucCookie.trim().isNotEmpty) {
      if (!mounted) return;
      setState(() => _checkingUc = true);
      final info = await widget.sourceManager.panResolver.uc.verifyCookie(
        storage.ucCookie,
      );
      if (!mounted) return;
      setState(() {
        _ucAccount = info;
        _checkingUc = false;
      });
    }

    if (storage.baiduCookie.trim().isNotEmpty) {
      if (!mounted) return;
      setState(() => _checkingBaidu = true);
      final info = await widget.sourceManager.panResolver.baidu.verifyCookie(
        storage.baiduCookie,
      );
      if (!mounted) return;
      setState(() {
        _baiduAccount = info;
        _checkingBaidu = false;
      });
    }
  }

  // ---------------------------------------------------------------------------
  // Subscription & Site Management Actions
  // ---------------------------------------------------------------------------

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
      final res = await widget.sourceManager.importSubscription(url);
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

  Future<void> _showAddSiteDialog() async {
    final result = await showDialog<({String name, String url, SiteType type})>(
      context: context,
      builder: (_) => const _AddSiteDialog(),
    );
    if (!mounted || result == null) return;

    final rawUrl = result.url.trim();
    final isBundleCandidate =
        CatPawBundleHost.isJsMd5Url(rawUrl) ||
        ((result.type == SiteType.catvodJs ||
                SubscriptionLoader.isJsPath(rawUrl)) &&
            CatPawBundleHost.isLikelyBundleEntryFilename(rawUrl));

    if (isBundleCandidate) {
      setState(() => _isImporting = true);
      try {
        final imported = await widget.sourceManager.importSubscription(rawUrl);
        if (!mounted) return;
        _syncSubscriptionUrlField(widget.sourceManager.storage.subscriptionUrl);
        _toast('已自动解析聚合猫源，导入 ${imported.sites.length} 个站源');
      } catch (e) {
        if (mounted) {
          _toast('添加猫源失败：${HttpClient.redactCredentialsInText('$e')}');
        }
      } finally {
        if (mounted) setState(() => _isImporting = false);
      }
      return;
    }

    final effectiveType = SubscriptionLoader.isJsPath(rawUrl)
        ? SiteType.catvodJs
        : result.type;
    final site = widget.sourceManager.subscriptionLoader.buildCustomSite(
      name: result.name.isNotEmpty
          ? result.name
          : HttpClient.stripUserInfoForDisplay(rawUrl),
      apiUrl: rawUrl,
      type: effectiveType,
    );
    await widget.sourceManager.addCustomSite(site);
    await widget.sourceManager.setActiveSite(site.key);
    if (mounted) {
      _toast('已添加站源「${site.name}」');
    }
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
          unawaited(_loadAsyncStatuses());
        }
        setState(() {});
        _toast('扫码推送成功：${HttpClient.redactCredentialsInText(result.message)}');
      },
    );
  }

  Future<void> _openMultiRepoSwitcher() async {
    final msg = await showMultiRepoSwitcherDialog(
      context,
      sourceManager: widget.sourceManager,
    );
    if (!mounted) return;
    if (msg != null && msg.isNotEmpty) {
      _toast(msg);
    }
  }

  Future<void> _refreshMultiRepoSubscription() async {
    if (_isRefreshingRepo || _isImporting) return;
    setState(() => _isRefreshingRepo = true);
    try {
      final res = await widget.sourceManager.refreshSubscription();
      if (!mounted) return;
      if (res == null) {
        _toast('当前未保存外层多仓地址，无法远程刷新');
      } else if (res.isAndroidJarOnly) {
        _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
      } else if (!res.usable) {
        _toast('刷新失败，保留原站源。${res.warnings.firstOrNull ?? ''}');
      } else {
        final label = res.multiRepo?.displayLabel ?? '';
        final prefix = label.isNotEmpty ? '多仓「$label」已刷新，' : '订阅已刷新，';
        _toast('$prefix${res.loadSummary}');
      }
    } catch (e) {
      if (mounted) {
        _toast('刷新多仓失败：${HttpClient.redactCredentialsInText('$e')}');
      }
    } finally {
      if (mounted) setState(() => _isRefreshingRepo = false);
    }
  }

  Future<void> _showPasteJsonImportDialog() async {
    final rawJson = await showDialog<String>(
      context: context,
      builder: (_) => const _PasteJsonImportDialog(),
    );
    if (!mounted || rawJson == null || rawJson.trim().isEmpty) return;

    setState(() => _isImporting = true);
    try {
      final res = await widget.sourceManager.importSubscriptionText(
        rawJson.trim(),
      );
      if (!mounted) return;
      _syncSubscriptionUrlField(widget.sourceManager.storage.subscriptionUrl);
      final multi = res.multiRepo;
      if (res.sites.isEmpty) {
        if (multi != null && multi.isMultiRepo) {
          final hint = res.isAndroidJarOnly
              ? SubscriptionLoader.kAndroidJarOnlyMessage
              : '默认线路暂不可用，请点击「切换线路 / 仓库」选择其他线路';
          _toast('已保存多仓列表，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint');
        } else if (res.isAndroidJarOnly) {
          _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
        } else {
          _toast('导入失败：JSON 中未识别到有效猫源站');
        }
        return;
      }
      if (multi != null && multi.isMultiRepo) {
        _toast(
          '已导入多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}',
        );
      } else {
        _toast(res.loadSummary);
      }
    } catch (e) {
      if (mounted) {
        _toast('JSON 导入失败：${HttpClient.redactCredentialsInText('$e')}');
      }
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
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
        count > 0 ? '已清理 /CupO-X_Temp 内 $count 个临时转存文件' : '/CupO-X_Temp 目录已为空',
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
      _toast(count > 0 ? '已清理 /CupO_Temp 内 $count 个临时目录' : '/CupO_Temp 目录已为空');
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
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  bool _openingConfigCenter = false;

  /// Source config center: the running bundle's own web page
  /// (pan QR login / site toggles). The port is taken fresh from the
  /// host on every open — never cached, it changes across restarts.
  /// Desktop multi-bundle installs pick which bundle to configure;
  /// Android only ever has one.
  Future<void> _openBundleConfigCenter() async {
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
        builder: (ctx) => AlertDialog(
          title: const Text('选择要配置的猫源整包'),
          content: SizedBox(
            width: 420,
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
        builder: (_) => const AlertDialog(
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
              url.startsWith('${BundleHostGraft.configCenterFallbackScheme}://')
              ? BundleConfigCenterPage(
                  graft: graft,
                  port: port,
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
    }
  }

  // --- UZN-style generic preference rows (persisted + instant) ---
  Widget _boolSettingRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String settingKey,
    bool defaultValue = false,
  }) {
    final storage = widget.sourceManager.storage;
    return SettingsSwitchRow(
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

  Widget _choiceSettingRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required String settingKey,
    required Map<String, String> options,
    required String defaultValue,
  }) {
    final storage = widget.sourceManager.storage;
    final current = storage.stringSetting(
      settingKey,
      defaultValue: defaultValue,
    );
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: options[current] ?? current,
      onTap: () async {
        final picked = await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(title),
            children: [
              for (final e in options.entries)
                SimpleDialogOption(
                  onPressed: () => Navigator.of(context).pop(e.key),
                  child: Row(
                    children: [
                      Icon(
                        e.key == current
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_unchecked_rounded,
                        size: 18,
                        color: CupoColors.red,
                      ),
                      const SizedBox(width: 10),
                      Text(e.value),
                    ],
                  ),
                ),
            ],
          ),
        );
        if (picked != null) {
          await storage.setStringSetting(settingKey, picked);
          if (mounted) setState(() {});
        }
      },
    );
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
        final saved = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: TextField(
              controller: controller,
              decoration: InputDecoration(hintText: hint),
              autofocus: true,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('保存'),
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
    // first: 播放器与弹幕 / 站源与订阅 / 网盘 / 界面与导航（仅手机）/ 关于与更新.
    // Wide screens render Master-Detail (group list left, selected group
    // right); phones render the same groups in the same order stacked.
    final settingsGroups = <({String title, IconData icon, Widget child})>[
      (
        title: '播放器与弹幕',
        icon: Icons.play_circle_outline_rounded,
        child: SettingsGroupCard(
          title: '播放器与弹幕',
          subtitle: '刮削 · 内核解码 · 弹幕',
          children: [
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

            SettingsRow(
              key: const ValueKey('settings_playback_kernel_row'),
              icon: Icons.memory_rounded,
              title: '播放内核',
              subtitle: Platform.isIOS || Platform.isMacOS
                  ? '当前 MPV；AetherEngine（ae）为 iOS/Mac 可选内核，接入评估中'
                  : '当前 MPV；AetherEngine（ae）仅支持苹果平台，本平台维持 MPV',
              value: 'MPV',
              onTap: _showKernelInfo,
            ),
            SettingsSwitchRow(
              icon: Icons.speed_rounded,
              title: '启用 GPU 硬件解码 (VideoToolbox / D3D11 / MediaCodec)',
              value: initialized ? storage.hardwareDecode : true,
              onChanged: (v) async {
                await storage.setHardwareDecode(v);
                if (mounted) setState(() {});
              },
            ),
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
            _choiceSettingRow(
              icon: Icons.aspect_ratio_rounded,
              title: '画面填充 / 调整比例',
              subtitle: '视频画面适配方式，播放页也可临时切换',
              settingKey: 'player.aspect_fill',
              options: const {
                'fit': '适应屏幕',
                'fill': '填充裁剪',
                'stretch': '拉伸铺满',
                'original': '原始比例',
              },
              defaultValue: 'fit',
            ),
            _boolSettingRow(
              icon: Icons.screen_rotation_rounded,
              title: '优先横屏播放',
              subtitle: '进入播放页自动横屏，退出恢复',
              settingKey: 'player.prefer_landscape',
              defaultValue: true,
            ),
            _choiceSettingRow(
              icon: Icons.subtitles_rounded,
              title: '字幕大小',
              subtitle: '外挂/内封字幕字号档位',
              settingKey: 'player.subtitle_size',
              options: const {
                'small': '小',
                'medium': '中',
                'large': '大',
                'xlarge': '特大',
              },
              defaultValue: 'medium',
            ),
            _choiceSettingRow(
              icon: Icons.opacity_rounded,
              title: '字幕透明度',
              subtitle: '字幕文字不透明度',
              settingKey: 'player.subtitle_opacity',
              options: const {'100': '100%', '85': '85%', '70': '70%'},
              defaultValue: '100',
            ),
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
            _choiceSettingRow(
              icon: Icons.speed_rounded,
              title: '长按倍速',
              subtitle: '长按画面临时加速的倍率',
              settingKey: 'player.long_press_speed',
              options: const {'1.5': '1.5x', '2': '2x', '3': '3x'},
              defaultValue: '2',
            ),
            _boolSettingRow(
              icon: Icons.pause_circle_outline_rounded,
              title: '切后台自动暂停',
              subtitle: '切到后台或锁屏时暂停，回来手动继续',
              settingKey: 'player.background_pause',
              defaultValue: true,
            ),
            _boolSettingRow(
              icon: Icons.history_rounded,
              title: '续播弹窗提示',
              subtitle: '有历史进度时弹窗确认从上次位置继续',
              settingKey: 'player.resume_prompt',
              defaultValue: false,
            ),
            _boolSettingRow(
              icon: Icons.skip_next_rounded,
              title: '预加载下一集',
              subtitle: '接近播完时提前缓冲下一集，减少切集等待',
              settingKey: 'player.preload_next',
              defaultValue: true,
            ),
            _choiceSettingRow(
              icon: Icons.timelapse_rounded,
              title: '预加载触发进度',
              subtitle: '播放进度达到该比例时开始预加载下一集',
              settingKey: 'player.preload_trigger',
              options: const {'70': '70%', '80': '80%', '90': '90%'},
              defaultValue: '80',
            ),
            _choiceSettingRow(
              icon: Icons.storage_rounded,
              title: '缓冲上限',
              subtitle: '播放器前向缓冲时长上限，越大越抗抖动越占内存',
              settingKey: 'player.buffer_limit',
              options: const {
                '30': '30 秒',
                '60': '60 秒',
                '120': '120 秒',
                '300': '300 秒',
              },
              defaultValue: '60',
            ),
            _boolSettingRow(
              icon: Icons.wifi_rounded,
              title: '仅 Wi-Fi 预加载',
              subtitle: '移动网络下不预加载下一集，省流量',
              settingKey: 'player.preload_wifi_only',
              defaultValue: true,
            ),
            _boolSettingRow(
              icon: Icons.info_outline_rounded,
              title: '播放信息显示',
              subtitle: '播放页显示网速、码率、帧率与格式徽章',
              settingKey: 'player.show_info',
              defaultValue: true,
            ),
            SettingsRow(
              key: const ValueKey('settings_danmaku_row'),
              icon: Icons.subtitles_rounded,
              title: '弹幕设置',
              subtitle: '自动加载猫源弹幕；也可填自定义弹幕 API',
              value: initialized && storage.danmakuSettings.enabled
                  ? '已开启'
                  : '已关闭',
              onTap: _showDanmakuSettings,
            ),
          ],
        ),
      ),
      (
        title: '订阅管理',
        icon: Icons.rss_feed_rounded,
        child: SettingsGroupCard(
          title: '订阅管理',
          subtitle: '仅猫源 · 单站 JS / Node 整包 / 多仓',
          children: [
            SettingsRow(
              icon: Icons.verified_rounded,
              title: '订阅激活状态',
              subtitle: sites.isEmpty
                  ? '尚未导入订阅，0 内置源'
                  : '已激活 ${sites.length} 个站源，当前 ${widget.sourceManager.activeSite?.name ?? '豆瓣发现'}',
              value: sites.isEmpty ? '未激活' : '已激活',
              onTap: _openMultiRepoSwitcher,
            ),
            SettingsRow(
              icon: Icons.update_rounded,
              title: '订阅更新时间',
              subtitle: '上次成功导入/刷新订阅的时间',
              value: storage.stringSetting('subscription.updated_at').isEmpty
                  ? '未记录'
                  : storage.stringSetting('subscription.updated_at'),
              onTap: _refreshMultiRepoSubscription,
            ),
            _choiceSettingRow(
              icon: Icons.schedule_rounded,
              title: '启动更新检测时机',
              subtitle: '订阅与弹幕源在启动时后台检测，下次启动生效，不阻塞启动',
              settingKey: 'subscription.update_timing',
              options: const {
                'background': '后台检测（推荐）',
                'priority': '优先检测',
                'manual': '仅手动',
              },
              defaultValue: 'background',
            ),
            SettingsCustomRow(
              child: Row(
                children: [
                  Expanded(
                    child: CupoTvTextField(
                      controller: _subUrlController,
                      decoration: const InputDecoration(
                        hintText:
                            '输入订阅 URL（支持 index.js.md5 / .js / JSON / user:pass@）',
                        prefixIcon: Icon(
                          Icons.link_rounded,
                          color: CupoColors.textSecondary,
                        ),
                      ),
                      onSubmitted: (_) => _importSubscription(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    onPressed: _isImporting ? null : _importSubscription,
                    icon: _isImporting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.download_rounded, size: 18),
                    label: const Text('一键导入'),
                  ),
                ],
              ),
            ),
            SettingsRow(
              icon: Icons.qr_code_2_rounded,
              title: '手机扫码推送订阅',
              subtitle: '手机浏览器扫码推送订阅、Cookie 或 TMDB',
              accent: CupoColors.gold,
              onTap: _showLanPushQrDialog,
            ),
            SettingsRow(
              icon: Icons.data_object_rounded,
              title: '粘贴 JSON 导入',
              subtitle: '粘贴多仓 / 订阅 JSON 文本直接导入',
              onTap: _showPasteJsonImportDialog,
            ),
            SettingsRow(
              icon: Icons.add_rounded,
              title: '手动添加站源',
              subtitle: '按名称与地址添加单个猫源站',
              onTap: _showAddSiteDialog,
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
            if (widget.sourceManager.isMultiRepo &&
                widget.sourceManager.multiRepoConfig != null)
              SettingsCustomRow(
                child: _buildMultiRepoBanner(
                  widget.sourceManager.multiRepoConfig!,
                ),
              ),
            SettingsRow(
              key: const ValueKey('settings_site_list_btn'),
              icon: Icons.list_alt_rounded,
              title: '已导入站源',
              subtitle: sites.isEmpty
                  ? '尚未导入站源'
                  : '当前：${widget.sourceManager.activeSite?.name ?? '豆瓣发现'} · 点开搜索/切换/删除',
              value: '${sites.length} 个',
              onTap: sites.isEmpty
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
          subtitle: '夸克 / UC / 百度 · 原画转存',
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
                      child: const Text('清理 /CupO-X_Temp'),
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
                  OutlinedButton.icon(
                    onPressed: () => _showPasteCookieDialog(isQuark: false),
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('手动粘贴 Cookie'),
                  ),
                  if (initialized && storage.ucCookie.isNotEmpty)
                    OutlinedButton(
                      onPressed: () => _clearCloudTemp(isQuark: false),
                      child: const Text('清理 /CupO-X_Temp'),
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
                      child: const Text('清理 /CupO_Temp'),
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
            _choiceSettingRow(
              icon: Icons.source_rounded,
              title: '弹幕来源',
              subtitle: '猫源自带自动加载、自定义 API，或两者都试',
              settingKey: 'danmaku.source',
              options: const {
                'auto': '自动（猫源优先）',
                'cat': '仅猫源自带',
                'custom': '仅自定义 API',
              },
              defaultValue: 'auto',
            ),
            SettingsRow(
              icon: Icons.tune_rounded,
              title: '弹幕详细设置',
              subtitle: '开关、自定义 API、透明度、字号、速度、显示区域、同屏上限、屏蔽词',
              value: initialized && storage.danmakuSettings.enabled
                  ? '已开启'
                  : '已关闭',
              onTap: _showDanmakuSettings,
            ),
            _boolSettingRow(
              icon: Icons.vertical_align_top_rounded,
              title: '顶部弹幕',
              subtitle: '显示固定在画面顶部的弹幕',
              settingKey: 'danmaku.show_top',
              defaultValue: true,
            ),
            _boolSettingRow(
              icon: Icons.vertical_align_bottom_rounded,
              title: '底部弹幕',
              subtitle: '显示固定在画面底部的弹幕',
              settingKey: 'danmaku.show_bottom',
              defaultValue: true,
            ),
            _boolSettingRow(
              icon: Icons.palette_rounded,
              title: '彩色弹幕',
              subtitle: '关闭后所有弹幕统一白色',
              settingKey: 'danmaku.colorful',
              defaultValue: true,
            ),
            _choiceSettingRow(
              icon: Icons.format_line_spacing_rounded,
              title: '弹幕行间距',
              subtitle: '轨道之间的垂直间距',
              settingKey: 'danmaku.line_spacing',
              options: const {'compact': '紧凑', 'normal': '标准', 'loose': '宽松'},
              defaultValue: 'normal',
            ),
            _choiceSettingRow(
              icon: Icons.border_color_rounded,
              title: '弹幕描边',
              subtitle: '文字描边强度，亮画面下更易读',
              settingKey: 'danmaku.stroke',
              options: const {'none': '无', 'light': '轻', 'strong': '强'},
              defaultValue: 'light',
            ),
            _choiceSettingRow(
              icon: Icons.format_bold_rounded,
              title: '弹幕字体粗细',
              subtitle: '弹幕文字字重',
              settingKey: 'danmaku.font_weight',
              options: const {'normal': '常规', 'bold': '粗体'},
              defaultValue: 'normal',
            ),
            _choiceSettingRow(
              icon: Icons.timer_rounded,
              title: '弹幕延迟',
              subtitle: '弹幕与画面对不齐时整体提前/延后',
              settingKey: 'danmaku.delay_seconds',
              options: const {
                '-5': '提前 5 秒',
                '-2': '提前 2 秒',
                '0': '不延迟',
                '2': '延后 2 秒',
                '5': '延后 5 秒',
              },
              defaultValue: '0',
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

    return Focus(
      focusNode: _settingsRootFocus,
      canRequestFocus: false,
      skipTraversal: true,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          isWide ? 36 : 16,
          22 + viewPadding.top,
          (isWide ? 36 : 16) + viewPadding.right,
          (isWide ? 42 : 124) + viewPadding.bottom,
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
                  '播放器 · 订阅管理 · 直播 · 弹幕服务 · 网盘 · 关于',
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

                if (isWide)
                  Row(
                    key: const ValueKey('settings_master_detail'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 216,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < settingsGroups.length; i++)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: CupoFocusableBox(
                                  key: ValueKey('settings_group_nav_$i'),
                                  onTap: () => setState(
                                    () => _selectedSettingsGroup = i,
                                  ),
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
                                                    ? Colors.white.withValues(
                                                        alpha: 0.07,
                                                      )
                                                    : Colors.transparent),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: focused
                                                ? Colors.white
                                                : (i == selectedGroup
                                                      ? CupoColors.red
                                                            .withValues(
                                                              alpha: 0.55,
                                                            )
                                                      : CupoColors.hairline),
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
                                                  : CupoColors.textSecondary,
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Text(
                                                settingsGroups[i].title,
                                                style: TextStyle(
                                                  color: i == selectedGroup
                                                      ? Colors.white
                                                      : CupoColors.textPrimary,
                                                  fontSize: 14,
                                                  fontWeight: i == selectedGroup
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
                      const SizedBox(width: 24),
                      Expanded(child: settingsGroups[selectedGroup].child),
                    ],
                  )
                else if (_phoneGroupIndex == null)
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
                  settingsGroups[_phoneGroupIndex!].child,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showLiveSourcesDialog(dynamic storage) async {
    final sources = storage.getLiveSources() as List;
    await showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('直播源'),
        content: Text(
          sources.isEmpty
              ? '暂无自导入直播源。猫源自带直播会自动识别；也可在直播页导入 m3u/txt。'
              : '已导入 ${sources.length} 个直播源，可在直播页切换与删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _showKernelInfo() async {
    final apple = Platform.isIOS || Platform.isMacOS;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('播放内核'),
        content: Text(
          apple
              ? '当前使用 MPV（libmpv）内核。\n\n'
                    'AetherEngine（ae）是苹果平台 Swift 引擎（FFmpeg 解封装 + VideoToolbox 硬解 + AVPlayer 呈现，支持杜比视界/全景声/HDR），要求 iOS 17.4 / macOS 14.4 以上。接入需要抬高最低系统版本并做原生通道桥接，已列入下一版评估；确认后再在设置里提供 MPV / AetherEngine 切换。'
              : '当前使用 MPV（libmpv）内核。\n\n'
                    'AetherEngine（ae）是苹果平台专属引擎（iOS/Mac），安卓 / Windows / TV 不支持，本平台继续使用 MPV。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _showDanmakuSettings() async {
    final storage = widget.sourceManager.storage;
    var settings = storage.danmakuSettings;
    final apiController = TextEditingController(text: settings.customApiUrl);
    final blockedController = TextEditingController(
      text: settings.blockedWords.join('，'),
    );
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          Future<void> save(DanmakuSettings next) async {
            settings = next;
            await storage.setDanmakuSettings(next);
            if (mounted) setState(() {});
            setLocal(() {});
          }

          return AlertDialog(
            title: const Text('弹幕设置'),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用弹幕'),
                      subtitle: const Text('自动加载猫源包自带弹幕'),
                      value: settings.enabled,
                      onChanged: (v) => save(settings.copyWith(enabled: v)),
                    ),
                    TextField(
                      controller: apiController,
                      decoration: const InputDecoration(
                        labelText: '自定义弹幕 API（可选）',
                        hintText: 'https://…?title={title}&episode={episode}',
                        helperText:
                            '支持 {title} {episode} {episodeName} {id} 占位；留空只用猫源弹幕',
                      ),
                      onSubmitted: (v) =>
                          save(settings.copyWith(customApiUrl: v.trim())),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () => save(
                          settings.copyWith(
                            customApiUrl: apiController.text.trim(),
                          ),
                        ),
                        child: const Text('保存 API 地址'),
                      ),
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
                      onChangeEnd: (v) => save(settings.copyWith(fontSize: v)),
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
                    const SizedBox(height: 12),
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
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );
    apiController.dispose();
    blockedController.dispose();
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

  Widget _buildMultiRepoBanner(MultiRepoConfig multiRepo) {
    final countSummary = multiRepo.hasStoreHouses
        ? (multiRepo.routes.isNotEmpty
              ? '${multiRepo.storeHouses.length} 个仓库 · ${multiRepo.routes.length} 条线路'
              : '共 ${multiRepo.storeHouses.length} 个仓库')
        : '共 ${multiRepo.routes.length} 条线路';
    final maskedRoot = multiRepo.rootUrl.trim().isNotEmpty
        ? HttpClient.maskUserInfoForDisplay(multiRepo.rootUrl)
        : '';

    return Container(
      key: const ValueKey('settings_multi_repo_card'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            CupoColors.gold.withValues(alpha: 0.14),
            CupoColors.surfaceElevated,
          ],
        ),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: CupoColors.gold.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.layers_rounded,
                size: 19,
                color: CupoColors.gold,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '当前多仓线路：${multiRepo.displayLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 2.5,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.gold.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Text(
                  countSummary,
                  style: const TextStyle(
                    color: CupoColors.gold,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (maskedRoot.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              '多仓主地址：$maskedRoot',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textMuted,
                fontSize: 11.5,
              ),
            ),
          ],
          const SizedBox(height: 11),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              CupoTvActionButton(
                key: const ValueKey('settings_switch_repo_btn'),
                variant: CupoTvActionButtonVariant.primary,
                icon: Icons.swap_horiz_rounded,
                label: '切换线路 / 仓库',
                ensureVisibleOnFocus: true,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 9,
                ),
                onPressed: _openMultiRepoSwitcher,
              ),
              if (multiRepo.rootUrl.trim().isNotEmpty)
                CupoTvActionButton(
                  key: const ValueKey('settings_refresh_repo_btn'),
                  variant: CupoTvActionButtonVariant.secondary,
                  icon: Icons.refresh_rounded,
                  label: _isRefreshingRepo ? '正在刷新...' : '刷新订阅',
                  ensureVisibleOnFocus: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 9,
                  ),
                  onPressed: _isRefreshingRepo
                      ? null
                      : _refreshMultiRepoSubscription,
                ),
            ],
          ),
        ],
      ),
    );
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
                '基于 CupO-X (MIT) 二次开发 · 0 内置源，站源由用户自行导入',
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              bound ? Icons.check_circle_rounded : Icons.cloud_outlined,
              color: bound ? CupoColors.success : CupoColors.textSecondary,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              bound ? '已绑定' : '未绑定',
              style: TextStyle(
                color: bound ? CupoColors.success : CupoColors.textMuted,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          statusText,
          style: const TextStyle(
            color: CupoColors.textSecondary,
            fontSize: 12.5,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(spacing: 10, runSpacing: 8, children: actions),
      ],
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
    return AlertDialog(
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
    return AlertDialog(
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
                borderRadius: BorderRadius.circular(16),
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
      child: AlertDialog(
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
                  borderRadius: BorderRadius.circular(16),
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

bool _isValidHttpUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

class _AddSiteDialog extends StatefulWidget {
  const _AddSiteDialog();

  @override
  State<_AddSiteDialog> createState() => _AddSiteDialogState();
}

class _AddSiteDialogState extends State<_AddSiteDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  SiteType _selectedType = SiteType.catvodJs;
  String _errorText = '';

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlCtrl.text.trim();
    if (!_isValidHttpUrl(url)) {
      setState(() => _errorText = '请输入有效的 http:// 或 https:// 地址');
      return;
    }
    Navigator.of(
      context,
    ).pop((name: _nameCtrl.text.trim(), url: url, type: _selectedType));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('手动添加站源'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '站源名称',
                hintText: '例如：我的猫源站',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _urlCtrl,
              decoration: InputDecoration(
                labelText: '站源地址 / API URL',
                hintText: 'https://...（猫源 .js / index.js.md5）',
                errorText: _errorText.isNotEmpty ? _errorText : null,
              ),
              onChanged: (value) {
                final trimmed = value.trim();
                final looksJs =
                    CatPawBundleHost.isJsMd5Url(trimmed) ||
                    SubscriptionLoader.isJsPath(trimmed);
                if (_errorText.isNotEmpty ||
                    (looksJs && _selectedType != SiteType.catvodJs)) {
                  setState(() {
                    _errorText = '';
                    if (looksJs) _selectedType = SiteType.catvodJs;
                  });
                }
              },
            ),
            const SizedBox(height: 14),
            const Text(
              '解析类型',
              style: TextStyle(color: CupoColors.textSecondary, fontSize: 12.5),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final entry in const [
                  (SiteType.catvodJs, '猫源 JS (CatVodOpen)'),
                ])
                  ChoiceChip(
                    label: Text(entry.$2),
                    selected: _selectedType == entry.$1,
                    selectedColor: CupoColors.red,
                    backgroundColor: CupoColors.surfaceElevated,
                    labelStyle: TextStyle(
                      color: _selectedType == entry.$1
                          ? Colors.white
                          : CupoColors.textPrimary,
                      fontSize: 12,
                    ),
                    onSelected: (_) => setState(() => _selectedType = entry.$1),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('添加')),
      ],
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
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 460,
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
class _PasteJsonImportDialog extends StatefulWidget {
  const _PasteJsonImportDialog();

  @override
  State<_PasteJsonImportDialog> createState() => _PasteJsonImportDialogState();
}

class _PasteJsonImportDialogState extends State<_PasteJsonImportDialog> {
  final TextEditingController _ctrl = TextEditingController();
  String _errorText = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _errorText = '请先粘贴 JSON 配置内容');
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: CupoColors.surface,
      title: const Text('粘贴 JSON 导入配置'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '支持直接粘贴整份站源 JSON（仅保留猫源 JS 站）、带注释的 JSON 或 Base64 文本。',
              style: TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12.5,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              maxLines: 10,
              style: const TextStyle(fontSize: 12.5, height: 1.4),
              decoration: InputDecoration(
                hintText: '{\n  "sites": [ ... ]\n}',
                errorText: _errorText.isNotEmpty ? _errorText : null,
              ),
              onChanged: (_) {
                if (_errorText.isNotEmpty) setState(() => _errorText = '');
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: _submit,
          icon: const Icon(Icons.file_download_done_rounded, size: 18),
          label: const Text('一键解析导入'),
        ),
      ],
    );
  }
}

class _DanmakuSlider extends StatelessWidget {
  const _DanmakuSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.display,
    required this.onChanged,
    this.onChangeEnd,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String display;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(width: 52, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ),
        SizedBox(width: 44, child: Text(display, textAlign: TextAlign.end)),
      ],
    );
  }
}

/// Independent imported-sites page with search, so 85 sites no longer
///铺满 the settings page. Current site is pinned first; config-center /
/// info / live pseudo-sites are labelled and never set as current.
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

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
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
          final activeKey = widget.sourceManager.activeSite?.key ?? '';
          final all = [...widget.sourceManager.sites]
            ..sort((a, b) {
              if (a.key == activeKey) return -1;
              if (b.key == activeKey) return 1;
              return a.order.compareTo(b.order);
            });
          final q = _query.trim().toLowerCase();
          final sites = q.isEmpty
              ? all
              : all
                    .where(
                      (s) =>
                          s.name.toLowerCase().contains(q) ||
                          s.key.toLowerCase().contains(q),
                    )
                    .toList();
          final viewPadding = MediaQuery.paddingOf(context);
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
              Expanded(
                child: sites.isEmpty
                    ? const Center(
                        child: Text(
                          '没有匹配的站源',
                          style: TextStyle(color: CupoColors.textSecondary),
                        ),
                      )
                    : ListView.separated(
                        padding: EdgeInsets.fromLTRB(
                          16,
                          8,
                          16 + viewPadding.right,
                          24 + viewPadding.bottom,
                        ),
                        itemCount: sites.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (_, idx) =>
                            _buildSiteTile(sites[idx], activeKey),
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSiteTile(SiteConfig site, String activeKey) {
    final isCurrent = site.key == activeKey;
    final kindLabel = site.isConfigCenterSite
        ? '配置中心'
        : site.isLiveSite
        ? '直播源'
        : !site.isContentSite
        ? '资讯站'
        : null;
    return Container(
      key: ValueKey('settings_site_tile_${site.key}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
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
          Icon(
            site.isConfigCenterSite
                ? Icons.settings_input_component_rounded
                : site.isLiveSite
                ? Icons.live_tv_rounded
                : SourceManager.isPanPrioritySite(site)
                ? Icons.cloud_done_rounded
                : Icons.code_rounded,
            size: 18,
            color: SourceManager.isPanPrioritySite(site)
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
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '${kindLabel ?? site.type.name} · ${HttpClient.maskUserInfoForDisplay(site.apiUrl)}',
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
          if (isCurrent)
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
          else if (site.isConfigCenterSite)
            TextButton(
              onPressed: widget.onOpenConfigCenter,
              child: const Text('打开配置中心'),
            )
          else if (!site.isContentSite)
            Text(
              kindLabel ?? '',
              style: const TextStyle(
                color: CupoColors.textMuted,
                fontSize: 11.5,
              ),
            )
          else
            TextButton(
              onPressed: () => widget.sourceManager.setActiveSite(site.key),
              child: const Text('设为当前'),
            ),
          IconButton(
            onPressed: () => widget.sourceManager.removeSite(site.key),
            icon: const Icon(
              Icons.delete_outline_rounded,
              size: 18,
              color: CupoColors.textMuted,
            ),
            tooltip: '删除站源',
          ),
        ],
      ),
    );
  }
}
