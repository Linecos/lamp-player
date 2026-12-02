import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/title_bar.dart';
import 'package:lamp_player/src/app/window_controls.dart';
import 'package:lamp_player/src/features/library/widgets/library_rail.dart';
import 'package:lamp_player/src/rust/api/model.dart';

import '../../support/fake_library.dart';
import '../../support/page_harness.dart';

class _RecordingWindowControls implements WindowControls {
  int dragCalls = 0;
  int toggleCalls = 0;

  @override
  Future<bool> isMaximized() async => false;

  @override
  Stream<bool> get maximizeChanges => const Stream<bool>.empty();

  @override
  Future<void> minimize() async {}

  @override
  Future<bool> toggleMaximize() async {
    toggleCalls += 1;
    return true;
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> startDragging() async {
    dragCalls += 1;
  }

  @override
  Future<void> setTitle(String title) async {
    titles.add(title);
  }

  /// 设过的窗口标题（任务栏悬停卡片的抬头）
  final List<String> titles = <String>[];
}

void main() {
  testWidgets('侧边导航可收起与展开', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    await tester.tap(find.byTooltip('收起导航栏'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('展开导航栏'), findsOneWidget);
    expect(find.byIcon(Icons.menu), findsOneWidget);

    await tester.tap(find.byTooltip('展开导航栏'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.menu_open), findsOneWidget);
  });

  testWidgets('搜索在顶栏内，空白处可拖动窗口', (WidgetTester tester) async {
    final _RecordingWindowControls controls = _RecordingWindowControls();
    await pumpLibrary(tester, tracks: twoTracks(), windowControls: controls);

    final Rect searchRect = tester.getRect(find.byType(TextField));
    expect(searchRect.bottom, lessThanOrEqualTo(LampTitleBar.height));

    final GestureDetector drag = tester.widget<GestureDetector>(
      find.byKey(const ValueKey<String>('library-window-drag')),
    );
    drag.onPanStart?.call(DragStartDetails());
    drag.onDoubleTap?.call();
    await tester.pump();

    expect(controls.dragCalls, 1);
    expect(controls.toggleCalls, 1);
  });

  testWidgets('顶栏品牌区可拖动窗口', (WidgetTester tester) async {
    final _RecordingWindowControls controls = _RecordingWindowControls();
    await pumpLibrary(tester, tracks: twoTracks(), windowControls: controls);

    await tester.drag(
      find.byKey(const ValueKey<String>('app-brand-mark')),
      const Offset(40, 0),
    );
    await tester.pumpAndSettle();

    expect(controls.dragCalls, greaterThan(0));
  });

  testWidgets('应用图标与名称在顶部通栏里，侧栏是留缝的卡片', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());
    final Finder rail = find.byType(LibraryRail);

    // 侧栏不再画到窗口顶部：顶部让给通栏，两者之间留一条缝
    expect(
      tester.getTopLeft(rail).dy,
      LampTitleBar.height + LibraryRail.islandGap,
      reason: '侧栏是浮在底色上的卡片，不再顶到窗口上边',
    );
    expect(
      find.descendant(of: rail, matching: find.text('Lamp Player')),
      findsNothing,
      reason: '品牌已挪到顶栏，不再属于侧栏',
    );

    expect(find.text('Lamp Player'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('app-brand-mark')),
      findsOneWidget,
    );
    final Offset brandCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('app-brand-mark')),
    );
    expect(brandCenter.dy, lessThan(LampTitleBar.height), reason: '品牌应落在通栏内');

    final Rect brandRect = tester.getRect(find.text('Lamp Player'));
    expect(brandRect.top, greaterThanOrEqualTo(0));
    expect(
      brandRect.bottom,
      lessThanOrEqualTo(LampTitleBar.height),
      reason: '品牌名应落在通栏高度内',
    );
  });

  testWidgets('侧边栏收起有宽度过渡动画', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());
    final Finder rail = find.byType(LibraryRail);
    expect(tester.getSize(rail).width, LibraryRail.expandedWidth);

    await tester.tap(find.byTooltip('收起导航栏'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final double midWidth = tester.getSize(rail).width;
    expect(midWidth, greaterThan(LibraryRail.collapsedWidth));
    expect(midWidth, lessThan(LibraryRail.expandedWidth));

    await tester.pumpAndSettle();
    expect(tester.getSize(rail).width, LibraryRail.collapsedWidth);
  });

  testWidgets('切换分区是淡入 + 轻微上浮，不是硬切', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('设置')),
    );
    // tap 之后的那一帧才在 post-frame 里启动过渡
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    final Finder fade = find.byKey(const ValueKey<String>('section-fade'));
    final double early = tester.widget<FadeTransition>(fade).opacity.value;
    expect(early, lessThan(1), reason: '第一帧就该是正在淡入的半透明');
    expect(
      early,
      greaterThanOrEqualTo(0.3),
      reason: '起点不能是全透明：那样会先闪一下空背景，比没有动画更突兀',
    );

    await tester.pump(const Duration(milliseconds: 60));
    final double later = tester.widget<FadeTransition>(fade).opacity.value;
    expect(later, greaterThan(early), reason: '要逐帧变清楚');

    await tester.pumpAndSettle();
    expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
  });

  testWidgets('分区快照最多保活 3 个，逛远了丢最早的那份', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    Future<void> open(String label) async {
      await tester.tap(
        find.descendant(
          of: find.byType(LibraryRail),
          matching: find.text(label),
        ),
      );
      await tester.pumpAndSettle();
    }

    // 依次把 5 个分区逛一遍；每份快照都是一整棵列表（含封面 Image）
    for (final String label in <String>['专辑', '艺术家', '歌单', '收藏', '历史']) {
      await open(label);
    }

    // 分区宿主只把「保留下来的」放进树里：当前分区 + 最多 3 个保活快照
    final Finder kept = find.byWidgetPredicate(
      (Widget widget) =>
          widget is Offstage && widget.key is ValueKey<LibrarySection>,
    );
    expect(
      kept.evaluate().length,
      lessThanOrEqualTo(4),
      reason: '访问过的分区不能无限保活（每个都挂着一整棵列表与封面）',
    );

    // 被丢掉的音乐分区切回来要能正常重建
    await open('音乐');
    expect(find.text('夜航'), findsWidgets);
    expect(find.text('潮汐'), findsWidgets);
  });

  testWidgets('收起侧边栏后只显示图标，并与折叠按钮对齐', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    await tester.tap(find.byTooltip('收起导航栏'));
    await tester.pumpAndSettle();

    final Finder rail = find.byType(LibraryRail);
    expect(
      tester.getSize(rail).width,
      LibraryRail.collapsedWidth,
      reason: '收起后应收窄到图标宽度',
    );
    for (final String label in <String>[
      '音乐',
      '歌单',
      '历史',
      '收藏',
      '艺术家',
      '专辑',
      '设置',
    ]) {
      expect(
        find.descendant(of: rail, matching: find.text(label)),
        findsNothing,
        reason: '收起后不应再显示「$label」',
      );
    }

    // 品牌已挪到顶栏：侧栏收起 / 展开都不影响它
    expect(find.text('Lamp Player'), findsOneWidget, reason: '品牌在顶栏，不跟着侧栏收起');

    final Offset toggleCenter = tester.getCenter(find.byTooltip('展开导航栏'));
    final Offset musicCenter = tester.getCenter(
      find.descendant(of: rail, matching: find.byIcon(Icons.music_note)),
    );
    expect(musicCenter.dx, closeTo(toggleCenter.dx, 0.01), reason: '应在同一中轴');
  });

  testWidgets('切到歌单 / 历史时侧栏图标换成实心状态', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());
    final Finder rail = find.byType(LibraryRail);

    // 初始停在「音乐」：歌单 / 历史都是线性图标
    expect(
      find.descendant(
        of: rail,
        matching: find.byIcon(Icons.playlist_play_outlined),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: rail, matching: find.byIcon(Icons.access_time)),
      findsOneWidget,
    );

    await tester.tap(find.descendant(of: rail, matching: find.text('歌单')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: rail, matching: find.byIcon(Icons.playlist_play)),
      findsOneWidget,
      reason: '选中歌单后应换成实心图标',
    );
    expect(
      find.descendant(
        of: rail,
        matching: find.byIcon(Icons.playlist_play_outlined),
      ),
      findsNothing,
    );

    await tester.tap(find.descendant(of: rail, matching: find.text('历史')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: rail,
        matching: find.byIcon(Icons.access_time_filled),
      ),
      findsOneWidget,
      reason: '选中历史后应换成实心时钟',
    );
    expect(
      find.descendant(of: rail, matching: find.byIcon(Icons.access_time)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: rail,
        matching: find.byIcon(Icons.playlist_play_outlined),
      ),
      findsOneWidget,
      reason: '离开歌单后应恢复线性图标',
    );
  });

  testWidgets('点击侧边栏切换分区只做淡入，旧内容立即移除', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());
    expect(find.text('2 首音乐'), findsOneWidget);

    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('设置')),
    );
    // 第一帧只换侧栏高亮，内容切换在下一帧
    await tester.pump();
    expect(find.text('2 首音乐'), findsOneWidget, reason: '这一帧内容还没换');

    await tester.pump(const Duration(milliseconds: 80));

    // 交叉淡变会让两份全屏列表同时布局绘制（切换必掉帧），
    // 所以旧分区立即移除、只让新分区淡入
    expect(find.text('2 首音乐'), findsNothing, reason: '旧分区应立即移除');
    expect(
      find.byKey(const ValueKey<String>('settings-exclusive-switch')),
      findsOneWidget,
      reason: '新分区应已挂载',
    );

    await tester.pumpAndSettle();
    expect(find.text('2 首音乐'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('settings-exclusive-switch')),
      findsOneWidget,
    );
  });

  testWidgets('从详情点击当前分区返回列表也有过渡', (WidgetTester tester) async {
    await pumpLibrary(
      tester,
      tracks: <Track>[
        ...twoTracks(),
        sampleTrack(title: '灯下', artist: '林间电台', album: '夜之专辑'),
      ],
    );
    await tester.tap(find.byIcon(Icons.person_outline));
    await tester.pumpAndSettle();
    // 卡片宽度固定 220、艺术家卡高 289：名字可能压在播放岛底下，
    // 改点卡片顶部（InkWell 覆盖整张卡）
    final Rect artistCard = tester.getRect(
      find
          .ancestor(of: find.text('林间电台'), matching: find.byType(InkWell))
          .first,
    );
    await tester.tapAt(Offset(artistCard.center.dx, artistCard.top + 24));
    await tester.pumpAndSettle();
    // 头部那两个数既是统计也是视图切换入口
    expect(find.text('2 首歌曲'), findsOneWidget);
    expect(find.text('1 张专辑'), findsOneWidget);

    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('艺术家')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    // 180ms 过渡中：详情在淡出、列表已经淡入（和点侧栏切分区时看到的一致）
    expect(find.text('2 首歌曲'), findsOneWidget, reason: '详情正在淡出');
    expect(find.text('2 位艺术家'), findsOneWidget, reason: '列表已挂载');

    await tester.pumpAndSettle();
    expect(find.text('2 首歌曲'), findsNothing, reason: '过渡结束详情被丢掉');
    expect(find.text('2 位艺术家'), findsOneWidget);
  });

  testWidgets('切分区时选中背景滑过去，不是一块熄一块亮', (WidgetTester tester) async {
    await pumpLibrary(tester);
    final Finder indicator = find.byKey(
      const ValueKey<String>('rail-indicator'),
    );
    expect(indicator, findsOneWidget);

    // 量中心而不是上沿：胶囊移动时会被拉长一点（速度越大越长），上沿跟着抖
    final double start = tester.getCenter(indicator).dy;
    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('设置')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    // 半程：胶囊在两个条目之间，既不还停在原处，也还没到终点
    final double mid = tester.getCenter(indicator).dy;
    expect(mid, greaterThan(start), reason: '已经开始往下走');
    expect(mid, lessThan(start + 7 * 58), reason: '80ms 时还在路上，不是瞬移到位');

    await tester.pumpAndSettle();
    expect(
      tester.getCenter(indicator).dy,
      closeTo(start + 7 * 58, 0.5),
      reason: '最后停在「设置」那一项上（第 8 项，行距 58）',
    );
  });

  testWidgets('主线程卡一帧时，选中背景也不会瞬移到终点', (WidgetTester tester) async {
    await pumpLibrary(tester);
    final Finder indicator = find.byKey(
      const ValueKey<String>('rail-indicator'),
    );
    final double start = tester.getCenter(indicator).dy;

    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('歌单')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final double before = tester.getCenter(indicator).dy;

    // 主线程被占住 120ms（切分区要建整屏子树、还要同步查库）：弹簧按帧时间戳
    // 推进的话这一段会整段补上，胶囊直接窜到终点——看到的正是「顿一下 + 瞬间
    // 到达 + 回弹」。现在单帧步长截到 32ms，最多走两三成路程
    await tester.pump(const Duration(milliseconds: 120));
    final double after = tester.getCenter(indicator).dy;
    expect(
      after - before,
      lessThan(40),
      reason: '一帧最多推进 32ms 的量，不该把 120ms 全补上（实测 ${after - before}px）',
    );
    expect(after, lessThan(start + 58), reason: '还在半路');

    await tester.pumpAndSettle();
    expect(tester.getCenter(indicator).dy, closeTo(start + 58, 0.5));
  });

  testWidgets('收起后选中项背景是正圆，不是竖椭圆', (WidgetTester tester) async {
    await pumpLibrary(tester);
    final Finder capsule = find.byKey(
      const ValueKey<String>('rail-capsule-music'),
    );
    expect(tester.getSize(capsule).height, 56, reason: '展开时是 56 高的扁胶囊');

    await tester.tap(find.byTooltip('收起导航栏'));
    await tester.pumpAndSettle();

    final Size size = tester.getSize(capsule);
    expect(
      size.height,
      56,
      reason:
          '收起也要 56 高：展开的胶囊两端是半径 28 的半圆，'
          '收起降到 48 半径就成 24 了，形状对不上',
    );
    expect(size.width, closeTo(size.height, 0.5), reason: '收起后背景必须是正方（圆）');
  });

  testWidgets('收起动画中导航图标纹丝不动，只有侧栏边缘在动', (WidgetTester tester) async {
    await pumpLibrary(tester);
    final Finder icon = find.descendant(
      of: find.byType(LibraryRail),
      matching: find.byIcon(LibrarySection.favorites.icon),
    );
    final Offset start = tester.getCenter(icon);

    await tester.tap(find.byTooltip('收起导航栏'));
    final List<Offset> track = <Offset>[];
    for (int i = 0; i < 11; i += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      track.add(tester.getCenter(icon));
    }
    await tester.pumpAndSettle();

    // 高度和内边距都不跟着展开状态变，图标的横纵坐标在整段动画里应当恒定；
    // 一变就会看到图标一边缩一边挪，也就是「抖」
    for (final Offset offset in track) {
      expect(offset.dx, closeTo(start.dx, 0.5), reason: '收起过程中图标横向不该移动');
      expect(offset.dy, closeTo(start.dy, 0.5), reason: '收起过程中图标纵向不该移动');
    }
  });

  testWidgets('收起侧栏后导航项间距不变，不会变紧凑', (WidgetTester tester) async {
    await pumpLibrary(tester);

    double centerGap(LibrarySection a, LibrarySection b) {
      final Finder fa = find.descendant(
        of: find.byType(LibraryRail),
        matching: find.byIcon(a.icon),
      );
      final Finder fb = find.descendant(
        of: find.byType(LibraryRail),
        matching: find.byIcon(b.icon),
      );
      return (tester.getCenter(fb).dy - tester.getCenter(fa).dy).abs();
    }

    // 收藏 / 历史都未选中，图标不会被换成实心版
    final double expandedGap = centerGap(
      LibrarySection.favorites,
      LibrarySection.history,
    );

    await tester.tap(find.byTooltip('收起导航栏'));
    await tester.pumpAndSettle();
    final double collapsedGap = centerGap(
      LibrarySection.favorites,
      LibrarySection.history,
    );

    expect(
      collapsedGap,
      closeTo(expandedGap, 0.5),
      reason: '收起后条目矮 8px，间距要补回来，图标才不会看着挤在一起',
    );
  });

  testWidgets('侧边栏包含七个入口', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    for (final String label in <String>[
      '音乐',
      '歌单',
      '历史',
      '收藏',
      '艺术家',
      '专辑',
      '设置',
    ]) {
      expect(
        find.descendant(
          of: find.byType(LibraryRail),
          matching: find.text(label),
        ),
        findsOneWidget,
        reason: '侧边栏缺少「$label」',
      );
    }
  });
}
