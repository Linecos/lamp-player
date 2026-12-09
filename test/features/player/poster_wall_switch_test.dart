import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/features/player/now_playing_page.dart';
import 'package:lamp_player/src/features/player/playback_queue.dart';
import 'package:lamp_player/src/features/player/poster_wall_page.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/theme/app_theme.dart';

import '../../support/fake_library.dart';

const ValueKey<String> _grownKey = ValueKey<String>('poster-grown-card');
const ValueKey<String> _grownBoxKey = ValueKey<String>('poster-grown-box');
const ValueKey<String> _outgoingKey = ValueKey<String>('poster-outgoing-card');
const ValueKey<String> _gestureKey = ValueKey<String>('poster-wall-gesture');

/// 大卡跟着自己的框长大：读框的尺寸就是它当前画多大。
Size _grownSize(WidgetTester tester) =>
    tester.getSize(find.byKey(_grownBoxKey));

void main() {
  testWidgets('自动切歌：大卡只放大一次，退场层撤掉不会把它重挂', (WidgetTester tester) async {
    final ({ValueNotifier<NowPlayingData> data, List<Track> tracks}) wall =
        await _openWall(tester);
    addTearDown(wall.data.dispose);

    final Element grown = tester.element(find.byKey(_grownKey));
    final Size target = _grownSize(tester);

    wall.data.value = NowPlayingData(
      track: wall.tracks[3],
      isPlaying: true,
      position: 0,
      duration: 180,
      isAvailable: true,
    );

    final List<double> widths = <double>[];
    for (int i = 0; i < 45; i += 1) {
      await tester.pump(const Duration(milliseconds: 33));
      final Finder card = find.byKey(_grownKey);
      if (card.evaluate().isEmpty) {
        continue;
      }
      widths.add(_grownSize(tester).width);
      // 退场层（旧大卡缩回去的那张）撤掉时，大卡的元素必须还在原地：
      // 重挂会把刚长完的大卡从小格重新长一遍。
      expect(tester.element(card), same(grown));
    }

    expect(find.byKey(_outgoingKey), findsNothing);
    expect(widths.first, lessThan(target.width * 0.6));
    expect(widths.last, closeTo(target.width, 0.5));
    // 生长曲线单调：中途不许出现「缩回去再长」的折返。
    for (int i = 1; i < widths.length; i += 1) {
      expect(widths[i], greaterThanOrEqualTo(widths[i - 1] - 0.5));
    }
    expect(find.text('12 首 · 正在播放第 4 首'), findsOneWidget);
  });

  testWidgets('切歌时旧大卡立刻开始退场，不原地钉住', (WidgetTester tester) async {
    final ({ValueNotifier<NowPlayingData> data, List<Track> tracks}) wall =
        await _openWall(tester);
    addTearDown(wall.data.dispose);

    wall.data.value = NowPlayingData(
      track: wall.tracks[3],
      isPlaying: true,
      position: 0,
      duration: 180,
      isAvailable: true,
    );

    await tester.pump(const Duration(milliseconds: 16));
    final Size start = tester.getSize(find.byKey(_outgoingKey));
    await tester.pump(const Duration(milliseconds: 64));
    final Size later = tester.getSize(find.byKey(_outgoingKey));

    // 以前用 easeInCubic，前 20% 几乎不动：镜头不动（自动切歌多是邻格）时整张
    // 旧大卡会原地钉住一百多毫秒，看着就是开头的顿。
    expect(later.width, lessThan(start.width * 0.93));
    expect(later.height, lessThan(start.height * 0.93));
  });

  testWidgets('进度刷新不动整面墙，只由大卡自己重建', (WidgetTester tester) async {
    final ({ValueNotifier<NowPlayingData> data, List<Track> tracks}) wall =
        await _openWall(tester);
    addTearDown(wall.data.dispose);

    final Widget before = tester.widget<Widget>(find.byKey(_gestureKey));

    for (int i = 1; i <= 4; i += 1) {
      wall.data.value = NowPlayingData(
        track: wall.tracks[2],
        isPlaying: true,
        position: 10 + i.toDouble(),
        duration: 180,
        isAvailable: true,
      );
      await tester.pump(const Duration(milliseconds: 250));
    }

    // 下标没变：整页不该重建，手势层连 widget 实例都还是同一个。
    expect(tester.widget<Widget>(find.byKey(_gestureKey)), same(before));
    // 卡片自己的进度照常更新。
    expect(find.text('00:14'), findsOneWidget);
  });
}

Future<({ValueNotifier<NowPlayingData> data, List<Track> tracks})> _openWall(
  WidgetTester tester,
) async {
  tester.view.physicalSize = const Size(1100, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final List<Track> tracks = <Track>[
    for (int i = 0; i < 12; i += 1)
      sampleTrack(title: '曲目 $i', artist: '歌手 $i'),
  ];
  final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
  final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
    NowPlayingData(
      track: tracks[2],
      isPlaying: true,
      position: 10,
      duration: 180,
      isAvailable: true,
    ),
  );

  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.dark(const Color(0xFF2196F3)),
      home: PosterWallPage(
        queue: queue,
        data: data,
        onTogglePlay: () async {},
        onPrevious: () async {},
        onNext: () async {},
        onSeek: (_) {},
        onPlayIndex: (_) {},
        onOpenNowPlaying: () {},
      ),
    ),
  );
  await tester.pump();
  // 入场波跑完再开始操作，免得把入场动画当成换卡动画。
  await tester.pump(const Duration(milliseconds: 900));
  return (data: data, tracks: tracks);
}
