import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/features/player/now_playing_page.dart';
import 'package:lamp_player/src/features/player/playback_queue.dart';
import 'package:lamp_player/src/features/player/poster_wall_page.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_library.dart';

const Color _seed = Color(0xFF2196F3);

void main() {
  testWidgets('海报墙显示队列、正在播放的大卡和播放控制', (WidgetTester tester) async {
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
        position: 42,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    int played = -1;
    int opened = 0;
    int toggled = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
        home: PosterWallPage(
          queue: queue,
          data: data,
          onTogglePlay: () async => toggled += 1,
          onPrevious: () async {},
          onNext: () async {},
          onSeek: (_) {},
          onPlayIndex: (int index) => played = index,
          onOpenNowPlaying: () => opened += 1,
          lyricAt: (int positionMs) => '正在唱到第 $positionMs 毫秒',
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('播放队列'), findsOneWidget);
    expect(find.text('12 首 · 正在播放第 3 首'), findsOneWidget);
    expect(find.text('曲目 2'), findsWidgets);
    expect(find.text('歌手 2'), findsWidgets);
    expect(
      find.byKey(const ValueKey<String>('poster-play-pause')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('poster-open-player')),
      findsOneWidget,
    );
    expect(find.text('正在唱到第 42000 毫秒'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('poster-play-pause')));
    await tester.pump();
    expect(toggled, 1);

    await tester.tap(find.byKey(const ValueKey<String>('poster-open-player')));
    await tester.pump();
    expect(opened, 1);

    // 点另一格：放大成非当前曲目卡，再点“播放这首”。
    final Finder tile = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'poster-tile-0:0:',
          ) &&
          (widget.key! as ValueKey<String>).value != 'poster-tile-0:0:2',
    );
    expect(tile, findsWidgets);
    await tester.tap(tile.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byKey(const ValueKey<String>('poster-play-this')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey<String>('poster-play-this')));
    await tester.pump();
    expect(played, isNonNegative);
  });

  testWidgets('海报墙设置可以调染色、视角、关灯、序号和跟随', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 6; i += 1)
        sampleTrack(title: '设置曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 0);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[0],
        isPlaying: true,
        position: 12,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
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
    await tester.pump(const Duration(milliseconds: 800));

    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('海报墙设置'), findsOneWidget);
    expect(find.text('海报染色'), findsOneWidget);
    expect(find.text('关灯'), findsOneWidget);
    expect(find.text('显示序号'), findsOneWidget);
    expect(find.text('切歌时自动跟随'), findsOneWidget);
    expect(find.text('弱'), findsOneWidget);
    expect(find.text('中'), findsWidgets);
    expect(find.text('强'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings-close')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey<String>('poster-wall-settings-dialog')),
      findsNothing,
    );
  });

  testWidgets('鼠标点格会换卡并跑镜头动画', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '鼠标曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 20,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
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
    await tester.pump(const Duration(milliseconds: 800));

    final Finder tile = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'poster-tile-0:0:',
          ) &&
          (widget.key! as ValueKey<String>).value != 'poster-tile-0:0:2',
    );
    expect(tile, findsWidgets);

    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(tile.first),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(
      find.byKey(const ValueKey<String>('poster-play-this')),
      findsOneWidget,
      reason: '点中的不是当前曲目，应该换成非当前大卡',
    );
  });

  testWidgets('鼠标拖动会平移墙面，不会误触换卡', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '拖动曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 20,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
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
    await tester.pump(const Duration(milliseconds: 800));

    final Finder tile = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'poster-tile-0:0:',
          ) &&
          (widget.key! as ValueKey<String>).value != 'poster-tile-0:0:2',
    );
    expect(tile, findsWidgets);
    final Offset before = tester.getTopLeft(tile.first);

    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(tile.first),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(90, 45));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 120));

    final Offset after = tester.getTopLeft(tile.first);
    expect(after, isNot(before), reason: '拖动应该让墙面跟着平移');
    expect(
      find.byKey(const ValueKey<String>('poster-play-this')),
      findsNothing,
      reason: '拖动结束不能顺便触发换卡',
    );
  });

  testWidgets('矮窗口里的正在播放大卡不溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 6; i += 1)
        sampleTrack(title: '短窗口曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 1);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[1],
        isPlaying: true,
        position: 30,
        duration: 200,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
        home: PosterWallPage(
          queue: queue,
          data: data,
          onTogglePlay: () async {},
          onPrevious: () async {},
          onNext: () async {},
          onSeek: (_) {},
          onPlayIndex: (_) {},
          onOpenNowPlaying: () {},
          lyricAt: (_) => '这一行在矮窗口里应该被收起来',
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('poster-play-pause')),
      findsOneWidget,
    );
    expect(
      find.text('这一行在矮窗口里应该被收起来'),
      findsOneWidget,
      reason: '紧凑版仍保留一行歌词，但不能溢出',
    );
  });

  testWidgets('最远视角不显示序号，默认视角会显示', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '序号曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 0);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[0],
        isPlaying: true,
        position: 10,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);
    addTearDown(
      () => SharedPreferences.setMockInitialValues(<String, Object>{}),
    );

    Future<void> pumpAt(double zoom) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'poster_wall_zoom': zoom,
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(_seed),
          home: PosterWallPage(
            key: ValueKey<double>(zoom),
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
      await tester.pump(const Duration(milliseconds: 1000));
    }

    await pumpAt(1);
    expect(
      find.byKey(const ValueKey<String>('poster-index')),
      findsWidgets,
      reason: '默认视角要给够大的格子标序号',
    );

    await pumpAt(0.5);
    expect(
      find.byKey(const ValueKey<String>('poster-index')),
      findsNothing,
      reason: '拉到最远时序号太小，应该收起来',
    );
  });
}
