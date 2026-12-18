import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/app.dart';
import 'package:lamp_player/src/common/text/bundled_fonts.dart';
import 'package:lamp_player/src/features/player/lyric_source.dart';
import 'package:lamp_player/src/features/settings/equalizer_panel.dart';
import 'package:lamp_player/src/features/settings/settings_view.dart';
import 'package:lamp_player/src/features/settings/theme_controller.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/rust/api/player.dart' as rust;
import 'package:lamp_player/src/theme/app_theme.dart';
import 'package:lamp_player/src/theme/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_library.dart';

/// 设置页现在是分很多块的懒加载长列表：目标行可能还没建出来，也可能被前一步
/// 的滚动甩到视口上方。先回到顶部再往下滚，两个方向都能找到，直接
/// `ensureVisible` 对不存在的元素会抛 No element。
Future<void> reveal(WidgetTester tester, Finder finder) async {
  for (int i = 0; i < 3; i += 1) {
    await tester.drag(find.byType(SettingsView), const Offset(0, 1500));
    await tester.pumpAndSettle();
  }
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await tester.ensureVisible(finder.first);
  await tester.pumpAndSettle();
}

/// 选择胶囊当前显示的文案：胶囊里第一个 Text 就是当前值（菜单没开时）
String? _choiceLabel(WidgetTester tester, Finder pill) => tester
    .widget<Text>(find.descendant(of: pill, matching: find.byType(Text)).first)
    .data;

Widget _harness({ThemeController? controller}) {
  final Widget view = Scaffold(body: SettingsView());
  return controller == null
      ? MaterialApp(theme: AppTheme.light(AppTheme.defaultSeed), home: view)
      : ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(AppTheme.defaultSeed),
            home: view,
          ),
        );
}

