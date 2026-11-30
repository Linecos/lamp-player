import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/common/widgets/album_cover.dart';
import 'package:lamp_player/src/common/widgets/playing_bars.dart';
import 'package:lamp_player/src/features/library/widgets/track_list_view.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/theme/app_theme.dart';

import '../../support/fake_library.dart';

Future<void> _pump(
  WidgetTester tester, {
  double width = 1000,
  bool withFavorite = false,
  bool favored = false,
  String? playingPath,
}) async {
  tester.view.physicalSize = Size(width, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(AppTheme.defaultSeed),
      home: Scaffold(
        body: TrackListView(
          tracks: <Track>[
            sampleTrack(
              title: '夜航',
              artist: '林间电台',
              album: '夜之专辑',
              durationSecs: 185,
            ),
          ],
          onPlay: (Track _) {},
          playingPath: playingPath,
          onToggleFavorite: withFavorite ? (Track _) {} : null,
          favoritePaths: favored ? <String>{'/music/夜航.mp3'} : const <String>{},
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('没有列头：标题与艺术家叠成两行，专辑单独一列', (WidgetTester tester) async {
    await _pump(tester);

    // 列头整行都不在了
    expect(find.text('#'), findsNothing);
    expect(find.text('标题'), findsNothing);
    expect(find.text('时长'), findsNothing);

    // 标题在上、艺术家在下，同一个左缘
    final Rect title = tester.getRect(find.text('夜航'));
    final Rect artist = tester.getRect(find.text('林间电台'));
    expect(
      artist.top,
      greaterThanOrEqualTo(title.bottom - 1),
      reason: '艺术家在标题下面一行',
    );
    expect(artist.left, closeTo(title.left, 0.5), reason: '两行左对齐');

    // 专辑仍是独立的一列，落在标题那一列的右边
    final Rect album = tester.getRect(find.text('夜之专辑'));
    expect(album.left, greaterThan(artist.right), reason: '专辑在标题列右侧');
    expect(album.center.dy, closeTo(title.center.dy, 24), reason: '与标题同一水平带');
  });

  testWidgets('序号在自己的格子里居中，和封面之间留出间距', (WidgetTester tester) async {
    await _pump(tester);

    final Rect index = tester.getRect(find.text('1'));
    final Rect cover = tester.getRect(find.byType(AlbumCover).first);
    // 槽 32 宽、后面还有 8 的间距：槽中心 = 封面左边 − 8 − 16
    expect(
      index.center.dx,
      closeTo(cover.left - 24, 1),
      reason: '居中而不是右对齐，单个数字才不会比双数左边空得多',
    );
    expect(
      cover.left - index.right,
      greaterThanOrEqualTo(8),
      reason: '数字和封面之间要透一口气',
    );
  });

  testWidgets('正在播放那一行用跳动的柱子，不再用静态图标', (WidgetTester tester) async {
    await _pump(tester, playingPath: '/music/夜航.mp3');

    expect(find.byType(PlayingBars), findsOneWidget, reason: '只有当前那一行在动');
    // 序号被柱子顶掉了（封面回退图标里也有个 graphic_eq，这里不比图标）
    expect(find.text('1'), findsNothing);
  });

  testWidgets('没有正在播放的曲目时，每行都显示序号', (WidgetTester tester) async {
    await _pump(tester);

    expect(find.byType(PlayingBars), findsNothing);
    expect(find.text('1'), findsOneWidget);
  });

  testWidgets('没收藏的爱心默认不显示，看不见也点不到', (WidgetTester tester) async {
    await _pump(tester, withFavorite: true);

    final AnimatedOpacity heart = tester.widget<AnimatedOpacity>(
      find.byType(AnimatedOpacity),
    );
    expect(heart.opacity, 0, reason: '一排空心的爱心太吵，只在悬停行显示');
    final Finder ignore = find.ancestor(
      of: find.byTooltip('收藏'),
      matching: find.byType(IgnorePointer),
    );
    expect(tester.widget<IgnorePointer>(ignore.first).ignoring, isTrue);
  });

  testWidgets('已收藏的爱心常亮，不用悬停', (WidgetTester tester) async {
    await _pump(tester, withFavorite: true, favored: true);

    final AnimatedOpacity heart = tester.widget<AnimatedOpacity>(
      find.byType(AnimatedOpacity),
    );
    expect(heart.opacity, 1, reason: '收过的要一直亮着，扫一圈就能看出收了哪些');
    final Finder ignore = find.ancestor(
      of: find.byTooltip('取消收藏'),
      matching: find.byType(IgnorePointer),
    );
    expect(tester.widget<IgnorePointer>(ignore.first).ignoring, isFalse);
  });

  testWidgets('时长钉在最右，爱心在它左边且与两侧列等距', (WidgetTester tester) async {
    await _pump(tester, withFavorite: true);

    // 爱心那一格的槽位（40 宽），不是图标本身
    final Rect heart = tester.getRect(find.byType(AnimatedOpacity));
    final Rect duration = tester.getRect(find.text('03:05'));
    final Rect album = tester.getRect(find.text('夜之专辑'));

    expect(heart.left, greaterThan(album.right), reason: '爱心在专辑列右边');
    expect(duration.right, greaterThan(heart.right), reason: '时长在最右边');
    expect(
      duration.left - heart.right,
      closeTo(8, 0.5),
      reason: '爱心与时长之间留 8，和左边那一侧对称',
    );
  });

  testWidgets('时长与序号同档 13，且用等宽数字', (WidgetTester tester) async {
    await _pump(tester);

    final Text duration = tester.widget<Text>(find.text('03:05'));
    expect(duration.style?.fontSize, 13);
    expect(
      duration.style?.fontFeatures,
      contains(const FontFeature.tabularFigures()),
    );

    final Text index = tester.widget<Text>(find.text('1'));
    expect(index.style?.fontSize, 13);
  });

  testWidgets('窄容器收起专辑列，标题与艺术家仍在', (WidgetTester tester) async {
    await _pump(tester, width: 800);

    expect(find.text('夜之专辑'), findsNothing, reason: '窄了先收专辑列');
    expect(find.text('夜航'), findsOneWidget);
    expect(find.text('林间电台'), findsOneWidget, reason: '艺术家是副标题，不占列、不随宽度消失');
    expect(tester.takeException(), isNull);
  });

  testWidgets('只改宽度（侧栏动画）时列表不重建，只重新布局', (WidgetTester tester) async {
    await _pump(tester, width: 1000);
    final Finder list = find.descendant(
      of: find.byType(TrackListView),
      matching: find.byType(ListView),
    );
    final ListView before = tester.widget<ListView>(list);

    // 模拟侧栏展开 / 收起时内容区宽度每帧变化
    tester.view.physicalSize = const Size(960, 600);
    await tester.pump(const Duration(milliseconds: 16));

    final ListView after = tester.widget<ListView>(list);
    expect(
      identical(before, after),
      isTrue,
      reason: '宽度变化没跨过列阈值时应复用同一棵子树，不能重建可见行',
    );

    // 跨过列阈值才允许重建（副列要显隐）
    tester.view.physicalSize = const Size(700, 600);
    await tester.pump(const Duration(milliseconds: 16));
    final ListView narrow = tester.widget<ListView>(list);
    expect(identical(after, narrow), isFalse, reason: '跨阈值要重建出新列布局');
  });
}
