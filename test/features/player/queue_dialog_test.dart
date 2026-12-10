import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/common/widgets/album_cover.dart';
import 'package:lamp_player/src/common/widgets/playing_bars.dart';
import 'package:lamp_player/src/common/widgets/quick_drag.dart';
import 'package:lamp_player/src/features/player/playback_queue.dart';
import 'package:lamp_player/src/features/player/queue_dialog.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/theme/app_theme.dart';
import 'package:lamp_player/src/theme/tokens.dart';

import '../../support/fake_library.dart';

/// 蓝色预设：和用户反馈问题时的配色一致
const Color _seed = Color(0xFF2196F3);

/// 逐个通道比较，允许 2 的误差（圆角 / 抗锯齿边缘可能差一点）
void _expectColor(Color actual, Color expected, {String? reason}) {
  final int a = actual.toARGB32();
  final int e = expected.toARGB32();
  for (int shift = 0; shift <= 16; shift += 8) {
    expect(
      ((a >> shift) & 0xFF) - ((e >> shift) & 0xFF),
      inInclusiveRange(-2, 2),
      reason: reason,
    );
  }
}

Future<Color> _pixelAt(
  WidgetTester tester,
  ValueKey<String> rootKey,
  Offset at,
) async {
  final RenderRepaintBoundary boundary = tester
      .renderObject<RenderRepaintBoundary>(find.byKey(rootKey));
  final ui.Image image =
      (await tester.runAsync(() => boundary.toImage())) as ui.Image;
  final ByteData? data = await tester.runAsync<ByteData?>(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  );
  final Uint8List bytes = data!.buffer.asUint8List();
  final int x = at.dx.round();
  final int y = at.dy.round();
  final int i = (y * image.width + x) * 4;
  return Color.fromARGB(255, bytes[i], bytes[i + 1], bytes[i + 2]);
}

