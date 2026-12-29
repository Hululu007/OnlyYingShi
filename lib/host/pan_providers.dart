/// Cloud-drive (pan) credential providers exposed by cat-source
/// bundles. Root cause of the v1.0.6 play failure: most 4K sites are
/// pan-backed; the bundle resolves playback through the user's own
/// drive account and throws "还没有配置夸克 Cookie，请先去配置中心
/// 登录夸克" when no credential was ever given to it. The bundle
/// serves its own config website + REST endpoints on the loopback
/// port (CatPawOpen protocol):
///   GET/PUT /quark/cookie      GET /website/quark/qrcode
///   GET/PUT /uc/cookie         GET /website/uc/qrcode
///   GET/PUT /115/cookie        GET /website/115/qrcode
///   GET/PUT /ali/token         GET /website/ali/qrcode
///   GET/PUT /tianyi/account, /pan123/account (username/password)
/// Newer bundles add Baidu the same way (/baidu/cookie). All calls
/// here are tolerant: an endpoint a bundle does not implement just
/// reports unsupported instead of breaking the config page.
/// Credentials themselves live only in platform secure storage and
/// are injected into the running bundle; never logged or displayed.
library;

class PanProvider {
  const PanProvider({
    required this.id,
    required this.name,
    required this.field,
    required this.endpoint,
    this.qrEndpoint,
    this.hint = '',
  });

  /// Stable id, also the secure-storage key suffix.
  final String id;
  final String name;

  /// JSON field the bundle expects, e.g. `cookie` / `token`.
  final String field;

  /// Loopback path on the bundle, e.g. `/quark/cookie`.
  final String endpoint;

  /// QR-login path on the bundle, when it offers one.
  final String? qrEndpoint;
  final String hint;

  String get storageKey => 'pan_credential_$id';
}

const kPanProviders = <PanProvider>[
  PanProvider(
    id: 'quark',
    name: '夸克网盘',
    field: 'cookie',
    endpoint: '/quark/cookie',
    qrEndpoint: '/website/quark/qrcode',
    hint: '4K 线路多为夸克原画，优先配置这个',
  ),
  PanProvider(
    id: 'uc',
    name: 'UC 网盘',
    field: 'cookie',
    endpoint: '/uc/cookie',
    qrEndpoint: '/website/uc/qrcode',
  ),
  PanProvider(
    id: 'baidu',
    name: '百度网盘',
    field: 'cookie',
    endpoint: '/baidu/cookie',
    qrEndpoint: '/website/baidu/qrcode',
    hint: 'Cookie 需含 BDUSS 与 STOKEN',
  ),
  PanProvider(
    id: 'ali',
    name: '阿里云盘',
    field: 'token',
    endpoint: '/ali/token',
    qrEndpoint: '/website/ali/qrcode',
  ),
  PanProvider(
    id: '115',
    name: '115 网盘',
    field: 'cookie',
    endpoint: '/115/cookie',
    qrEndpoint: '/website/115/qrcode',
  ),
  PanProvider(
    id: 'tianyi',
    name: '天翼云盘',
    field: 'account',
    endpoint: '/tianyi/account',
    qrEndpoint: '/website/tianyi/qrcode',
    hint: '粘贴账号密码（格式：账号|密码）',
  ),
  PanProvider(
    id: 'yidong',
    name: '移动云盘',
    field: 'account',
    endpoint: '/yidong/account',
    qrEndpoint: '/website/yidong/qrcode',
    hint: '粘贴账号密码（格式：账号|密码）；该源不支持时扫码/入库会明确提示',
  ),
  PanProvider(
    id: 'pan123',
    name: '123 云盘',
    field: 'account',
    endpoint: '/pan123/account',
    qrEndpoint: '/website/pan123/qrcode',
    hint: '粘贴账号密码（格式：账号|密码）',
  ),
  PanProvider(
    id: 'guangya',
    name: '光鸭云盘',
    field: 'cookie',
    endpoint: '/guangya/cookie',
    qrEndpoint: '/website/guangya/qrcode',
    hint: '部分猫源的播放走光鸭分享，登录后可转播',
  ),
];

PanProvider? panProviderById(String id) {
  for (final p in kPanProviders) {
    if (p.id == id) return p;
  }
  return null;
}

/// Which provider a bundle error message is asking for, if any.
/// Matches the real message shape: "还没有配置夸克 Cookie，请先去
/// 配置中心登录夸克".
PanProvider? panProviderForError(String message) {
  const aliases = <String, List<String>>{
    'quark': ['夸克', 'quark'],
    'uc': ['UC', 'uc'],
    'baidu': ['百度', 'baidu'],
    'ali': ['阿里', 'ali'],
    '115': ['115'],
    'tianyi': ['天翼', 'tianyi'],
    'yidong': ['移动', 'yidong'],
    'pan123': ['123'],
    'guangya': ['光鸭', 'guangya'],
  };
  for (final p in kPanProviders) {
    for (final a in aliases[p.id] ?? const <String>[]) {
      if (message.contains(a)) return p;
    }
  }
  return null;
}

/// True when a play/detail failure is really "drive not logged in",
/// so the UI can offer a jump to the config center instead of
/// dumping the raw bundle log.
bool isPanLoginError(String message) {
  final m = message.toLowerCase();
  return m.contains('cookie') ||
      message.contains('配置中心') ||
      message.contains('还没有配置') ||
      message.contains('未配置') ||
      message.contains('请先登录') ||
      message.contains('登录夸克') ||
      m.contains('requirecookie');
}

/// Extract the human message from a bundle error payload embedded in
/// an exception string, e.g. `500: {"message":"还没有配置夸克…"}`.
String bundleErrorMessage(String error) {
  final m = RegExp(r'"message"\s*:\s*"([^"]+)"').firstMatch(error);
  if (m != null) return m.group(1)!;
  final e = RegExp(r'"error"\s*:\s*"([^"]+)"').firstMatch(error);
  if (e != null && !e.group(1)!.contains('Internal Server Error')) {
    return e.group(1)!;
  }
  return '';
}

/// Pull a credential value out of whatever shape the bundle returns:
/// plain string, {cookie:…}, {data:{cookie:…}}, {token:…} etc.
/// Returns null when empty/absent. Never log the result.
String? extractPanCredential(dynamic decoded, String field) {
  if (decoded is String) {
    final s = decoded.trim();
    return s.isEmpty ? null : s;
  }
  if (decoded is Map) {
    for (final key in [field, 'cookie', 'token', 'account', 'value']) {
      final v = decoded[key];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    for (final key in ['data', 'result']) {
      final v = extractPanCredential(decoded[key], field);
      if (v != null) return v;
    }
  }
  return null;
}

/// Pull a QR image reference (URL or base64/data-URI) out of the
/// bundle's qrcode response, tolerant of shape differences.
String? extractQrImage(dynamic decoded) {
  if (decoded is String) {
    final s = decoded.trim();
    if (s.startsWith('http') || s.startsWith('data:image')) return s;
    return null;
  }
  if (decoded is Map) {
    for (final key in [
      'qrcode',
      'qrCode',
      'qr_code',
      'qr',
      'url',
      'image',
      'img',
      'data',
    ]) {
      final v = extractQrImage(decoded[key]);
      if (v != null) return v;
    }
  }
  return null;
}