void main() {
  const Size canvas = Size(900, 1400);

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('歌词与桌面歌词的字号 / 字重都能逐格调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<int> lyricSizes = <int>[];
    final List<int> lyricWeights = <int>[];
    final List<int> desktopSizes = <int>[];
    final List<int> desktopWeights = <int>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            lyricFontSize: 24,
            onLyricFontSizeChanged: lyricSizes.add,
            lyricFontWeight: 500,
            onLyricFontWeightChanged: lyricWeights.add,
            desktopLyricFontSize: 30,
            onDesktopLyricFontSizeChanged: desktopSizes.add,
            desktopLyricFontWeight: 400,
            onDesktopLyricFontWeightChanged: desktopWeights.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // − / + 点一下就提交，不必拖滑块（鼠标拖滑块在窄量程里很难对准一格）
    Future<void> bump(String key) async {
      final Finder slider = find.byKey(ValueKey<String>(key));
      await reveal(tester, slider);
      final Finder row = find
          .ancestor(of: slider, matching: find.byType(Row))
          .last;
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('增大')),
      );
      await tester.pumpAndSettle();
    }

    await bump('settings-lyric-font-size');
    expect(lyricSizes, <int>[25], reason: '字号一格 1 px');
    await bump('settings-lyric-font-weight');
    expect(lyricWeights, <int>[600], reason: '字重一格 100');
    await bump('settings-desktop-lyric-font-size');
    expect(desktopSizes, <int>[33], reason: '桌面歌词字号一格 3 px');
    await bump('settings-desktop-lyric-font-weight');
    expect(desktopWeights, <int>[500], reason: '桌面歌词字重一格 100');
  });

  testWidgets('没有 ThemeScope 时主题分段控件为只读', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_harness());
    await tester.pumpAndSettle();

    expect(find.text('跟随系统'), findsOneWidget);
    expect(find.text('浅色'), findsOneWidget);
    expect(find.text('深色'), findsOneWidget);

    final SegmentedButton<ThemeMode> bar = tester
        .widget<SegmentedButton<ThemeMode>>(
          find.byType(SegmentedButton<ThemeMode>),
        );
    expect(bar.onSelectionChanged, isNull, reason: '没有控制器时整组禁用');

    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();

    // 禁用态点了也不该有任何反应（更不会弹对话框）
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      tester
          .widget<SegmentedButton<ThemeMode>>(
            find.byType(SegmentedButton<ThemeMode>),
          )
          .selected,
      <ThemeMode>{ThemeMode.system},
    );
  });

  testWidgets('点击主题行可切换到深色并写入存储', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(_harness(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('跟随系统'), findsOneWidget);

    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();

    expect(controller.mode, ThemeMode.dark);
    expect(find.text('深色'), findsOneWidget);
    // MD3 原生分段控件只在选中段画勾
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('theme-segments')),
        matching: find.byIcon(Icons.check),
      ),
      findsOneWidget,
    );

    // 三段等分铺满：每段的中心必须落在自己那三分之一里
    final Rect bar = tester.getRect(
      find.byKey(const ValueKey<String>('theme-segments')),
    );
    expect(bar.width, greaterThan(600), reason: 'expandedInsets 应铺满可用宽度');
    final double third = bar.width / 3;
    const List<String> labels = <String>['跟随系统', '浅色', '深色'];
    for (int index = 0; index < labels.length; index += 1) {
      final double center = tester.getCenter(find.text(labels[index])).dx;
      expect(
        center,
        inInclusiveRange(
          bar.left + third * index,
          bar.left + third * (index + 1),
        ),
        reason: '第 ${index + 1} 段应落在自己那三分之一里',
      );
    }

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(ThemeController.prefsKey), 'dark');
  });

  testWidgets('应用启动时应用已保存的深色主题', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      ThemeController.prefsKey: 'dark',
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 生产路径：main() 先恢复，再把 controller 注入 LampApp
    final ThemeController controller = ThemeController();
    await controller.restore();

    await tester.pumpWidget(
      LampApp(
        themeController: controller,
        libraryRepository: FakeLibraryRepository(
          tracks: <Track>[sampleTrack(title: '夜航')],
        ),
        playbackService: FakePlaybackService(),
      ),
    );
    await tester.pumpAndSettle();

    final BuildContext context = tester.element(find.text('Lamp Player').first);
    expect(Theme.of(context).brightness, Brightness.dark);
  });

  testWidgets('独占输出行展示状态并回调开关', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> changes = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            exclusive: false,
            exclusiveActive: false,
            onExclusiveChanged: changes.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('独占输出（WASAPI）'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('settings-exclusive-switch')),
    );
    await tester.pumpAndSettle();
    expect(changes, <bool>[true]);
  });

  testWidgets('切换输出期间独占开关显示进度且不响应', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            exclusive: true,
            switchingOutput: true,
            onExclusiveChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey<String>('settings-exclusive-switch')),
      findsNothing,
      reason: '切换中显示进度而不是开关',
    );
    expect(find.text('不支持或被占用，仍走共享'), findsOneWidget);
  });

  testWidgets('流光背景开关默认开启并回调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> changes = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            flowBackground: true,
            onFlowBackgroundChanged: changes.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder toggle = find.byKey(
      const ValueKey<String>('settings-flow-background-switch'),
    );
    await reveal(tester, toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(changes, <bool>[false]);
    expect(find.text('动态流光背景'), findsOneWidget);
  });

  testWidgets('圆形封面开关默认关闭并回调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> changes = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(onCircularCoversChanged: changes.add),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder toggle = find.byKey(
      const ValueKey<String>('settings-circular-cover-switch'),
    );
    await reveal(tester, toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(changes, <bool>[true], reason: '默认关，点一下应回调开启');
    expect(find.text('圆形封面'), findsOneWidget);
  });

  testWidgets('歌词模糊 / 弹性滚动两个开关默认开启并回调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> blurChanges = <bool>[];
    final List<bool> springChanges = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            onLyricBlurChanged: blurChanges.add,
            onLyricSpringChanged: springChanges.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder blurToggle = find.byKey(
      const ValueKey<String>('settings-lyric-blur-switch'),
    );
    await reveal(tester, blurToggle);
    await tester.tap(blurToggle);
    await tester.pumpAndSettle();
    expect(blurChanges, <bool>[false], reason: '默认开，点一下应回调关闭');

    final Finder springToggle = find.byKey(
      const ValueKey<String>('settings-lyric-spring-switch'),
    );
    await reveal(tester, springToggle);
    await tester.tap(springToggle);
    await tester.pumpAndSettle();
    expect(springChanges, <bool>[false], reason: '默认开，点一下应回调关闭');

    expect(find.text('歌词模糊'), findsOneWidget);
    expect(find.text('歌词弹性滚动'), findsOneWidget);
  });

  testWidgets('桌面歌词双行打开之前译文开关不可点', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> twoLineChanges = <bool>[];
    final List<bool> translationChanges = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            onDesktopLyricTwoLinesChanged: twoLineChanges.add,
            onDesktopLyricTranslationChanged: translationChanges.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder twoLines = find.byKey(
      const ValueKey<String>('settings-desktop-lyric-two-lines'),
    );
    final Finder translation = find.byKey(
      const ValueKey<String>('settings-desktop-lyric-translation'),
    );
    await tester.scrollUntilVisible(
      twoLines,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('桌面歌词双行'), findsOneWidget);
    expect(
      tester.widget<Switch>(translation).onChanged,
      isNull,
      reason: '双行关着时译文没有意义',
    );

    await tester.tap(twoLines);
    await tester.pumpAndSettle();
    expect(twoLineChanges, <bool>[true]);

    // 真实页面里父级收到回调后会按新状态重建；这里直接给打开后的状态
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            desktopLyricTwoLines: true,
            onDesktopLyricTwoLinesChanged: twoLineChanges.add,
            onDesktopLyricTranslationChanged: translationChanges.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      translation,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<Switch>(translation).onChanged,
      isNotNull,
      reason: '双行打开后译文开关才能点',
    );
    await tester.tap(translation);
    await tester.pumpAndSettle();
    expect(translationChanges, <bool>[true], reason: '默认关，点一下应回调打开');
  });

  testWidgets('歌词来源优先级：点开弹窗用六点抓手拖动排序', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<List<LyricSource>> changes = <List<LyricSource>>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(onLyricSourceOrderChanged: changes.add),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder row = find.text('歌词来源优先级');
    await reveal(tester, row);
    await tester.pumpAndSettle();
    expect(find.text('先用同名旁载歌词，没有才用内嵌'), findsOneWidget, reason: '默认旁载优先');

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('lyric-source-dialog')),
      findsOneWidget,
    );
    expect(find.text('旁载歌词'), findsOneWidget);
    expect(find.text('内嵌歌词'), findsOneWidget);

    // 按住「内嵌」右侧的六点抓手往上拖，越过上面那条
    final Finder handle = find.descendant(
      of: find.byKey(const ValueKey<String>('lyric-source-embedded')),
      matching: find.byIcon(Icons.drag_indicator),
    );
    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(handle),
    );
    await tester.pump();
    await gesture.moveBy(const Offset(0, -40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, -60));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(changes.single, <LyricSource>[
      LyricSource.embedded,
      LyricSource.sidecar,
    ]);
    // 弹窗里也是新顺序（内嵌那行在上）
    expect(
      tester.getTopLeft(find.text('内嵌歌词')).dy,
      lessThan(tester.getTopLeft(find.text('旁载歌词')).dy),
    );

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('lyric-source-dialog')),
      findsNothing,
    );
  });

  testWidgets('关闭到托盘开关展示状态并回调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<bool> changes = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            closeToTray: true,
            onCloseToTrayChanged: changes.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('关闭窗口时留在托盘'), findsOneWidget);
    expect(find.text('点 × 只隐藏窗口'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('settings-close-to-tray-switch')),
    );
    await tester.pumpAndSettle();
    expect(changes, <bool>[false]);
  });

  testWidgets('未注入 AppLifecycle 时关闭到托盘开关禁用', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    final Switch toggle = tester.widget<Switch>(
      find.byKey(const ValueKey<String>('settings-close-to-tray-switch')),
    );
    expect(toggle.onChanged, isNull);
  });

  testWidgets('均衡器入口打开独立页面', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            eqEnabled: true,
            eqGains: List<double>.filled(10, 0),
            eqPresetName: '摇滚',
            onEqualizerChanged: (_, _, _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已开启 · 摇滚'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('eq-band-0')),
      findsNothing,
      reason: '设置页不再内嵌推子',
    );

    await tester.tap(find.text('均衡器'));
    await tester.pumpAndSettle();

    // 与正在播放页同一个弹窗：外壳是对话框，内容仍是同一块面板
    expect(
      find.byKey(const ValueKey<String>('equalizer-dialog')),
      findsOneWidget,
    );
    expect(find.byType(EqualizerPanel), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('eq-band-0')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('eq-band-9')), findsOneWidget);
  });

  testWidgets('均衡器未启用时副标题给出说明', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            eqEnabled: false,
            onEqualizerChanged: (_, _, _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('10 段均衡，可存多套'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('eq-band-0')), findsNothing);
  });

  testWidgets('配色弹窗可选预设色并写回控制器', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('配色'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('seed-card-system')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('variant-dropdown')),
      findsOneWidget,
    );

    // 选蓝色（非默认暖黄）；弹窗保持打开供继续预览
    const Color blue = Color(0xFF2196F3);
    await tester.tap(
      find.byKey(ValueKey<String>('seed-card-${blue.toARGB32()}')),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(controller.seedColor, blue);
    expect(controller.effectiveSeed, blue);

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(ThemeController.seedPrefsKey),
      blue.toARGB32().toString(),
    );
  });

  testWidgets('动态主题色是外观里的独立开关，优先于手动强调色', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    controller.updateCoverSeed(const Color(0xFFE91E63));
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    final Finder toggle = find.byKey(
      const ValueKey<String>('settings-dynamic-theme-switch'),
    );
    expect(toggle, findsOneWidget);
    expect(controller.followsCover, isFalse);

    // 打开开关：封面色生效，优先于手动强调色
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(controller.followsCover, isTrue);
    expect(controller.effectiveSeed, const Color(0xFFE91E63));
    // 强调色行要说明自己被接管了，不然用户对着手动色纳闷为什么不变
    expect(find.text('已由动态主题色接管'), findsOneWidget);

    // 配色弹窗里没有「跟随封面」卡：开关不在弹窗里
    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('seed-card-cover')), findsNothing);

    // 弹窗里选色只改存档，开关不动
    const Color blue = Color(0xFF2196F3);
    await tester.tap(
      find.byKey(ValueKey<String>('seed-card-${blue.toARGB32()}')),
    );
    await tester.pumpAndSettle();
    expect(controller.followsCover, isTrue);
    expect(
      controller.effectiveSeed,
      const Color(0xFFE91E63),
      reason: '封面色仍然优先',
    );
    expect(controller.seedColor, blue, reason: '存档已更新，关掉开关就能用');

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    // 关掉开关：立刻回到手动强调色
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(controller.followsCover, isFalse);
    expect(controller.effectiveSeed, blue);
  });

  testWidgets('自定义取色：点色轮改种子色，默认键回暖黄', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    // 自定义取色是网格里的一个格子，点开才进取色界面
    final Finder customCard = find.byKey(
      const ValueKey<String>('seed-card-custom'),
    );
    expect(customCard, findsOneWidget, reason: '笔形色卡在系统格之后');
    expect(
      find.byKey(const ValueKey<String>('custom-seed-field')),
      findsNothing,
      reason: '未点开前不展示色域方块',
    );

    await tester.tap(customCard);
    await tester.pumpAndSettle();

    final Finder field = find.byKey(
      const ValueKey<String>('custom-seed-field'),
    );
    expect(field, findsOneWidget, reason: '色域方块在独立弹窗里');
    expect(find.text('自定义颜色'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('custom-seed-hue')),
      findsOneWidget,
      reason: '色相单独一条滑杆',
    );
    expect(
      find.byKey(const ValueKey<String>('custom-seed-value')),
      findsNothing,
      reason: '明度已经在方块的纵轴上，不再单独给滑杆',
    );

    // 点方块右侧：饱和度拉满，种子色应立刻离开默认暖黄
    final Offset center = tester.getCenter(field);
    await tester.tapAt(center + const Offset(60, 0));
    await tester.pumpAndSettle();

    expect(controller.seedColor, isNotNull);
    expect(controller.seedColor, isNot(AppTheme.defaultSeed));

    // 点「默认」回到暖黄
    await tester.tap(find.byKey(const ValueKey<String>('custom-seed-reset')));
    await tester.pumpAndSettle();

    expect(controller.seedColor, AppTheme.defaultSeed);
  });

  testWidgets('动态主题色开着时，取色板选完不会被封面色拉回去', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    String hexOf(Color color) => color
        .toARGB32()
        .toRadixString(16)
        .padLeft(8, '0')
        .substring(2)
        .toUpperCase();

    final ThemeController controller = ThemeController();
    controller.updateCoverSeed(const Color(0xFFE91E63));
    await controller.setFollowCover(true);
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('seed-card-custom')));
    await tester.pumpAndSettle();

    String hexField() => tester
        .widget<TextField>(
          find.byKey(const ValueKey<String>('custom-seed-hex')),
        )
        .controller!
        .text;

    // 跟着封面时，取色板显示的是手选档（还没选过 = 默认暖黄），不是封面色
    expect(hexField(), hexOf(AppTheme.defaultSeed));
    expect(hexField(), isNot(hexOf(const Color(0xFFE91E63))));

    final Finder field = find.byKey(
      const ValueKey<String>('custom-seed-field'),
    );
    await tester.tapAt(tester.getCenter(field) + const Offset(60, 0));
    await tester.pumpAndSettle();

    final String picked = hexField();
    expect(picked, isNot(hexOf(AppTheme.defaultSeed)));
    expect(controller.seedColor, isNotNull, reason: '选中的颜色已经存进手选档');

    // 换一首：封面色换了，取色板不能跟着跳回去
    controller.updateCoverSeed(const Color(0xFF336699));
    await tester.pumpAndSettle();
    expect(hexField(), picked, reason: '取色板认手选这一档，不跟封面色走');

    // 关掉动态主题色：生效的就是刚选的那个
    await controller.setFollowCover(false);
    await tester.pumpAndSettle();
    expect(controller.effectiveSeed, controller.seedColor);
  });

  testWidgets('选中色卡上的勾用的是卡片底色，不是近黑的 surface', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.dark(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    final Finder check = find.byKey(const ValueKey<String>('seed-card-check'));
    expect(check, findsOneWidget, reason: '总有一张色卡是选中的');

    final Container badge = tester.widget<Container>(check);
    final BoxDecoration decoration = badge.decoration! as BoxDecoration;
    final Border border = decoration.border! as Border;
    final ColorScheme scheme = Theme.of(tester.element(check)).colorScheme;

    expect(
      border.top.color,
      scheme.secondaryContainer,
      reason: '这圈缝要从选中卡的底色里抠，深色下才算干净',
    );
    expect(border.top.color, isNot(scheme.surface));
  });

  testWidgets('配色与取色弹窗右上角有关闭按钮', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    // 和输出设备 / 播放队列那些弹窗一样：右上角一个关闭叉，别只能靠「完成」
    final Finder paletteClose = find.byKey(
      const ValueKey<String>('palette-close'),
    );
    expect(paletteClose, findsOneWidget);
    expect(
      tester.getCenter(paletteClose).dy,
      lessThan(tester.getCenter(find.text('配色')).dy + 4),
      reason: '叉在标题这一行',
    );

    await tester.tap(find.byKey(const ValueKey<String>('seed-card-custom')));
    await tester.pumpAndSettle();

    final Finder customClose = find.byKey(
      const ValueKey<String>('custom-seed-close'),
    );
    expect(find.text('自定义颜色'), findsOneWidget);
    expect(customClose, findsOneWidget);

    // 叉只关自己那一层：回到配色弹窗，再叉一次才整条退出
    await tester.tap(customClose);
    await tester.pumpAndSettle();
    expect(find.text('自定义颜色'), findsNothing);
    expect(find.text('配色'), findsOneWidget);

    await tester.tap(paletteClose);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('配色可切回跟随系统', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    const Color custom = Color(0xFF4CAF50);
    await controller.setSeedColor(custom);

    await tester.pumpWidget(
      ThemeScope(
        controller: controller,
        child: MaterialApp(
          theme: AppTheme.light(controller.effectiveSeed),
          home: const Scaffold(body: SettingsView()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('seed-card-system')));
    await tester.pumpAndSettle();

    expect(controller.seedColor, isNull);
    expect(controller.effectiveSeed, AppTheme.defaultSeed);

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(ThemeController.seedPrefsKey), 'system');
  });

  testWidgets('配色弹窗可切调色板风格与高对比', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ThemeScope(
        controller: controller,
        child: MaterialApp(
          theme: AppTheme.light(controller.effectiveSeed),
          home: const Scaffold(body: SettingsView()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    // 下拉切风格：即时生效，不需要关弹窗
    await tester.tap(find.byKey(const ValueKey<String>('variant-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Vibrant').last);
    await tester.pumpAndSettle();
    expect(controller.schemeVariant, DynamicSchemeVariant.vibrant);

    // 高对比开关
    await tester.tap(
      find.byKey(const ValueKey<String>('variant-high-contrast-switch')),
    );
    await tester.pumpAndSettle();
    expect(controller.highContrast, isTrue);

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(ThemeController.variantPrefsKey), 'vibrant');
    expect(prefs.getString(ThemeController.contrastPrefsKey), '1');
  });

  testWidgets('调色板风格下拉菜单跟曲目右键菜单同款圆角，不退回直角', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ThemeScope(
        controller: controller,
        child: MaterialApp(
          theme: AppTheme.light(controller.effectiveSeed),
          home: const Scaffold(body: SettingsView()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    // 仍是 DropdownButton，但菜单外观对齐曲目右键菜单的 popupMenuTheme：
    // surfaceContainerHigh 底、Radii.sm 圆角、M3 菜单那一档抬升阴影
    final DropdownButton<DynamicSchemeVariant> dropdown = tester
        .widget<DropdownButton<DynamicSchemeVariant>>(
          find.byKey(const ValueKey<String>('variant-dropdown')),
        );
    final ColorScheme scheme = AppTheme.light(controller.effectiveSeed)
        .colorScheme;
    expect(
      dropdown.borderRadius,
      BorderRadius.circular(Radii.sm),
      reason: '菜单要跟右键菜单同一个 20 圆角，默认是直角',
    );
    expect(dropdown.dropdownColor, scheme.surfaceContainerHigh);
    expect(dropdown.elevation, 3, reason: '跟 M3 右键菜单同一档阴影');

    // 触发按钮自己的水波纹也用这个 20 圆角：去掉下划线、收进同形胶囊里，
    // 悬停 / 焦点那层灰底才正好铺满胶囊，不会在文字后露出一块歪的圆角阴影
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey<String>('variant-dropdown')),
        matching: find.byType(DropdownButtonHideUnderline),
      ),
      findsOneWidget,
      reason: '下划线要藏掉，否则会在胶囊下面露出一截',
    );
    final Material pill = tester.widget<Material>(
      find
          .ancestor(
            of: find.byKey(const ValueKey<String>('variant-dropdown')),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(
      (pill.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(Radii.sm),
      reason: '胶囊圆角要和按钮水波纹的 borderRadius 同半径',
    );
    expect(pill.color, scheme.surfaceContainerHighest);
  });

  testWidgets('默认配色是跟随系统（动态取色）', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ThemeScope(
        controller: controller,
        child: MaterialApp(
          theme: AppTheme.light(controller.effectiveSeed),
          home: const Scaffold(body: SettingsView()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();

    // 首格（跟随系统）应为选中态；控制器默认 seedColor 为 null
    expect(controller.seedColor, isNull);
    expect(controller.effectiveSeed, AppTheme.defaultSeed);
  });

  testWidgets('可点击行都有 hover 高光，卡片自建 Material 托住墨水', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            onExclusiveChanged: (_) {},
            onCloseToTrayChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final String label in <String>['独占输出（WASAPI）', '关闭窗口时留在托盘', '强调色']) {
      final Finder row = find
          .ancestor(of: find.text(label), matching: find.byType(InkWell))
          .first;
      expect(
        tester.widget<InkWell>(row).hoverColor,
        isNotNull,
        reason: '「$label」悬停时应能看到高光',
      );
    }

    // 最近的 Material 必须是卡片本身，否则水波纹会被卡片底色盖住
    final Finder rowInk = find
        .ancestor(of: find.text('独占输出（WASAPI）'), matching: find.byType(InkWell))
        .first;
    final Material card = tester.widget<Material>(
      find.ancestor(of: rowInk, matching: find.byType(Material)).first,
    );
    expect(card.clipBehavior, Clip.antiAlias);
  });
  testWidgets('输出设备、ReplayGain 与淡变设置回调', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<int> devicePicks = <int>[];
    final List<bool> gainPicks = <bool>[];
    final List<double> fades = <double>[];
    final List<bool> fadeSwitches = <bool>[];
    final List<bool> fadeToggles = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            devices: const <rust.PlayerDevice>[
              rust.PlayerDevice(index: 1, name: '扬声器', isDefault: true),
              rust.PlayerDevice(index: 2, name: '耳机', isDefault: false),
            ],
            outputDevice: -1,
            onOutputDeviceChanged: devicePicks.add,
            replayGain: false,
            onReplayGainChanged: gainPicks.add,
            crossfadeEnabled: true,
            crossfadeSeconds: 2,
            onCrossfadeEnabledChanged: fadeSwitches.add,
            onCrossfadeChanged: fades.add,
            volumeFade: true,
            onVolumeFadeChanged: fadeToggles.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 输出设备：默认项之外还能选枚举到的设备
    final Finder deviceRow = find.byKey(
      const ValueKey<String>('settings-output-device'),
    );
    await reveal(tester, deviceRow);
    await tester.pumpAndSettle();
    await tester.tap(deviceRow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('耳机').last);
    await tester.pumpAndSettle();
    expect(devicePicks, <int>[2]);

    // ReplayGain 开关
    final Finder gainSwitch = find.byKey(
      const ValueKey<String>('settings-replay-gain-switch'),
    );
    await reveal(tester, gainSwitch);
    await tester.pumpAndSettle();
    await tester.tap(gainSwitch);
    await tester.pumpAndSettle();
    expect(gainPicks, <bool>[true]);

    // 淡变时长：滑块 0.2–8 秒，一格 0.1 秒
    final Finder fadeSlider = find.byKey(
      const ValueKey<String>('settings-crossfade'),
    );
    await reveal(tester, fadeSlider);
    final Slider slider = tester.widget<Slider>(fadeSlider);
    expect(slider.min, 0.2);
    expect(slider.max, 8);
    expect(slider.divisions, isNull, reason: '格子太多时不画刻度点');
    // 拖动只更新本地预览，松手才回调
    slider.onChanged!(3.4);
    await tester.pumpAndSettle();
    expect(fades, isEmpty, reason: '拖动过程中不下发');
    slider.onChangeEnd!(3.4);
    await tester.pumpAndSettle();
    expect(fades, <double>[3.4], reason: '松手吸附到 0.1 秒的格点');

    // 淡变开关（默认开，这里点一下关掉）
    final Finder fadeSwitch = find.byKey(
      const ValueKey<String>('settings-crossfade-switch'),
    );
    await reveal(tester, fadeSwitch);
    await tester.pumpAndSettle();
    await tester.tap(fadeSwitch);
    await tester.pumpAndSettle();
    expect(fadeSwitches, <bool>[false]);

    // 音量过渡开关（默认开，这里点一下关掉）
    final Finder volumeFadeSwitch = find.byKey(
      const ValueKey<String>('settings-volume-fade-switch'),
    );
    await reveal(tester, volumeFadeSwitch);
    await tester.pumpAndSettle();
    await tester.tap(volumeFadeSwitch);
    await tester.pumpAndSettle();
    expect(fadeToggles, <bool>[false]);
  });

  testWidgets('ReplayGain 参考响度与峰值类型可选，关掉开关时禁用', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<double> references = <double>[];
    final List<bool> peaks = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            replayGain: true,
            replayGainReference: -18,
            onReplayGainReferenceChanged: references.add,
            replayGainTruePeak: false,
            onReplayGainTruePeakChanged: peaks.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 参考响度：三档都能选，默认 -18
    final Finder referenceRow = find.byKey(
      const ValueKey<String>('settings-replay-gain-reference'),
    );
    await reveal(tester, referenceRow);
    expect(_choiceLabel(tester, referenceRow), '-18 LUFS');
    await tester.tap(referenceRow);
    await tester.pumpAndSettle();
    // 菜单从胶囊左缘右开：这样面板右缘落在胶囊右缘附近，不会被挤去顶窗口右边
    final MenuAnchor anchor = tester.widget<MenuAnchor>(
      find.ancestor(of: referenceRow, matching: find.byType(MenuAnchor)),
    );
    expect(anchor.style?.alignment, AlignmentDirectional.bottomStart);
    await tester.tap(find.text('-14 LUFS').last);
    await tester.pumpAndSettle();
    expect(references, <double>[-14]);

    // 峰值类型：默认采样峰值，可切真实峰值
    final Finder peakRow = find.byKey(
      const ValueKey<String>('settings-replay-gain-peak'),
    );
    await reveal(tester, peakRow);
    expect(_choiceLabel(tester, peakRow), '采样峰值');
    await tester.tap(peakRow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('真实峰值').last);
    await tester.pumpAndSettle();
    expect(peaks, <bool>[true]);
  });

  testWidgets('ReplayGain 关掉时参考响度与峰值类型不可改', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            replayGain: false,
            onReplayGainReferenceChanged: (_) {},
            onReplayGainTruePeakChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder referenceRow = find.byKey(
      const ValueKey<String>('settings-replay-gain-reference'),
    );
    await reveal(tester, referenceRow);
    expect(tester.widget<InkWell>(referenceRow).onTap, isNull);
  });

  testWidgets('自定义取色：弹窗按内容收紧，拖动中不重算主题', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('seed-card-custom')));
    await tester.pumpAndSettle();

    // AlertDialog 的 content 是有界高度：Column 一旦用 max 就会把弹窗撑满，
    // 中间留一大片空白。取色弹窗及时生效，底部不该再有一行「完成」
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('custom-seed-dialog')),
        matching: find.text('完成'),
      ),
      findsNothing,
      reason: '改动即时生效，不需要「完成」键',
    );

    // 拖动中不推主题：每次 setSeedColor 都会触发 200ms 主题过渡动画，
    // 连续推等于让动画永不结束、整棵树每帧插值重建
    int notifies = 0;
    controller.addListener(() => notifies += 1);

    final Offset center = tester.getCenter(
      find.byKey(const ValueKey<String>('custom-seed-field')),
    );
    final TestGesture drag = await tester.startGesture(
      center + const Offset(40, 0),
    );
    for (int step = 0; step < 8; step += 1) {
      await drag.moveBy(const Offset(4, -4));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(notifies, 0, reason: '拖动过程中一次都不该重算主题');

    // 松手才提交，整段拖动只产生一次主题重建
    await drag.up();
    await tester.pumpAndSettle();
    expect(notifies, 1, reason: '松手提交一次');
    expect(controller.seedColor, isNotNull);
  });

  testWidgets('二维色域方块：左上近白、右下近黑，横向就是饱和度', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('seed-card-custom')));
    await tester.pumpAndSettle();

    final Rect field = tester.getRect(
      find.byKey(const ValueKey<String>('custom-seed-field')),
    );
    expect(field.width, greaterThan(200), reason: '方块应该横满弹窗');
    expect(field.height, greaterThan(100));

    int channel(Color color, int shift) => (color.toARGB32() >> shift) & 0xFF;
    bool nearWhite(Color color) =>
        channel(color, 16) > 235 &&
        channel(color, 8) > 235 &&
        channel(color, 0) > 235;
    bool nearBlack(Color color) =>
        channel(color, 16) < 20 &&
        channel(color, 8) < 20 &&
        channel(color, 0) < 20;

    // 左上角：饱和度 0、明度 1 → 白
    await tester.tapAt(field.topLeft + const Offset(2, 2));
    await tester.pumpAndSettle();
    expect(nearWhite(controller.seedColor!), isTrue, reason: '左上应是白');

    // 右下角：饱和度 1、明度 0 → 黑
    await tester.tapAt(field.bottomRight - const Offset(2, 2));
    await tester.pumpAndSettle();
    expect(nearBlack(controller.seedColor!), isTrue, reason: '右下应是黑');

    // 同一行（明度相同）里横向往右：最小通道被压下去 = 饱和度在涨
    List<int> channels(Color color) => <int>[
      (color.toARGB32() >> 16) & 0xFF,
      (color.toARGB32() >> 8) & 0xFF,
      color.toARGB32() & 0xFF,
    ];
    int brightest(Color color) =>
        channels(color).reduce((int a, int b) => a > b ? a : b);
    int darkest(Color color) =>
        channels(color).reduce((int a, int b) => a < b ? a : b);

    await tester.tapAt(
      Offset(field.left + field.width * 0.15, field.center.dy),
    );
    await tester.pumpAndSettle();
    final Color pale = controller.seedColor!;

    await tester.tapAt(Offset(field.left + field.width * 0.9, field.center.dy));
    await tester.pumpAndSettle();
    final Color vivid = controller.seedColor!;

    expect(
      (brightest(vivid) - brightest(pale)).abs(),
      lessThan(30),
      reason: '同一行明度不该变',
    );
    expect(
      darkest(vivid),
      lessThan(darkest(pale) - 40),
      reason: '越靠右越浓，最小通道该被压下去',
    );
  });

  testWidgets('自定义取色：十六进制输入可应用，非法码只染红边框', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, Widget? child) => ThemeScope(
          controller: controller,
          child: MaterialApp(
            theme: AppTheme.light(controller.effectiveSeed),
            home: child,
          ),
        ),
        child: const Scaffold(body: SettingsView()),
      ),
    );
    await tester.pumpAndSettle();

    await reveal(tester, find.text('强调色'));
    await tester.tap(find.text('强调色'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('seed-card-custom')));
    await tester.pumpAndSettle();

    final Finder hex = find.byKey(const ValueKey<String>('custom-seed-hex'));

    // 不带 # 也认
    await tester.enterText(hex, '1E88E5');
    await tester.pumpAndSettle();
    expect(controller.seedColor, const Color(0xFF1E88E5));

    // 三位简写展开
    await tester.enterText(hex, '#f00');
    await tester.pumpAndSettle();
    expect(controller.seedColor, const Color(0xFFFF0000));

    // 输全了输入框会回显完整值（未聚焦时才回写，这里先移开焦点）
    await tester.enterText(hex, '0A0B0C');
    await tester.pumpAndSettle();
    expect(controller.seedColor, const Color(0xFF0A0B0C));

    // 非法：不改变种子色，也不该崩
    await tester.enterText(hex, '12345');
    await tester.pumpAndSettle();
    expect(controller.seedColor, const Color(0xFF0A0B0C));
  });

  testWidgets('底部留白按播放岛高度传入，关于一栏能滚出播放岛', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: const Scaffold(
          body: SettingsView(
            // 曲库页传的就是 PlayerBar.occupiedHeight + 8
            bottomPadding: 116,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final ListView list = tester.widget<ListView>(find.byType(ListView).first);
    // 右侧不留滚动条槽：桌面滚动条浮在视口右缘，留空会让整页左右不对称
    expect(list.padding, const EdgeInsets.only(top: 4, bottom: 116));

    // 滚到底：最后一块「关于」要落在播放岛上方，而不是被压住
    await tester.drag(find.byType(ListView).first, const Offset(0, -4000));
    await tester.pumpAndSettle();
    final Rect about = tester.getRect(find.text('关于'));
    expect(
      about.bottom,
      lessThan(
        tester.view.physicalSize.height / tester.view.devicePixelRatio - 108,
      ),
    );
  });

  testWidgets('歌词字体行点开弹窗后可选，选择来自本机字体（读不到时用内置表兜底）', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<String> picks = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            lyricFont: 'SimSun',
            onLyricFontChanged: picks.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder row = find.byKey(
      const ValueKey<String>('settings-lyric-font'),
    );
    await reveal(tester, row);
    await tester.pumpAndSettle();
    // 当前值显示成中文名，不是字体族名
    expect(find.text('宋体'), findsWidgets);

    await tester.tap(row);
    await tester.pumpAndSettle();
    // 弹窗里能搜，按族名或中文名都行
    expect(find.text('选择字体'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey<String>('font-picker-search')),
      '楷',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('font-choice-KaiTi')));
    await tester.pumpAndSettle();

    expect(picks, <String>['KaiTi'], reason: '回报的是字体族名，不是中文名');
  });

  testWidgets('打包字体注册后，字体弹窗里出现 MiSans', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    registeredBundledFamilies.addAll(
      kMiSansFaces.map((BundledFontFace face) => face.family),
    );
    addTearDown(registeredBundledFamilies.clear);

    final List<String> picks = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            lyricFont: 'MiSans',
            onLyricFontChanged: picks.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder row = find.byKey(
      const ValueKey<String>('settings-lyric-font'),
    );
    await reveal(tester, row);
    await tester.pumpAndSettle();

    // 选中随包字体时，胶囊写字体名，副标题只讲影响范围（出处放「关于」弹窗）
    expect(find.text('MiSans'), findsWidgets);
    expect(find.text('只影响歌词，界面字体不变'), findsWidgets);
    expect(find.textContaining('知识产权许可协议'), findsNothing);

    await tester.tap(row);
    await tester.pumpAndSettle();
    // 只发常规一款，列表里就该只有一个 MiSans（不是四款字重）
    final Finder item = find.byKey(
      const ValueKey<String>('font-choice-MiSans'),
    );
    expect(item, findsOneWidget);
    final Text text = tester.widget<Text>(
      find.descendant(of: item, matching: find.byType(Text)),
    );
    // 每一项用它代表的字体画，选之前就能看出字形
    expect(text.style?.fontFamily, kMiSansFaces.first.family);

    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(picks, <String>['MiSans']);
  });

  testWidgets('存档里留着已下线的字重别名时，行里显示归一后的 MiSans 而不是原样英文', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    registeredBundledFamilies.add('MiSans');
    addTearDown(registeredBundledFamilies.clear);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            lyricFont: 'MiSans Bold',
            onLyricFontChanged: (String _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder row = find.byKey(
      const ValueKey<String>('settings-lyric-font'),
    );
    await reveal(tester, row);
    await tester.pumpAndSettle();
    // 旧字重别名不该让行里冒出一个对不上的英文家族名
    expect(find.text('MiSans Bold'), findsNothing);
    expect(find.text('MiSans'), findsWidgets);
  });

  testWidgets('两行字体都在外观区、紧挨着，窄窗口里胶囊也留在视口内', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(AppTheme.defaultSeed),
        home: Scaffold(
          body: SettingsView(
            lyricFont: 'SimSun',
            onLyricFontChanged: (String _) {},
            onInterfaceFontChanged: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder interfacePill = find.byKey(
      const ValueKey<String>('settings-interface-font'),
    );
    final Finder lyricPill = find.byKey(
      const ValueKey<String>('settings-lyric-font'),
    );
    await tester.scrollUntilVisible(
      interfacePill,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    final Rect interfaceRect = tester.getRect(interfacePill);
    final Rect lyricRect = tester.getRect(lyricPill);
    // 两行同一张外观卡里、上下相邻
    expect(lyricRect.top - interfaceRect.bottom, lessThan(40));
    // 胶囊完整落在视口里（窄窗口不该被右缘切掉）
    expect(interfaceRect.right, lessThanOrEqualTo(900));
    expect(lyricRect.right, lessThanOrEqualTo(900));
    expect(tester.takeException(), isNull);
  });

  testWidgets('界面字体行可切换：改的是主题控制器，不是歌词字体', (WidgetTester tester) async {
    tester.view.physicalSize = canvas;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ThemeController controller = ThemeController();
    final List<String> lyricPicks = <String>[];
    int interfaceNotices = 0;
    await tester.pumpWidget(
      ThemeScope(
        controller: controller,
        child: MaterialApp(
          theme: AppTheme.light(AppTheme.defaultSeed),
          home: Scaffold(
            body: SettingsView(
              lyricFont: '',
              onLyricFontChanged: lyricPicks.add,
              onInterfaceFontChanged: () => interfaceNotices++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder row = find.byKey(
      const ValueKey<String>('settings-interface-font'),
    );
    await reveal(tester, row);
    await tester.pumpAndSettle();
    expect(find.text('默认（微软雅黑 Light）'), findsWidgets);

    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('font-choice-SimSun')));
    await tester.pumpAndSettle();

    expect(controller.fontFamily, 'SimSun');
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(ThemeController.fontPrefsKey), 'SimSun');
    // 换完要通知曲库页把新字体重推给桌面歌词
    expect(interfaceNotices, 1);
    // 界面字体与歌词字体是两件事，不能串台
    expect(lyricPicks, isEmpty);
  });
}
