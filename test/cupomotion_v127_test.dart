import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/ui/theme/cupo_theme.dart';
import 'package:only_yingshi/ui/widgets/cupo_dialogs.dart';
import 'package:only_yingshi/ui/widgets/cupo_motion.dart';
import 'package:only_yingshi/ui/widgets/tv_focusable.dart';

void main() {
  testWidgets('loading card shows spinner, stage and elapsed', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CupoLoadingCard(title: '正在导入猫源…', detail: '下载并解析订阅…'),
        ),
      ),
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('正在导入猫源…'), findsOneWidget);
    expect(find.textContaining('下载并解析订阅'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('已等待'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('loading overlay blocks only while visible', (tester) async {
    Widget app(bool visible) => MaterialApp(
          home: Scaffold(
            body: CupoLoadingOverlay(
              visible: visible,
              title: '加载中',
              child: const Text('content'),
            ),
          ),
        );
    await tester.pumpWidget(app(true));
    expect(find.byKey(const ValueKey('cupo_loading_card')), findsOneWidget);
    await tester.pumpWidget(app(false));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('cupo_loading_card')), findsNothing);
    expect(find.text('content'), findsOneWidget);
  });

  testWidgets('fade slide switcher animates content swap', (tester) async {
    Widget app(String label) => MaterialApp(
          home: Scaffold(
            body: CupoFadeSlideSwitcher(
              child: Text(label, key: ValueKey(label)),
            ),
          ),
        );
    await tester.pumpWidget(app('A'));
    await tester.pumpWidget(app('B'));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byType(FadeTransition), findsWidgets);
    await tester.pumpAndSettle();
    expect(find.text('B'), findsOneWidget);
  });

  testWidgets('focusable box has pressed scale feedback', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: CupoFocusableBox(
              onTap: () => taps++,
              builder: (_, _, _) => const SizedBox(
                width: 120,
                height: 48,
                child: Text('按钮'),
              ),
            ),
          ),
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('按钮')),
    );
    await tester.pump(const Duration(milliseconds: 130));
    final scale = tester.widget<AnimatedScale>(
      find.descendant(
        of: find.byType(CupoFocusableBox),
        matching: find.byType(AnimatedScale),
      ),
    );
    expect(scale.scale, 0.97);
    await gesture.up();
    await tester.pump();
    expect(taps, 1);
  });

  testWidgets('choice dialog is obsidian glass with selected state',
      (tester) async {
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                picked = await showCupoChoiceDialog<String>(
                  context: context,
                  title: '字幕透明度',
                  options: const {'100': '100%', '85': '85%', '70': '70%'},
                  current: '85',
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('cupo_choice_dialog')), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(find.text('当前'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.text('70%'));
    await tester.pumpAndSettle();
    expect(picked, '70');
  });

  test('theme routes animate on every platform; switch thumb is white', () {
    final theme = CupoTheme.build();
    for (final platform in TargetPlatform.values) {
      expect(
        theme.pageTransitionsTheme.builders[platform],
        isA<CupoPageTransitionsBuilder>(),
      );
    }
    final thumb = theme.switchTheme.thumbColor!
        .resolve({WidgetState.selected});
    final track = theme.switchTheme.trackColor!
        .resolve({WidgetState.selected});
    expect(thumb, Colors.white);
    expect(track, CupoColors.red);
    expect(thumb, isNot(track));
  });
}
