/// messageToDart action dispatcher (bundle -> shell).
///
/// Two protocol families share the channel:
///
/// * UZN actions — openInternalWebview / openExternalWebview /
///   saveProfile / queryProfile / queryTabs / switchTab / openSearch /
///   openVodDetail / openVideoPlayer / queryHistory /
///   restartSubscription / queryAppInfo — answer with a
///   `{success, message, data}` envelope, EXCEPT save/queryProfile
///   which answer bare values (save: null after persisting; query:
///   the flat `{k: v}` map of found keys only).
/// * Classic CatPaw actions — toast / danmuPush / urlPush /
///   getPlayInfo — answer bare values (null, or the play-info map).
///
/// Authorization (the bundle is user-imported untrusted code):
/// * queryHistory and restartSubscription ask EVERY time;
/// * openExternalWebview / urlPush / non-loopback
///   openInternalWebview ask on first use per bundle+action, an
///   "allow" is remembered in secure storage, a denial is remembered
///   for the session so a looping bundle cannot spam dialogs;
/// * toast / danmuPush / getPlayInfo / save+queryProfile /
///   in-app navigation (tabs/search/detail/player) never ask —
///   profile in particular is a synchronous dependency of bundle
///   login flows and a dialog there would deadlock them.
/// * restartSubscription additionally has an in-flight guard, a 5s
///   cooldown between accepted restarts, and a 250ms settle delay
///   after authorization before the refresh actually runs.
///
/// Unknown actions answer null (forward compatibility with newer
/// bundles) and the dispatcher never throws into the action server.
library;

import 'dart:async';
import 'dart:convert';

import 'credential_store.dart';
import 'playback_registry.dart';

class BundleActionResult {
  const BundleActionResult(this.success, this.message, [this.data]);
  const BundleActionResult.ok([Object? data, String message = 'ok'])
    : this(true, message, data);
  const BundleActionResult.fail(String message, [Object? data])
    : this(false, message, data);

  final bool success;
  final String message;
  final Object? data;

  Map<String, dynamic> toEnvelope() => {
    'success': success,
    'message': message,
    'data': data,
  };
}

/// UI/navigation surface the shell provides to the dispatcher.
/// Implemented by the shell state; kept as an interface so the
/// dispatcher logic is unit-testable without widgets.
abstract class BundleShellBridge {
  void toast(String message, int? durationMs);

  /// Shows an authorization dialog; resolves false on denial,
  /// dismissal, or its own timeout.
  Future<bool> confirm({
    required String title,
    required String message,
    String confirmLabel = '允许',
  });

  Future<void> openInternalWebview(String url, String title);
  Future<bool> openExternalWebview(String url);

  /// `{tabs: [{index, id, label, active}], activeIndex, activeTab}`.
  Map<String, dynamic> queryTabs();
  Future<bool> switchTabTo(int index);
  Future<void> openSearch(String keyword);
  Future<BundleActionResult> openVodDetail(
    Map<String, dynamic> opt,
    String bundleKey,
  );
  Future<BundleActionResult> openVideoPlayer(
    Map<String, dynamic> opt,
    String bundleKey,
  );
  Future<void> urlPush(String url, String name);

  /// `{items: [...progress_seconds...], total}` from watch history.
  Map<String, dynamic> queryHistoryData(Map<String, dynamic> opt);

  /// Refreshes the current subscription (post-authorization).
  Future<BundleActionResult> restartSubscription();

  /// Must include `app: 'uzn'` (host identity bundles check for).
  Map<String, dynamic> queryAppInfoData();

  /// Snapshot of shell state echoed to bundles that correlate via
  /// extData (active tab/site, ...). May be empty.
  Map<String, dynamic> extDataSnapshot();
}

class BundleActionDispatcher {
  BundleActionDispatcher({
    required this.bridge,
    required this.credentials,
    PlaybackRegistry? playback,
    DateTime Function()? clock,
    Future<void> Function(Duration)? delay,
  }) : playback = playback ?? PlaybackRegistry.instance,
       _clock = clock ?? DateTime.now,
       _delay = delay ?? Future.delayed;

  final BundleShellBridge bridge;
  final CredentialStore credentials;
  final PlaybackRegistry playback;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _delay;

  static const Duration restartCooldown = Duration(seconds: 5);
  static const Duration restartSettleDelay = Duration(milliseconds: 250);
  static const int maxProfileValueBytes = 64 * 1024;
  static const int maxProfileKeys = 64;

