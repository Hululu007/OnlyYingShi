// Cat-source import decision logic (formalized from stage-0 POC).
// Flow: user pastes an entry URL (usually ending .md5) ->
// fetch checksum -> compare with local bundle md5 ->
// download bundle only when changed -> store in per-source data dir.
// Credentials embedded in a URL are never logged or displayed.
import 'md5.dart';

class SourceEntry {
  SourceEntry(this.rawUrl);
  final String rawUrl;

  Uri get uri => Uri.parse(rawUrl.trim());
  bool get isMd5Entry => uri.path.toLowerCase().endsWith('.md5');
  bool get hasCredentials => uri.userInfo.isNotEmpty;

  /// Bundle URL derived from a .md5 entry (strip the .md5 suffix).
  /// Keeps scheme/host/path/query and userInfo for the actual fetch.
  String get bundleUrl {
    if (!isMd5Entry) return rawUrl.trim();
    final u = uri;
    final path = u.path.substring(0, u.path.length - 4);
    return u.replace(path: path).toString();
  }

  /// Safe-to-display form: credentials stripped.
  String get displayUrl {
    final u = uri;
    return u.replace(userInfo: '').toString();
  }
}

enum ImportDecision { useCache, download, invalidChecksum }

/// Decide whether the local bundle can be reused.
/// [remoteChecksum] is the body of the .md5 entry (trimmed, lower-case hex).
/// [localBundleBytes] is null when nothing is cached yet.
ImportDecision decideImport({
  required String remoteChecksum,
  required List<int>? localBundleBytes,
}) {
  final remote = remoteChecksum.trim().toLowerCase();
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(remote)) {
    return ImportDecision.invalidChecksum;
  }
  if (localBundleBytes == null) return ImportDecision.download;
  return md5Hex(localBundleBytes) == remote
      ? ImportDecision.useCache
      : ImportDecision.download;
}

/// Verify a freshly downloaded bundle against the declared checksum.
/// Note: this only proves the bundle matches what the entry declares;
/// a loader-shell source can swap its payload, so UI must warn the user.
bool verifyBundle(List<int> bytes, String declaredChecksum) =>
    md5Hex(bytes) == declaredChecksum.trim().toLowerCase();
