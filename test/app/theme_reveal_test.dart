import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/theme_reveal.dart';
import 'package:lamp_player/src/features/settings/theme_controller.dart';
import 'package:lamp_player/src/theme/app_theme.dart';

/// 搭一个最小外壳：MaterialApp + 圆形揭示，主题由控制器驱动
Future<void> pumpShell(WidgetTester tester, ThemeController controller) async {
  await tester.pumpWidget(
    ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? child) => MaterialApp(
        theme: AppTheme.light(controller.effectiveSeed),
        darkTheme: AppTheme.dark(controller.effectiveSeed),
        themeMode: controller.mode,
        // 与生产一致：主题一帧切完，扩散交给 ThemeReveal。
        // 开着 MaterialApp 自带的过渡时明暗是半程才翻的，测不到真实时序。
        themeAnimationStyle: AnimationStyle.noAnimation,
        builder: (BuildContext context, Widget? child) =>
            ThemeReveal(child: child ?? const SizedBox.shrink()),
        home: const Scaffold(body: Center(child: Text('内容'))),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

ThemeRevealPainter painterOf(WidgetTester tester) =>
    tester.widget<CustomPaint>(find.byKey(ThemeReveal.overlayKey)).painter!
        as ThemeRevealPainter;

ThemeFadePainter fadePainterOf(WidgetTester tester) =>
    tester.widget<CustomPaint>(find.byKey(ThemeReveal.fadeKey)).painter!
        as ThemeFadePainter;

void main() {
  testWidgets('切深浅色时从圆里露出新主题，铺满后移除', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);

    expect(
      find.byKey(ThemeReveal.overlayKey),
      findsNothing,
      reason: '首帧没有旧画面可画',
    );

    unawaited(controller.setMode(ThemeMode.dark));
    await tester.pump();

    expect(find.byKey(ThemeReveal.overlayKey), findsOneWidget);
    expect(painterOf(tester).progress.value, 0.0, reason: '从圆心为起点开始铺');
    // 新主题在同一帧就生效了：盖着的只是视觉上的圆，不是延迟切换
    expect(
      Theme.of(tester.element(find.text('内容'))).brightness,
      Brightness.dark,
    );

    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(ThemeReveal.overlayKey), findsOneWidget);
    final double mid = painterOf(tester).progress.value;
    expect(mid, greaterThan(0.0));
    expect(mid, lessThan(1.0), reason: '半程应该扩到一半左右');

    await tester.pumpAndSettle();
    expect(find.byKey(ThemeReveal.overlayKey), findsNothing, reason: '铺满后要移除');
  });

  testWidgets('扩散圆心取自最后一次点击的位置', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);

    await tester.tapAt(const Offset(120, 300));
    await tester.pump();

    unawaited(controller.setMode(ThemeMode.dark));
    await tester.pump();

    expect(painterOf(tester).origin, const Offset(120, 300));
  });

  testWidgets('没点过（例如系统切换）时以窗口中心为圆心', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);

    unawaited(controller.setMode(ThemeMode.dark));
    await tester.pump();

    expect(painterOf(tester).origin, isNull, reason: '由绘制器取窗口中心兜底');
  });

  testWidgets('只换强调色（明暗不变）不触发扩散', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);

    unawaited(controller.setSeedColor(const Color(0xFF2196F3)));
    await tester.pump();

    expect(
      find.byKey(ThemeReveal.overlayKey),
      findsNothing,
      reason: '强调色变化按原样瞬时切换；「跟随封面」每换一首歌都会走这条路',
    );
  });

  testWidgets('换歌换色带一层淡出：新配色同帧生效，旧画面淡完就撤', (
    WidgetTester tester,
  ) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);
    unawaited(controller.setFollowCover(true));
    await tester.pumpAndSettle();

    const Color seed = Color(0xFF4CAF50);
    controller.updateCoverSeed(seed, fade: true);
    await tester.pump();

    expect(find.byKey(ThemeReveal.fadeKey), findsOneWidget);
    expect(find.byKey(ThemeReveal.overlayKey), findsNothing, reason: '换色不扩散');
    expect(
      Theme.of(tester.element(find.text('内容'))).colorScheme.primary,
      AppTheme.light(seed).colorScheme.primary,
      reason: '配色同一帧就换好，淡出只是盖在上面的旧画面',
    );
    expect(fadePainterOf(tester).progress.value, 0.0);

    await tester.pump(const Duration(milliseconds: 110));
    final double mid = fadePainterOf(tester).progress.value;
    expect(mid, greaterThan(0.0));
    expect(mid, lessThan(1.0));

    await tester.pumpAndSettle();
    expect(find.byKey(ThemeReveal.fadeKey), findsNothing, reason: '淡完要撤掉');
  });

  testWidgets('淡出途中切深浅色：淡出让位给扩散', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);
    unawaited(controller.setFollowCover(true));
    await tester.pumpAndSettle();

    controller.updateCoverSeed(const Color(0xFF2196F3), fade: true);
    await tester.pump();
    expect(find.byKey(ThemeReveal.fadeKey), findsOneWidget);

    unawaited(controller.setMode(ThemeMode.dark));
    await tester.pump();

    expect(find.byKey(ThemeReveal.fadeKey), findsNothing, reason: '两套过场不同时来');
    expect(find.byKey(ThemeReveal.overlayKey), findsOneWidget);
  });

  testWidgets('没有申请就不淡出（设置里换强调色照旧瞬时）', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);
    unawaited(controller.setFollowCover(true));
    await tester.pumpAndSettle();

    controller.updateCoverSeed(const Color(0xFFE91E63));
    await tester.pump();

    expect(find.byKey(ThemeReveal.fadeKey), findsNothing);
    expect(
      Theme.of(tester.element(find.text('内容'))).colorScheme.primary,
      AppTheme.light(const Color(0xFFE91E63)).colorScheme.primary,
    );
  });

  testWidgets('扩散途中再切一次：这一下丢掉，圆不能被剪断', (WidgetTester tester) async {
    final ThemeController controller = ThemeController(
      initialMode: ThemeMode.light,
    );
    addTearDown(controller.dispose);
    await pumpShell(tester, controller);

    unawaited(controller.setMode(ThemeMode.dark));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(ThemeReveal.overlayKey), findsOneWidget);
    final double before = painterOf(tester).progress.value;

    // 圆才扩到一半又点了一次深浅色：不能把这一圈剪断（剪断等于屏幕直接跳到
    // 最终配色，比没有动画还难看），直接把这一下丢掉，让它铺完
    unawaited(controller.setMode(ThemeMode.light));
    await tester.pump();

    expect(controller.mode, ThemeMode.dark, reason: '第二下不生效');
    expect(
      find.byKey(ThemeReveal.overlayKey),
      findsOneWidget,
      reason: '圆还在，没被收掉',
    );
    expect(
      painterOf(tester).progress.value,
      greaterThanOrEqualTo(before),
      reason: '进度只往前走，不能跳回',
    );
    expect(
      Theme.of(tester.element(find.text('内容'))).brightness,
      Brightness.dark,
    );

    await tester.pumpAndSettle();
    expect(find.byKey(ThemeReveal.overlayKey), findsNothing, reason: '铺完照样收掉');

    // 走完之后再点就正常生效（门只在揭示期间关着）
    expect(ThemeReveal.isRevealing, isFalse);
    unawaited(controller.setMode(ThemeMode.light));
    await tester.pump();
    expect(controller.mode, ThemeMode.light);
    expect(find.byKey(ThemeReveal.overlayKey), findsOneWidget);
  });
}

