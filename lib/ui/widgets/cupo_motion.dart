import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme/cupo_theme.dart';

/// Shared motion + loading feedback (v1.2.7 animation audit).
///
/// Before this, several long operations (cat-source import, danmaku
/// manual search) flipped a boolean nobody rendered, so the UI sat
/// frozen for seconds and then changed without warning. Every long
/// operation now shows [CupoLoadingCard] / [CupoLoadingOverlay], and
/// in-page content swaps go through [CupoFadeSlideSwitcher] instead
/// of hard cuts.
abstract final class CupoMotion {
  static const Duration page = Duration(milliseconds: 280);
  static const Duration content = Duration(milliseconds: 240);
  static const Curve curve = Curves.easeOutCubic;
}

/// Fade + slight rise when [child] identity (its key) changes.
class CupoFadeSlideSwitcher extends StatelessWidget {
  const CupoFadeSlideSwitcher({
    super.key,
    required this.child,
    this.rise = 0.02,
  });

  final Widget child;

  /// Slide-in rise as a fraction of child height. Long scroll
  /// content (settings detail) passes 0: 0.02 of a tall page is a
  /// large jump and reads as an upward flash.
  final double rise;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: CupoMotion.content,
      switchInCurve: CupoMotion.curve,
      switchOutCurve: Curves.easeInCubic,
      // v1.4.13: top-anchor the switch stack. AnimatedSwitcher's
      // default layout centers children, so switching settings
      // groups of different heights started the new right-side
      // content vertically centered, then it snapped to the top
      // when the old child left — 初始位置不对、突然上闪.
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.topLeft,
        children: [...previousChildren, ?currentChild],
      ),
      transitionBuilder: (child, animation) {
        final slide = Tween<Offset>(
          begin: Offset(0, rise),
          end: Offset.zero,
        ).animate(animation);
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(position: slide, child: child),
        );
      },
      child: child,
    );
  }
}

/// Replays a short fade/rise whenever [replayKey] changes, without
/// rebuilding or disposing [child] (tab bodies stay alive in their
/// IndexedStack; only the presentation animates).
class CupoTabEntrance extends StatelessWidget {
  const CupoTabEntrance({
    super.key,
    required this.replayKey,
    required this.child,
  });

  final Object replayKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      key: ValueKey('cupo_tab_entrance_$replayKey'),
      tween: Tween(begin: 0, end: 1),
      duration: CupoMotion.content,
      curve: CupoMotion.curve,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, 10 * (1 - t)),
          child: child,
        ),
      ),
      child: child,
    );
  }
}

/// Animated loading card: spinner, stage title, detail line and an
/// elapsed-seconds counter so a slow import visibly stays alive.
class CupoLoadingCard extends StatefulWidget {
  const CupoLoadingCard({super.key, required this.title, this.detail});

  final String title;
  final String? detail;

  @override
  State<CupoLoadingCard> createState() => _CupoLoadingCardState();
}

class _CupoLoadingCardState extends State<CupoLoadingCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  Timer? _timer;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _seconds++);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('cupo_loading_card'),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: BoxDecoration(
        color: CupoColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: CupoColors.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: CupoColors.red,
            ),
          ),
          const SizedBox(width: 16),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FadeTransition(
                  opacity: Tween<double>(begin: 0.55, end: 1).animate(
                    CurvedAnimation(parent: _pulse, curve: Curves.easeInOut),
                  ),
                  child: Text(
                    widget.title,
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  [
                    if (widget.detail != null) widget.detail!,
                    if (_seconds > 0) '已等待 $_seconds 秒',
                  ].join(' · '),
                  style: const TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-area loading overlay with a dimmed, animated backdrop.
/// Blocks interaction while a long operation runs and always shows
/// what is happening — never a frozen or blank screen.
class CupoLoadingOverlay extends StatelessWidget {
  const CupoLoadingOverlay({
    super.key,
    required this.visible,
    required this.title,
    this.detail,
    required this.child,
  });

  final bool visible;
  final String title;
  final String? detail;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !visible,
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: CupoMotion.content,
              curve: CupoMotion.curve,
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.55),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: visible
                        ? CupoLoadingCard(title: title, detail: detail)
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Route transition used app-wide: fade + gentle rise, same on
/// every platform (desktop previously hard-cut between pages).
class CupoPageTransitionsBuilder extends PageTransitionsBuilder {
  const CupoPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: CupoMotion.curve,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.025),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      ),
    );
  }
}