Future<void> _openQueue(
  WidgetTester tester, {
  required int current,
  int count = 8,
  VoidCallback? onOpenPosterWall,
  ValueListenable<bool>? playingListenable,
}) async {
  tester.view.physicalSize = const Size(900, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final PlaybackQueue queue = PlaybackQueue(
    tracks: <Track>[
      for (int i = 0; i < count; i += 1)
        sampleTrack(title: '曲目 $i', artist: '歌手 $i'),
    ],
    index: current,
  );

  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(_seed),
      builder: (BuildContext context, Widget? child) =>
          RepaintBoundary(key: _rootKey, child: child),
      home: Builder(
        builder: (BuildContext context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showPlaybackQueueDialog(
                context,
                queue: queue,
                onChanged: () async {},
                onOpenPosterWall: onOpenPosterWall,
                playingListenable: playingListenable,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

const ValueKey<String> _rootKey = ValueKey<String>('root');

void main() {
  test('弹窗默认把子节点裁到圆角内', () {
    // Flutter 默认是 Clip.none，子节点能画到 28px 圆角外面，露出直角方块
    expect(AppTheme.light(_seed).dialogTheme.clipBehavior, Clip.antiAlias);
    expect(AppTheme.dark(_seed).dialogTheme.clipBehavior, Clip.antiAlias);
  });

  testWidgets('面板开着时暂停，柱子跟着停住', (WidgetTester tester) async {
    final ValueNotifier<bool> playing = ValueNotifier<bool>(true);
    addTearDown(playing.dispose);
    await _openQueue(tester, current: 0, playingListenable: playing);

    final PlayingBars bars = tester.widget<PlayingBars>(
      find.byType(PlayingBars),
    );
    expect(
      bars.playingListenable,
      same(playing),
      reason: '弹窗会一直开着，播放态只能靠 notifier 推，不能拿打开那一刻的快照',
    );

    playing.value = false;
    await tester.pump();
    expect(
      tester
          .widget<PlayingBars>(find.byType(PlayingBars))
          .playingListenable
          ?.value,
      isFalse,
    );
  });

  testWidgets('选中行高亮只落在那一行，不会画到弹窗顶部', (WidgetTester tester) async {
    await _openQueue(tester, current: 0);

    final ColorScheme scheme = AppTheme.schemeOf(
      _seed,
      Brightness.light,
      AppTheme.defaultVariant,
    );
    final Color background = scheme.surfaceContainerHigh;
    final Color highlight = Color.alphaBlend(
      scheme.secondaryContainer.withValues(alpha: 0.7),
      background,
    );

    final Finder dialogMaterial = find
        .descendant(
          of: find.byKey(const ValueKey<String>('queue-dialog')),
          matching: find.byType(Material),
        )
        .first;
    final Rect dialog = tester.getRect(dialogMaterial);
    final Rect row = tester.getRect(
      find.byKey(const ValueKey<String>('queue-item-0')),
    );

    // 标题区（弹窗顶部 8px、水平居中）只能是弹窗底色。选中行的高亮如果被画到
    // Material 的原点，这里就会变成 primaryContainer 叠出来的蓝灰色方块。
    _expectColor(
      await _pixelAt(
        tester,
        _rootKey,
        Offset(dialog.center.dx, dialog.top + 8),
      ),
      background,
      reason: '弹窗顶部不该出现选中行的高亮色',
    );

    // 高亮本身还在：选中行左侧空白处应该是高亮色
    _expectColor(
      await _pixelAt(tester, _rootKey, Offset(row.left + 12, row.center.dy)),
      highlight,
      reason: '选中行仍要保留高亮底色',
    );

    final AlertDialog dialogWidget = tester.widget<AlertDialog>(
      find.byKey(const ValueKey<String>('queue-dialog')),
    );
    expect(dialogWidget.clipBehavior, Clip.antiAlias);
  });

  testWidgets('选中高亮是圆角色块，列表左右各内缩 8', (WidgetTester tester) async {
    await _openQueue(tester, current: 0);

    // 底色现在挂在 Material 上（水波纹要画在圆角里，DecoratedBox 给不了）
    final Finder highlightBox = find
        .ancestor(
          of: find.byKey(const ValueKey<String>('queue-item-0')),
          matching: find.byType(Material),
        )
        .first;
    expect(
      tester.widget<Material>(highlightBox).borderRadius,
      BorderRadius.circular(Radii.md),
      reason: '通栏直角色块在 28 圆角的弹窗里很扎眼，也会被弹窗圆角切掉一角',
    );

    final Rect dialog = tester.getRect(
      find
          .descendant(
            of: find.byKey(const ValueKey<String>('queue-dialog')),
            matching: find.byType(Material),
          )
          .first,
    );
    final Rect row = tester.getRect(highlightBox);
    expect(row.left - dialog.left, 8, reason: '色块不该顶到弹窗左侧');
    expect(dialog.right - row.right, 8, reason: '右侧同理');
  });

  testWidgets('长队列打开时直接滚到当前曲目', (WidgetTester tester) async {
    await _openQueue(tester, current: 30, count: 40);

    final Finder current = find.byKey(const ValueKey<String>('queue-item-30'));
    expect(current, findsOneWidget, reason: '当前曲目应该已经滚进可视区');

    final Rect viewport = tester.getRect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('queue-dialog')),
        matching: find.byType(Scrollable),
      ),
    );
    final Rect row = tester.getRect(current);
    expect(row.top, greaterThanOrEqualTo(viewport.top));
    expect(row.bottom, lessThanOrEqualTo(viewport.bottom));
  });

  testWidgets('当前播放那一行是跳动的柱子', (WidgetTester tester) async {
    await _openQueue(tester, current: 0, count: 3);

    expect(
      find.byType(PlayingBars),
      findsOneWidget,
      reason: '只有当前那一行是柱子，其余仍是序号',
    );
  });

  testWidgets('行内封面与两行字按中线对齐', (WidgetTester tester) async {
    await _openQueue(tester, current: 0, count: 3);

    for (int i = 0; i < 3; i += 1) {
      final Rect row = tester.getRect(
        find.byKey(ValueKey<String>('queue-item-$i')),
      );
      final Rect cover = tester.getRect(find.byType(AlbumCover).at(i));
      final Rect title = tester.getRect(find.text('曲目 $i').first);
      final Rect artist = tester.getRect(find.text('歌手 $i').first);

      expect(cover.center.dy, closeTo(row.center.dy, 0.5), reason: '封面要在行的中线上');
      expect(
        (title.top + artist.bottom) / 2,
        closeTo(row.center.dy, 1),
        reason: '标题 + 艺术家这一块也要在中线上（原来会往上飘）',
      );
    }
  });

  testWidgets('拖拽改成长按序号，行尾不再有六点把手', (WidgetTester tester) async {
    await _openQueue(tester, current: 0, count: 4);

    expect(
      find.byIcon(Icons.drag_indicator),
      findsNothing,
      reason: '六点把手已经撤掉，行尾只留时长和删除',
    );
    expect(
      find.byWidgetPredicate((Widget w) => w is QuickDragStartListener),
      findsNWidgets(4),
      reason: '每行的序号都是长按把手',
    );
  });

  testWidgets('弹窗底部不再放随机与循环开关', (WidgetTester tester) async {
    await _openQueue(tester, current: 0);

    expect(find.byTooltip('随机播放'), findsNothing);
    expect(find.byTooltip('关闭随机播放'), findsNothing);
    expect(find.byTooltip('循环播放：关'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('队列面板标题栏提供海报墙入口，点完先关弹窗', (WidgetTester tester) async {
    int opened = 0;
    await _openQueue(tester, current: 0, onOpenPosterWall: () => opened += 1);

    final Finder button = find.byKey(
      const ValueKey<String>('queue-open-poster-wall'),
    );
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(opened, 1);
    expect(
      find.byKey(const ValueKey<String>('queue-dialog')),
      findsNothing,
      reason: '海报墙是全屏页面，弹窗要先收起来',
    );
  });
}
