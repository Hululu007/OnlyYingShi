import '../cloud/pan_resolver.dart';
import '../models/vod_item.dart';

/// Generic `vod_play_from` / `vod_play_url` play-source parsing shared by the
/// CatVod JS engine (extracted from the removed Apple CMS engine during the
/// Only影视 fork; behaviour unchanged).
class PlaySourceParser {
  /// Splits Apple CMS `vod_play_from` and `vod_play_url` using `$$$`, `#`, `$`
  /// and automatically identifies embedded Quark / UC / Baidu share links
  /// (including `push://` CatVod prefixes).
  static List<PlaySource> parsePlaySources(
    String playFrom,
    String playUrl, {
    String siteKey = '',
  }) {
    final trimmedUrl = playUrl.trim();
    if (trimmedUrl.isEmpty) return const [];

    final fromParts = playFrom.trim().isEmpty
        ? const <String>[]
        : playFrom.split(r'$$$');
    final urlGroups = trimmedUrl.split(r'$$$');

    final sources = <PlaySource>[];
    for (var i = 0; i < urlGroups.length; i++) {
      final groupStr = urlGroups[i].trim();
      if (groupStr.isEmpty) continue;

      final sourceName = i < fromParts.length && fromParts[i].trim().isNotEmpty
          ? fromParts[i].trim()
          : '线路${i + 1}';

      final episodes = <PlayEpisode>[];
      final rawEpisodes = groupStr.split('#');
      for (var epIdx = 0; epIdx < rawEpisodes.length; epIdx++) {
        final entry = rawEpisodes[epIdx].trim();
        if (entry.isEmpty) continue;

        String epName;
        String epUrl;
        final dollarIdx = entry.indexOf(r'$');
        if (dollarIdx >= 0) {
          epName = entry.substring(0, dollarIdx).trim();
          epUrl = entry.substring(dollarIdx + 1).trim();
        } else {
          epName = '第${epIdx + 1}集';
          epUrl = entry;
        }
        if (epUrl.isEmpty) continue;
        if (epName.isEmpty) epName = '第${epIdx + 1}集';

        final unwrappedUrl = unwrapPushUrl(epUrl);
        final pan = PanResolver.parsePanUrl(unwrappedUrl);
        episodes.add(
          PlayEpisode(
            name: epName,
            url: pan?.canonicalUrl ?? unwrappedUrl,
            passcode: pan?.passcode ?? '',
            panProvider: pan?.provider.id ?? '',
            siteKey: siteKey,
            playFlag: sourceName,
          ),
        );
      }

      if (episodes.isNotEmpty) {
        sources.add(PlaySource(name: sourceName, episodes: episodes));
      }
    }

    return sources;
  }

  /// Strips CatVod/TVBox `push://` prefix (e.g. `push://https://pan.quark.cn/s/...`).
  static String unwrapPushUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.toLowerCase().startsWith('push://')) {
      return trimmed.substring(7).trim();
    }
    return trimmed;
  }
}
