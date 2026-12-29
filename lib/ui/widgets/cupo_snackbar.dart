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
/// Same unified spot on wide layouts too (the exit prompt already
/// sat at 86 there; one position everywhere, per user directive).
EdgeInsets cupoSnackBarMargin(BuildContext context) {
  final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
  final bottom = safeBottom + 86;
  return EdgeInsets.fromLTRB(24, 0, 24, bottom);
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
