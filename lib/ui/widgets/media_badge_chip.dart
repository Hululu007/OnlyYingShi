import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../theme/cupo_theme.dart';

/// Dedicated icon-badge style for real media facts (v1.2.1):
/// each badge kind gets its own icon and accent — resolution gold,
/// HDR/Dolby Vision cyan-violet, frame rate / bitrate green,
/// audio formats violet — on a glass-black chip with a hairline
/// gradient border, like the format logos on streaming players.
/// Labels stay the exact decoder-fact strings (`1080P`, `25fps`…).
class MediaBadgeChip extends StatelessWidget {
  const MediaBadgeChip({super.key, required this.label});

  final String label;

  /// Icon + accent for a badge label. Pure and testable.
  static (IconData, Color) styleFor(String label) {
    final l = label.toLowerCase();
    if (l == '4k' || l == '2k' || l.endsWith('p')) {
      return (Icons.monitor_rounded, CupoColors.gold);
    }
    if (label.contains('杜比视界')) {
      return (Icons.brightness_7_rounded, const Color(0xFFB388FF));
    }
    if (l == 'hdr') {
      return (Icons.wb_sunny_rounded, const Color(0xFF4DD0E1));
    }
    if (l.endsWith('fps')) {
      return (Icons.speed_rounded, const Color(0xFF69F0AE));
    }
    if (l.endsWith('mbps')) {
      return (Icons.network_check_rounded, const Color(0xFF69F0AE));
    }
    if (label.contains('全景声') || label.contains('杜比')) {
      return (Icons.surround_sound_rounded, const Color(0xFFB388FF));
    }
    if (l == 'dts' || label.contains('声道')) {
      return (Icons.speaker_rounded, const Color(0xFF90CAF9));
    }
    return (Icons.high_quality_rounded, Colors.white);
  }

  @override
  Widget build(BuildContext context) {
    final (icon, accent) = styleFor(label);
    return ClipRRect(
      borderRadius: BorderRadius.circular(9),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(7, 4, 9, 4),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.black.withValues(alpha: 0.62),
                Colors.black.withValues(alpha: 0.42),
              ],
            ),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: accent.withValues(alpha: 0.55)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: accent),
              const SizedBox(width: 4),
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.4,
                  height: 1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
