/// Lightweight live-TV models + M3U/TXT playlist parser.
///
/// Live sources come from two places only: a cat-source config's `lives`
/// array (auto-detected on import) and user-imported M3U/TXT playlist URLs.
/// This deliberately does not restore any other upstream source types.
class LiveSourceConfig {
  const LiveSourceConfig({
    required this.name,
    required this.url,
    this.origin = LiveSourceOrigin.manual,
    this.siteKey = '',
  });

  final String name;
  final String url;
  final LiveSourceOrigin origin;

  /// Non-empty when this source is a live SPIDER site inside a cat
  /// bundle (no `lives` playlist): channels resolve through the
  /// spider, [url] is the bundle site URL and must never be fetched
  /// as an m3u playlist.
  final String siteKey;

  bool get isSpiderSite => siteKey.isNotEmpty;

  Map<String, dynamic> toJson() => {
    'name': name,
    'url': url,
    'origin': origin.name,
    if (siteKey.isNotEmpty) 'siteKey': siteKey,
  };

  factory LiveSourceConfig.fromJson(Map<String, dynamic> json) {
    return LiveSourceConfig(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      origin: LiveSourceOrigin.values.firstWhere(
        (e) => e.name == json['origin'],
        orElse: () => LiveSourceOrigin.manual,
      ),
      siteKey: (json['siteKey'] ?? '').toString(),
    );
  }
}

enum LiveSourceOrigin { manual, subscription, site }

class LiveChannel {
  const LiveChannel({
    required this.name,
    required this.url,
    this.group = '',
    this.logoUrl = '',
    this.siteKey = '',
    this.vodId = '',
  });

  final String name;

  /// Direct stream URL for playlist channels; empty for spider
  /// channels until detail/play resolves it on tap.
  final String url;
  final String group;
  final String logoUrl;

  /// Spider channel origin: resolve via detail([vodId]) then play.
  final String siteKey;
  final String vodId;

  bool get isSpiderChannel => siteKey.isNotEmpty && vodId.isNotEmpty;
}

/// Parses M3U (`#EXTINF` + URL) and TVBox-style TXT
/// (`分组,#genre#` / `频道名,URL`) live playlists.
abstract final class LivePlaylistParser {
  static final RegExp _attrPattern = RegExp(r'([\w-]+)="([^"]*)"');
  static final RegExp _urlPattern = RegExp(r'^(?:https?|rtmp|rtsp)://\S+$');

  static List<LiveChannel> parse(String text, {String baseUrl = ''}) {
    final channels = <LiveChannel>[];
    final seen = <String>{};
    String resolve(String u) {
      final t = u.trim();
      if (t.startsWith('http://') || t.startsWith('https://') ||
          t.startsWith('rtmp://') || t.startsWith('rtsp://')) { return t; }
      final base = Uri.tryParse(baseUrl);
      if (base == null || !base.hasScheme) return t;
      try { return base.resolve(t).toString(); } catch (_) { return t; }
    }
    void add(LiveChannel ch) {
      ch = LiveChannel(name: ch.name, url: resolve(ch.url),
          group: ch.group, logoUrl: resolve(ch.logoUrl));
      if (ch.name.isEmpty || ch.url.isEmpty) { return; }
      if (seen.add('${ch.name}|${ch.url}')) channels.add(ch);
    }

    String? pendingName;
    var pendingGroup = '';
    var pendingLogo = '';
    var txtGroup = '';

    for (final rawLine in text.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTINF')) {
        final attrs = {
          for (final m in _attrPattern.allMatches(line))
            m.group(1)!.toLowerCase(): m.group(2)!.trim(),
        };
        final comma = line.lastIndexOf(',');
        pendingName = comma >= 0 ? line.substring(comma + 1).trim() : '';
        if (pendingName.isEmpty) pendingName = attrs['tvg-name'] ?? '';
        pendingGroup = attrs['group-title'] ?? '';
        pendingLogo = attrs['tvg-logo'] ?? '';
        continue;
      }
      if (line.startsWith('#')) continue;
      if (_urlPattern.hasMatch(line) || (pendingName != null && !line.contains(',') && (line.startsWith('/') || line.startsWith('./') || line.startsWith('../')))) {
        add(
          LiveChannel(
            name: (pendingName == null || pendingName.isEmpty)
                ? '频道 ${channels.length + 1}'
                : pendingName,
            url: line,
            group: pendingGroup,
            logoUrl: pendingLogo,
          ),
        );
        pendingName = null;
        pendingGroup = '';
        pendingLogo = '';
        continue;
      }
      // TXT format: `分组名,#genre#` or `频道名,URL` (URL may contain commas
      // only after the scheme, so split on the first comma).
      final comma = line.indexOf(',');
      if (comma > 0) {
        final name = line.substring(0, comma).trim();
        final rest = line.substring(comma + 1).trim();
        if (rest == '#genre#') {
          txtGroup = name;
        } else if (_urlPattern.hasMatch(rest) || rest.startsWith('/') || rest.startsWith('./')) {
          add(LiveChannel(name: name, url: rest, group: txtGroup));
        }
      }
    }
    return channels;
  }
}
