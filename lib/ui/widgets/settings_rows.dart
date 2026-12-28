import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../theme/cupo_theme.dart';
import 'tv_focusable.dart';

/// ReelFlow-style settings building blocks on the existing obsidian/red
/// glass theme: a group title above a rounded frosted card whose rows are
/// icon + title/subtitle + right-side value + chevron, split by hairlines.
///
/// Every interactive row is a single [CupoFocusableBox] focus stop, so TV
/// D-Pad, desktop keyboard/mouse and touch all share one activation path.
/// Rows without a handler are not focus stops (no dead D-Pad landings).

/// One settings group: [title] (and optional [subtitle]) above a rounded
/// frosted-glass card containing [children] separated by inset hairlines.
class SettingsGroupCard extends StatelessWidget {
  const SettingsGroupCard({
    super.key,
    required this.title,
    this.subtitle,
    required this.children,
  });

  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        rows.add(
          const Divider(
            height: 1,
            thickness: 1,
            indent: 68,
            endIndent: 16,
            color: CupoColors.hairline,
          ),
        );
      }
      rows.add(children[i]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Container(
                width: 3,
                height: 13,
                decoration: BoxDecoration(
                  color: CupoColors.red,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    subtitle!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: const TextStyle(
                      color: CupoColors.textMuted,
                      fontSize: 11.5,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: CupoColors.surfaceGlass,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: CupoColors.hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: rows,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Shared row chrome: tinted icon tile, title/subtitle column, then
/// [trailing] on the right. Focus draws a white inset rim + lift of the
/// background without shifting layout (margin is constant).
class _SettingsRowShell extends StatelessWidget {
  const _SettingsRowShell({
    required this.icon,
    required this.title,
    this.subtitle,
    this.accent = CupoColors.red,
    required this.trailing,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Color accent;
  final Widget trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: onTap,
      canRequestFocus: onTap != null,
      skipTraversal: onTap == null,
      builder: (_, focused, hovered) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: focused
              ? Colors.white.withValues(alpha: 0.08)
              : (hovered
                    ? Colors.white.withValues(alpha: 0.04)
                    : Colors.transparent),
          borderRadius: BorderRadius.circular(13),
          border: Border.all(
            color: focused ? Colors.white : Colors.transparent,
            width: 1.6,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: focused ? 0.26 : 0.15),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: accent.withValues(alpha: 0.35)),
              ),
              child: Icon(icon, size: 19, color: accent),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: focused ? Colors.white : CupoColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 10),
            trailing,
          ],
        ),
      ),
    );
  }
}

/// Navigation/action row: right-side [value] text plus a chevron.
/// With [onTap] null the row is a non-focusable placeholder (used for
/// entries whose backing storage/logic lands in a later subtask).
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.value,
    this.accent = CupoColors.red,
    this.showChevron = true,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;

  /// Current value / state shown on the right (e.g. 已绑定, v1.1.0).
  final String? value;
  final Color accent;
  final bool showChevron;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return _SettingsRowShell(
      icon: icon,
      title: title,
      subtitle: subtitle,
      accent: accent,
      onTap: onTap,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (value != null && value!.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 104),
              child: Text(
                value!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: TextStyle(
                  color: onTap == null
                      ? CupoColors.textMuted
                      : CupoColors.textSecondary,
                  fontSize: 13,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          if (showChevron && onTap != null) ...[
            const SizedBox(width: 4),
            Icon(
              Icons.chevron_right_rounded,
              size: 19,
              color: onTap == null
                  ? CupoColors.textMuted.withValues(alpha: 0.55)
                  : CupoColors.textMuted,
            ),
          ],
        ],
      ),
    );
  }
}

/// Boolean row: tapping anywhere (or TV confirm) flips the switch.
/// The [Switch] itself is focus-excluded so the row stays one focus stop.
class SettingsSwitchRow extends StatelessWidget {
  const SettingsSwitchRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accent = CupoColors.red,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Color accent;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return _SettingsRowShell(
      icon: icon,
      title: title,
      subtitle: subtitle,
      accent: accent,
      onTap: onChanged == null ? null : () => onChanged!(!value),
      trailing: ExcludeFocus(
        child: IgnorePointer(
          child: Transform.scale(
            scale: 0.8,
            child: Switch(value: value, onChanged: (_) {}),
          ),
        ),
      ),
    );
  }
}

/// Free-form row for embedded controls that do not fit the icon/title/value
/// shape (text fields, choice pills, action button wraps, site lists).
/// Keeps the group's inset divider rhythm.
class SettingsCustomRow extends StatelessWidget {
  const SettingsCustomRow({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 14),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Padding(padding: padding, child: child);
  }
}