  /// Shell tabs in order: (id, label). switchTab accepts index, id,
  /// label, or the aliases below.
  static const List<(String, String)> tabs = [
    ('home', '首页'),
    ('live', '直播'),
    ('search', '搜索'),
    ('library', '追剧'),
    ('settings', '设置'),
  ];
  static const Map<String, int> _tabAliases = {
    'home': 0,
    '首页': 0,
    'index': 0,
    'live': 1,
    '直播': 1,
    'browse': 0,
    'library_browse': 0,
    '片库': 0,
    '分类': 0,
    '发现': 0,
    'search': 2,
    '搜索': 2,
    'library': 3,
    'favorites': 3,
    'favorite': 3,
    'history': 3,
    '片单': 3,
    '追剧': 3,
    '收藏': 3,
    '历史': 3,
    '我的': 3,
    'settings': 4,
    'setting': 4,
    'config': 4,
    '设置': 4,
    '配置': 4,
  };

  final Set<String> _sessionDenied = {};
  bool _restartInFlight = false;
  DateTime? _lastRestartAcceptedAt;

  Future<Object?> handle(
    String action,
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    try {
      return await _dispatch(action.trim(), opt, bundleKey.trim());
    } catch (e) {
      // Never throw into the action server: shape the failure like
      // the action's success shape so bundle code can branch on it.
      if (_envelopeActions.contains(action)) {
        return BundleActionResult.fail('宿主处理失败：$e').toEnvelope();
      }
      if (action == 'queryProfile' || action == 'getPlayInfo') {
        return <String, dynamic>{};
      }
      return null;
    }
  }

  static const Set<String> _envelopeActions = {
    'openInternalWebview',
    'openExternalWebview',
    'queryTabs',
    'switchTab',
    'openSearch',
    'openVodDetail',
    'openVideoPlayer',
    'queryHistory',
    'restartSubscription',
    'queryAppInfo',
  };

  Future<Object?> _dispatch(
    String action,
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    switch (action) {
      // ---- classic bare-value actions ----
      case 'toast':
        final message = strOpt(opt, ['message', 'msg', 'text', 'content']);
        if (message.isNotEmpty) {
          bridge.toast(message, _toastDurationMs(opt));
        }
        return null;
      case 'danmuPush':
        final url = strOpt(opt, ['url', 'link']);
        if (url.isNotEmpty) playback.pushDanmu(url);
        return null;
      case 'getPlayInfo':
        return playback.current?.toPlayInfoJson() ?? <String, dynamic>{};
      case 'urlPush':
        final url = strOpt(opt, ['url', 'link']);
        if (!_isHttpUrl(url)) return null;
        final allowed = await _firstTimeAuthorization(
          bundleKey: bundleKey,
          action: action,
          title: '源请求推送播放',
          message: '当前猫源想直接打开一个视频链接播放：\n${_displayUrl(url)}\n\n允许后将记住选择，不再询问。',
        );
        if (!allowed) return null;
        await bridge.urlPush(url, strOpt(opt, ['name', 'title']));
        return null;

      // ---- profile exception: bare values, secure storage ----
      case 'saveProfile':
        await _saveProfile(opt, bundleKey);
        return null;
      case 'queryProfile':
        return _queryProfile(opt, bundleKey);

      // ---- UZN envelope actions ----
      case 'openInternalWebview':
        final url = strOpt(opt, ['url', 'link', 'href']);
        if (!_isHttpUrl(url)) {
          return const BundleActionResult.fail('无效的网页地址').toEnvelope();
        }
        if (!_isLoopbackUrl(url)) {
          final allowed = await _firstTimeAuthorization(
            bundleKey: bundleKey,
            action: action,
            title: '源请求打开网页',
            message: '当前猫源想在应用内打开外部网页：\n${_displayUrl(url)}\n\n允许后将记住选择，不再询问。',
          );
          if (!allowed) {
            return const BundleActionResult.fail('用户拒绝打开网页').toEnvelope();
          }
        }
        await bridge.openInternalWebview(
          url,
          strOpt(opt, ['title', 'name']).isEmpty
              ? '源页面'
              : strOpt(opt, ['title', 'name']),
        );
        return const BundleActionResult.ok().toEnvelope();
      case 'openExternalWebview':
        final url = strOpt(opt, ['url', 'link', 'href']);
        if (!_isHttpUrl(url)) {
          return const BundleActionResult.fail('无效的网页地址').toEnvelope();
        }
        final allowed = await _firstTimeAuthorization(
          bundleKey: bundleKey,
          action: action,
          title: '源请求打开外部浏览器',
          message: '当前猫源想跳到系统浏览器打开：\n${_displayUrl(url)}\n\n允许后将记住选择，不再询问。',
        );
        if (!allowed) {
          return const BundleActionResult.fail('用户拒绝打开外部浏览器').toEnvelope();
        }
        final opened = await bridge.openExternalWebview(url);
        return (opened
                ? const BundleActionResult.ok()
                : const BundleActionResult.fail('无法打开外部浏览器'))
            .toEnvelope();
      case 'queryTabs':
        return BundleActionResult.ok(bridge.queryTabs()).toEnvelope();
      case 'switchTab':
        final index = _parseTabIndex(opt);
        if (index == null) {
          return const BundleActionResult.fail('未知的页签').toEnvelope();
        }
        final ok = await bridge.switchTabTo(index);
        return (ok
                ? BundleActionResult.ok({
                    'index': index,
                    'id': tabs[index].$1,
                    'label': tabs[index].$2,
                  })
                : const BundleActionResult.fail('切换页签失败'))
            .toEnvelope();
      case 'openSearch':
        final keyword = strOpt(opt, [
          'keyword',
          'query',
          'wd',
          'title',
          'text',
        ]);
        await bridge.openSearch(keyword);
        return BundleActionResult.ok({'keyword': keyword}).toEnvelope();
      case 'openVodDetail':
        return (await bridge.openVodDetail(opt, bundleKey)).toEnvelope();
      case 'openVideoPlayer':
        return (await bridge.openVideoPlayer(opt, bundleKey)).toEnvelope();
      case 'queryHistory':
        final allowed = await bridge.confirm(
          title: '源请求读取观看历史',
          message: '当前猫源想读取你的观看历史（片名与播放进度）。\n\n每次请求都会询问，不会记住选择。',
        );
        if (!allowed) {
          return const BundleActionResult.fail('用户拒绝读取观看历史').toEnvelope();
        }
        return BundleActionResult.ok(bridge.queryHistoryData(opt)).toEnvelope();
      case 'restartSubscription':
        return (await _restartSubscription()).toEnvelope();
      case 'queryAppInfo':
        final info = Map<String, dynamic>.from(bridge.queryAppInfoData());
        info['app'] = 'uzn';
        final snapshot = bridge.extDataSnapshot();
        if (snapshot.isNotEmpty) info['extData'] = snapshot;
        return BundleActionResult.ok(info).toEnvelope();
      default:
        return null;
    }
  }

