/// AetherEngine (ae) conditional availability on Apple platforms.
///
/// Upstream AetherEngine (superuser404notfound/AetherEngine, LGPL-3.0
/// with App Store exception) is a Swift Package whose platforms are
/// iOS 17.4 / macOS 14.4+. Our app deployment targets stay iOS 15 /
/// macOS 12 (user decision: never raise the minimum OS for AE), so
/// AE is a conditional kernel: new systems may select it, old
/// systems have no AE and fall back to libmpv automatically.
///
/// Honest scope note: the AE static-library package cannot be
/// linked into the Runner target without either raising the
/// deployment target to 17.4/14.4 (rejected) or shipping it as a
/// separately-built weak-linked dynamic framework (needs a Mac
/// build/verify cycle). This module is the runtime gate + kernel
/// resolution that integration plugs into; until the framework
/// lands, selecting AE on a supported system routes playback to
/// the existing Apple-native AVPlayer/EDR path (the presentation
/// layer AE itself builds on) and any failure falls back to MPV —
/// it must not be marketed as the AE engine already shipping.
library;

abstract final class AeKernel {
  static const (int, int) minIos = (17, 4);
  static const (int, int) minMacos = (14, 4);

  /// Parses `Platform.operatingSystemVersion` shapes:
  /// iOS "Version 17.4 (Build 21E219)", macOS
  /// "Version 14.4 (Build 23E214)" / "macOS 14.4.1".
  static (int, int)? parseOsVersion(String raw) {
    final m = RegExp(r'(\d+)\.(\d+)').firstMatch(raw);
    if (m == null) return null;
    return (int.parse(m.group(1)!), int.parse(m.group(2)!));
  }

  static bool _atLeast((int, int) v, (int, int) min) =>
      v.$1 > min.$1 || (v.$1 == min.$1 && v.$2 >= min.$2);

  /// True only on iOS 17.4+ / macOS 14.4+. Unknown version strings
  /// are treated as unsupported (fall back, never crash).
  static bool isSupported({
    required bool isIOS,
    required bool isMacOS,
    required String osVersion,
  }) {
    if (!isIOS && !isMacOS) return false;
    final v = parseOsVersion(osVersion);
    if (v == null) return false;
    return _atLeast(v, isIOS ? minIos : minMacos);
  }

  /// Resolves the requested kernel to the one that will actually
  /// run: 'ae' only when supported, otherwise 'mpv'. Other kernels
  /// pass through unchanged.
  static String resolveKernel(
    String requested, {
    required bool isIOS,
    required bool isMacOS,
    required String osVersion,
  }) {
    if (requested != 'ae') return requested;
    return isSupported(isIOS: isIOS, isMacOS: isMacOS, osVersion: osVersion)
        ? 'ae'
        : 'mpv';
  }
}
