import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Unified toast position for the whole app (v1.3.9).
///
/// On mobile the prompt sits just above the floating bottom bar:
/// bar height 64 + bottom margin 14 + 8 gap = 86 above the physical
/// safe area — never covering the bar, never floating high. This is
/// the same spot the double-press exit prompt already used; every
/// other SnackBar (settings 已是当前猫源, bundle toast, …) used to
/// land at the very bottom covering the bar.
///
/// Uses viewPadding (physical safe area), not padding: the shell
/// rewrites MediaQuery.padding.bottom inside pages to the content
/// clearance (safe + 88), so padding would double-count and push
/// the toast far too high.
///
/// Wide layouts (v1.4.3): the toast used to stretch nearly the full
/// window width (24px margins) and slid underneath the left
/// navigation rail on Mac — an import-success prompt invading the
/// sidebar. Now it is capped at 560 wide and centered inside the
/// content area right of the collapsed rail (72), so it never
/// enters the sidebar zone. Bottom stays unified at safe + 86.
EdgeInsets cupoSnackBarMargin(BuildContext context) {
  final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
  final bottom = safeBottom + 86;
  final width = MediaQuery.sizeOf(context).width;
  if (width < 840) {
    return EdgeInsets.fromLTRB(24, 0, 24, bottom);
  }
  const railWidth = 72.0; // collapsed wide rail (cupo_shell)
  const maxToastWidth = 560.0;
  final contentWidth = width - railWidth;
  final toastWidth = math.min(maxToastWidth, contentWidth - 48);
  final left = railWidth + (contentWidth - toastWidth) / 2;
  final right = width - left - toastWidth;
  return EdgeInsets.fromLTRB(left, 0, right, bottom);
}

void showCupoSnackBar(
  BuildContext context,
  String message, {
  Duration? duration,
  bool hideCurrent = false,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  if (hideCurrent) messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(message),
      duration: duration ?? const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      margin: cupoSnackBarMargin(context),
    ),
  );
}