  Future<BundleActionResult> _restartSubscription() async {
    if (_restartInFlight) {
      return const BundleActionResult.fail('订阅正在重启中，请稍候');
    }
    final allowed = await bridge.confirm(
      title: '源请求重启订阅',
      message: '当前猫源想重新加载订阅（站源列表会刷新，正在播放的内容可能中断）。\n\n每次请求都会询问，不会记住选择。',
      confirmLabel: '重启',
    );
    if (!allowed) {
      return const BundleActionResult.fail('用户拒绝重启订阅');
    }
    final now = _clock();
    final last = _lastRestartAcceptedAt;
    if (last != null && now.difference(last) < restartCooldown) {
      final waitSec =
          (restartCooldown - now.difference(last)).inMilliseconds / 1000;
      return BundleActionResult.fail(
        '重启太频繁，请 ${waitSec.toStringAsFixed(1)} 秒后再试',
      );
    }
    _restartInFlight = true;
    _lastRestartAcceptedAt = now;
    try {
      // Let the authorization dialog finish closing and the bundle
      // settle before the catalog is torn down and rebuilt.
      await _delay(restartSettleDelay);
      return await bridge.restartSubscription();
    } finally {
      _restartInFlight = false;
    }
  }

  Future<bool> _firstTimeAuthorization({
    required String bundleKey,
    required String action,
    required String title,
    required String message,
  }) async {
    final grantKey = 'action_grant_${_namespace(bundleKey)}_$action';
    if (_sessionDenied.contains(grantKey)) return false;
    try {
      if (await credentials.read(grantKey) == 'allow') return true;
    } catch (_) {}
    final allowed = await bridge.confirm(title: title, message: message);
    if (allowed) {
      try {
        await credentials.save(grantKey, 'allow');
      } catch (_) {}
    } else {
      _sessionDenied.add(grantKey);
    }
    return allowed;
  }

  // ---------------------------------------------------------------------------
  // Profile: flat {k: v} opt, namespaced per bundle, secure storage.
  // ---------------------------------------------------------------------------

  static String _namespace(String bundleKey) {
    final clean = bundleKey.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return clean.isEmpty ? 'unknown_bundle' : clean;
  }

  String _profileKey(String bundleKey, String key) =>
      'profile_${_namespace(bundleKey)}_$key';

  Map<String, dynamic> _profileEntries(Map<String, dynamic> opt) {
    final nested = opt['profile'] ?? opt['data'];
    if (nested is Map) return nested.cast<String, dynamic>();
    final key = opt['key'];
    if (key is String && key.isNotEmpty && opt.containsKey('value')) {
      return {key: opt['value']};
    }
    return opt;
  }

  Future<void> _saveProfile(Map<String, dynamic> opt, String bundleKey) async {
    final entries = _profileEntries(opt);
    var saved = 0;
    for (final entry in entries.entries) {
      if (saved >= maxProfileKeys) break;
      final key = entry.key.trim();
      if (key.isEmpty || key.length > 128) continue;
      final encoded = jsonEncode(entry.value);
      // Secure storage is for credentials/config, not a file host.
      if (utf8.encode(encoded).length > maxProfileValueBytes) continue;
      await credentials.save(_profileKey(bundleKey, key), encoded);
      saved++;
    }
  }

  Future<Map<String, dynamic>> _queryProfile(
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    final List<String> keys;
    final keysRaw = opt['keys'];
    if (keysRaw is List) {
      keys = [for (final k in keysRaw) '$k'];
    } else if (opt['key'] is String && (opt['key'] as String).isNotEmpty) {
      keys = [opt['key'] as String];
    } else {
      keys = opt.keys.toList();
    }
    final out = <String, dynamic>{};
    for (final key in keys.take(maxProfileKeys)) {
      var raw = await credentials.read(_profileKey(bundleKey, key));
      if (raw == null) {
        // Pre-graft builds stored a global profile_<k>. Migrate on
        // first read (claim + delete) so an upgraded install keeps
        // its bundle login, without leaving a cross-bundle readable
        // copy behind.
        raw = await credentials.read('profile_$key');
        if (raw != null) {
          await credentials.save(_profileKey(bundleKey, key), raw);
          await credentials.delete('profile_$key');
        }
      }
      if (raw == null) continue;
      try {
        out[key] = jsonDecode(raw);
      } catch (_) {
        out[key] = raw;
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Opt parsing helpers (shared with the shell bridge).
  // ---------------------------------------------------------------------------

  static String strOpt(Map<String, dynamic> opt, List<String> keys) {
    for (final key in keys) {
      final value = opt[key];
      if (value != null && '$value'.trim().isNotEmpty) {
        return '$value'.trim();
      }
    }
    // Bundles sometimes nest the real payload under data/params.
    for (final nestKey in ['data', 'params']) {
      final nested = opt[nestKey];
      if (nested is Map) {
        final found = strOpt(nested.cast<String, dynamic>(), keys);
        if (found.isNotEmpty) return found;
      }
    }
    return '';
  }

  static int? intOpt(Map<String, dynamic> opt, List<String> keys) {
    for (final key in keys) {
      final value = opt[key];
      if (value is num) return value.toInt();
      if (value is String) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  static double? doubleOpt(Map<String, dynamic> opt, List<String> keys) {
    for (final key in keys) {
      final value = opt[key];
      if (value is num) return value.toDouble();
      if (value is String) {
        final parsed = double.tryParse(value.trim());
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  /// extData may arrive as a map, a JSON string, or nested under
  /// data/params; return it verbatim (snapshot semantics).
  static Object? extDataOpt(Map<String, dynamic> opt) {
    Object? raw = opt['extData'] ?? opt['ext_data'] ?? opt['ext'];
    if (raw == null) {
      for (final nestKey in ['data', 'params']) {
        final nested = opt[nestKey];
        if (nested is Map) {
          raw = nested['extData'] ?? nested['ext_data'];
          if (raw != null) break;
        }
      }
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        return jsonDecode(raw);
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  int? _parseTabIndex(Map<String, dynamic> opt) {
    final index = intOpt(opt, ['index', 'tabIndex', 'tab_index']);
    if (index != null) {
      return (index >= 0 && index < tabs.length) ? index : null;
    }
    final name = strOpt(opt, ['tab', 'id', 'name', 'label', 'key']);
    if (name.isEmpty) return null;
    final numeric = int.tryParse(name);
    if (numeric != null) {
      return (numeric >= 0 && numeric < tabs.length) ? numeric : null;
    }
    return _tabAliases[name] ?? _tabAliases[name.toLowerCase()];
  }

  int? _toastDurationMs(Map<String, dynamic> opt) {
    final ms = intOpt(opt, ['durationMs', 'duration_ms']);
    if (ms != null) return ms.clamp(500, 10000);
    final duration = doubleOpt(opt, ['duration']);
    if (duration == null) return null;
    // Bundles send seconds (2) or milliseconds (2000) interchangeably.
    final asMs = duration < 100 ? (duration * 1000).round() : duration.round();
    return asMs.clamp(500, 10000);
  }

  static bool _isHttpUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  static bool _isLoopbackUrl(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }

  static String _displayUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.userInfo.isEmpty) return url;
    return uri.replace(userInfo: '***').toString();
  }
}
