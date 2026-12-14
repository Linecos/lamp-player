import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/immersive_chrome.dart';
import 'package:lamp_player/src/app/window_controls.dart';
import 'package:lamp_player/src/features/player/now_playing_page.dart';
import 'package:lamp_player/src/features/player/playback_queue.dart';
import 'package:lamp_player/src/features/player/poster_wall_page.dart';
import 'package:lamp_player/src/rust/api/lyrics.dart';
import 'package:lamp_player/src/rust/api/model.dart';
import 'package:lamp_player/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_library.dart';

const Color _seed = Color(0xFF2196F3);

/// 墙上自绘窗口按钮需要的依赖；测试里只关心「有没有占位」。
class _FakeWindowControls implements WindowControls {
  @override
  Stream<bool> get maximizeChanges => const Stream<bool>.empty();

  @override
  Future<void> close() async {}

  @override
  Future<bool> isMaximized() async => false;

  @override
  Future<void> minimize() async {}

  @override
  Future<void> setTitle(String title) async {}

  @override
  Future<void> startDragging() async {}

  @override
  Future<bool> toggleMaximize() async => false;
}

/// 一段每分钟一行的假歌词，行文本就是它自己的起点
TrackLyrics _lyricSheet() => const TrackLyrics(
  lines: <LyricLine>[
    LyricLine(
      timeMs: 0,
      endMs: 42000,
      text: '正在唱到第 0 毫秒',
      words: <LyricWord>[],
      translation: '',
    ),
    LyricLine(
      timeMs: 42000,
      endMs: 84000,
      text: '正在唱到第 42000 毫秒',
      words: <LyricWord>[],
      translation: '',
    ),
    LyricLine(
      timeMs: 84000,
      endMs: 126000,
      text: '正在唱到第 84000 毫秒',
      words: <LyricWord>[],
      translation: '',
    ),
  ],
  plain: '',
  source: 'sidecar',
);

/// 带译文的两句歌词：用来测「显示歌词翻译」开关
TrackLyrics _translatedSheet() => const TrackLyrics(
  lines: <LyricLine>[
    LyricLine(
      timeMs: 0,
      endMs: 20000,
      text: '第一句',
      words: <LyricWord>[],
      translation: '第一句的译文',
    ),
    LyricLine(
      timeMs: 20000,
      endMs: 40000,
      text: '第二句',
      words: <LyricWord>[],
      translation: '第二句的译文',
    ),
    LyricLine(
      timeMs: 40000,
      endMs: 60000,
      text: '第三句',
      words: <LyricWord>[],
      translation: '第三句的译文',
    ),
  ],
  plain: '',
  source: 'sidecar',
);

/// 只有一行歌词，用来盯「矮窗口里的那一行不溢出」
TrackLyrics _singleLyricLine() => const TrackLyrics(
  lines: <LyricLine>[
    LyricLine(
      timeMs: 0,
      endMs: 200000,
      text: '这一行在矮窗口里应该被收起来',
      words: <LyricWord>[],
      translation: '',
    ),
  ],
  plain: '',
  source: 'sidecar',
);

/// 带逐字轴 + 译文的歌词，用来盯「切到哪一半、译文放哪」
TrackLyrics _karaokeSheet() => const TrackLyrics(
  lines: <LyricLine>[
    LyricLine(
      timeMs: 0,
      endMs: 4000,
      text: '一二三四',
      words: <LyricWord>[
        LyricWord(timeMs: 0, text: '一二'),
        LyricWord(timeMs: 2000, text: '三四'),
      ],
      translation: '罗马音\n第一句译文',
    ),
    LyricLine(
      timeMs: 4000,
      endMs: 8000,
      text: '第二句',
      words: <LyricWord>[],
      translation: '第二句译文',
    ),
    LyricLine(
      timeMs: 8000,
      endMs: 12000,
      text: '第三句',
      words: <LyricWord>[],
      translation: '',
    ),
  ],
  plain: '',
  source: 'sidecar',
);

/// 找一行歌词：当前行是自绘的逐字层（只在 Semantics 上挂着原文），
/// 其它行还是普通 Text，所以两种都得认
Finder _lyric(String text) => find.byWidgetPredicate(
  (Widget widget) =>
      (widget is Text && widget.data == text) ||
      (widget is Semantics && widget.properties.label == text),
);

/// 当前行的逐字 painter：靠类型名认，验证它拿到了轴和进度
CustomPainter? _karaokePainter(WidgetTester tester) {
  for (final CustomPaint paint in tester.widgetList<CustomPaint>(
    find.byType(CustomPaint),
  )) {
    final CustomPainter? painter = paint.painter;
    if (painter != null &&
        painter.runtimeType.toString() == '_WallKaraokePainter') {
      return painter;
    }
  }
  return null;
}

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
    int playNext = -1;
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
          onPlayNextIndex: (int index) => playNext = index,
          onOpenNowPlaying: () => opened += 1,
          lyricsOf: _lyricSheet,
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
    expect(_lyric('正在唱到第 42000 毫秒'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('poster-play-pause')));
    await tester.pump();
    expect(toggled, 1);

    await tester.tap(find.byKey(const ValueKey<String>('poster-open-player')));
    await tester.pump();
    expect(opened, 1);

    // 点另一格：放大成非当前曲目卡，卡底是「播放」+「下一首播放」。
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

    await tester.tap(find.byKey(const ValueKey<String>('poster-play-next')));
    await tester.pump();
    expect(playNext, played, reason: '下一首播放拿到的也是这一首的下标');
  });

  testWidgets('开着自动跟随时，点卡片上的播放，大卡立刻换成新曲目', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '跟进 $i', artist: '歌手 $i'),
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
    addTearDown(data.dispose);

    int played = -1;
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
          onPlayIndex: (int index) => played = index,
          onOpenNowPlaying: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 点一张别的歌的格子放大，再点卡上的「播放」
    final Finder tile = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'poster-tile-0:0:',
          ) &&
          (widget.key! as ValueKey<String>).value != 'poster-tile-0:0:2',
    );
    await tester.tap(tile.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey<String>('poster-play-this')));
    await tester.pump();
    expect(played, isNonNegative);

    // 真正开始放：队列跳过去，进度通知跟着到（真机里由播放轮询推过来）
    queue.jumpTo(played);
    data.value = NowPlayingData(
      track: queue.tracks[played],
      isPlaying: true,
      position: 0,
      duration: 200,
      isAvailable: true,
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey<String>('poster-current-badge')),
      findsOneWidget,
      reason: '大卡要当场换成新曲目的「正在播放」卡，不能停在旧内容上',
    );
    expect(find.text('正在播放 · ${played + 1}'), findsOneWidget);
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

  testWidgets('大卡歌词跟着进度往上滚', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '歌词曲目 $i', artist: '歌手 $i'),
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
          lyricsOf: _lyricSheet,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // 10 秒停在第一行
    final Finder first = _lyric('正在唱到第 0 毫秒');
    expect(first, findsOneWidget);
    final double atStart = tester.getTopLeft(first).dy;

    // 走到第二行：旧行上移，新行接管中间
    data.value = NowPlayingData(
      track: tracks[2],
      isPlaying: true,
      position: 50,
      duration: 180,
      isAvailable: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(_lyric('正在唱到第 0 毫秒'), findsOneWidget);
    expect(
      tester.getTopLeft(first).dy,
      lessThan(atStart),
      reason: '换行时上一行应该往上走，而不是原地换文本',
    );
    expect(_lyric('正在唱到第 84000 毫秒'), findsOneWidget);
  });

  testWidgets('大卡歌词带逐字高亮和译文', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '逐字曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 1,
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
          lyricsOf: _karaokeSheet,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(tester.takeException(), isNull);
    // 译文只挂当前行：第 1 秒时
    // 当前行是第 0 句，只该露它自己的那段
    expect(find.text('罗马音'), findsOneWidget);
    expect(find.text('第一句译文'), findsNothing);
    expect(find.text('第二句译文'), findsNothing);
    // 1 秒时第一个片段唱了一半：逐字层得拿着两个字的轴和当前进度
    // （ticker 第一帧只对时，第二帧才开始走，所以这里再推一帧看它真的在动）
    await tester.pump(const Duration(milliseconds: 100));
    final CustomPainter? karaoke = _karaokePainter(tester);
    expect(karaoke, isNotNull, reason: '当前行应该走自绘的逐字填色');
    final dynamic painter = karaoke;
    expect(painter.times as List<int>, <int>[0, 2000]);
    expect(painter.positionMs as double, greaterThan(1000));
  });

  testWidgets('最远视角的小卡也照样显示歌词', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // 0.5× 视角下大卡只有 270 上下：以前这块直接不排歌词，现在得照排
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.poster_wall_zoom': 0.5,
    });
    addTearDown(
      () => SharedPreferences.setMockInitialValues(<String, Object>{}),
    );

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '小卡曲目 $i', artist: '歌手 $i'),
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
          lyricsOf: _lyricSheet,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(tester.takeException(), isNull);
    expect(_lyric('正在唱到第 0 毫秒'), findsOneWidget);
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
          lyricsOf: _singleLyricLine,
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
      _lyric('这一行在矮窗口里应该被收起来'),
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

  testWidgets('大卡左上角标签写着「正在播放·序号」，离左边和上边一样远', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '标签曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 0,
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

    expect(find.text('正在播放 · 3'), findsOneWidget);
    expect(find.text('正在播放'), findsNothing, reason: '后面一定要带序号');

    final Rect box = tester.getRect(
      find.byKey(const ValueKey<String>('poster-grown-box')),
    );
    final Rect badge = tester.getRect(
      find.byKey(const ValueKey<String>('poster-current-badge')),
    );
    expect(badge.left - box.left, closeTo(badge.top - box.top, 0.5));
  });

  testWidgets('正在播放的标签和序号标签同高同位置', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '标签曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 700));

    final Finder card = find.byKey(const ValueKey<String>('poster-grown-card'));
    final Rect cardRect = tester.getRect(card);
    final Rect current = tester.getRect(
      find.byKey(const ValueKey<String>('poster-current-badge')),
    );

    // 点一格换成序号卡
    final Finder tile = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'poster-tile-0:0:',
          ) &&
          (widget.key! as ValueKey<String>).value != 'poster-tile-0:0:2',
    );
    await tester.tap(tile.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    final Rect index = tester.getRect(
      find.byKey(const ValueKey<String>('poster-index-badge')),
    );
    final Rect cardRect2 = tester.getRect(card);

    expect(index.height, closeTo(current.height, 0.5), reason: '两种标签要一样高');
    expect(
      index.left - cardRect2.left,
      closeTo(current.left - cardRect.left, 0.5),
      reason: '左边距要一致',
    );
    expect(
      index.top - cardRect2.top,
      closeTo(current.top - cardRect.top, 0.5),
      reason: '上边距要一致',
    );
  });

  testWidgets('静止五秒后角上的控件淡出，鼠标一动就回来；换歌不算操作', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '静止曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 0,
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

    double headerOpacity() => tester
        .widget<AnimatedOpacity>(
          find
              .ancestor(
                of: find.byKey(const ValueKey<String>('poster-wall-close')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        )
        .opacity;

    expect(headerOpacity(), 1);

    // 中途换歌：这一下只换画面，不该把倒计时推回去
    await tester.pump(const Duration(seconds: 3));
    data.value = NowPlayingData(
      track: tracks[3],
      isPlaying: true,
      position: 0,
      duration: 180,
      isAvailable: true,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));

    expect(headerOpacity(), 0, reason: '换歌不刷新倒计时，五秒照样淡出');
    expect(
      find.byKey(const ValueKey<String>('poster-current-badge')),
      findsOneWidget,
      reason: '大卡上的「正在播放·序号」常驻，不跟着四角控件淡出',
    );
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey<String>('poster-current-badge')),
        matching: find.byType(AnimatedOpacity),
      ),
      findsNothing,
      reason: '标签不该挂在那层淡出上',
    );

    // 鼠标动一下：整簇回来
    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: const Offset(120, 120));
    await mouse.moveTo(const Offset(420, 260));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(headerOpacity(), 1);
    await mouse.removePointer();
  });

  testWidgets('设置里关掉自动隐藏后不再淡出，选择会存下来', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 6; i += 1)
        sampleTrack(title: '隐藏曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 0);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[0],
        isPlaying: true,
        position: 0,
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

    expect(find.text('静止后隐藏控件'), findsOneWidget);
    await tester.tap(find.text('静止后隐藏控件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings-close')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final double before = tester
        .widget<AnimatedOpacity>(
          find
              .ancestor(
                of: find.byKey(const ValueKey<String>('poster-wall-close')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        )
        .opacity;
    expect(before, 1);

    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byKey(const ValueKey<String>('poster-wall-close')),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      1,
      reason: '关掉之后静止多久都不隐藏',
    );

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('poster_wall_auto_hide_chrome'), isFalse);
  });

  testWidgets('墙开着时由墙自己画窗口按钮，关掉后交还全局那层', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    addTearDown(() => wallOwnsWindowControls.value = false);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 6; i += 1)
        sampleTrack(title: '窗口键曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 0);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[0],
        isPlaying: true,
        position: 0,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    expect(wallOwnsWindowControls.value, isFalse);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
        home: PosterWallPage(
          queue: queue,
          data: data,
          windowControls: _FakeWindowControls(),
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
    await tester.pump(const Duration(milliseconds: 400));

    expect(wallOwnsWindowControls.value, isTrue, reason: '两套按钮不能叠着');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(wallOwnsWindowControls.value, isFalse, reason: '关掉墙要交还');
  });

  testWidgets('大卡歌词跟着「歌词字体」走，自绘的当前行也一样', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '字体曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 1,
        duration: 180,
        isAvailable: true,
      ),
    );
    addTearDown(data.dispose);

    Future<void> pumpWall({String? lyricFont}) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(_seed, fontFamily: 'SimSun'),
          home: PosterWallPage(
            queue: queue,
            data: data,
            lyricFontFamily: lyricFont,
            lyricsOf: _karaokeSheet,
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
      await tester.pump(const Duration(milliseconds: 500));
    }

    dynamic painterFont() {
      final CustomPainter? painter = _karaokePainter(tester);
      return (painter! as dynamic).base.text.style.fontFamily;
    }

    // 歌词字体留空 = 跟随界面字体：自绘层得从 DefaultTextStyle 里把它捡回来
    await pumpWall();
    expect(painterFont(), 'SimSun');

    // 单独指定歌词字体：普通行与自绘行都得换过去
    await pumpWall(lyricFont: 'SimHei');
    await tester.pump();
    expect(painterFont(), 'SimHei');
    expect(tester.widget<Text>(find.text('第二句')).style?.fontFamily, 'SimHei');
  });

  testWidgets('墙里空格暂停 / 播放，右方向键快进 5 秒', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '键位曲目 $i', artist: '歌手 $i'),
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
    addTearDown(data.dispose);
    int toggles = 0;
    double? sought;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(_seed),
        home: PosterWallPage(
          queue: queue,
          data: data,
          onTogglePlay: () async => toggles += 1,
          onPrevious: () async {},
          onNext: () async {},
          onSeek: (double seconds) => sought = seconds,
          onPlayIndex: (_) {},
          onOpenNowPlaying: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(toggles, 1, reason: '墙是独立路由，空格得自己挂上');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(sought, closeTo(15, 1e-6));
  });

  testWidgets('鼠标悬停在小格上出现细描边，移开就消失', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '悬停曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 500));

    // 挑一格不在顶栏底下、也不是正在播放的小格
    final Finder tiles = find.byWidgetPredicate(
      (Widget widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith('poster-tile-'),
    );
    Offset? target;
    for (final Element element in tiles.evaluate()) {
      final String key = (element.widget.key! as ValueKey<String>).value;
      if (key == 'poster-tile-0:0:2') {
        continue;
      }
      final Offset center = tester.getCenter(find.byKey(ValueKey<String>(key)));
      // 只挑确实落在视口里的格子：世界坐标的 Positioned 里也有屏幕外的
      if (center.dx > 120 &&
          center.dx < 980 &&
          center.dy > 140 &&
          center.dy < 700) {
        target = center;
        break;
      }
    }
    expect(target, isNotNull, reason: '应该能找到一格可以悬停的小格');

    final TestPointer pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.addPointer(location: Offset.zero));
    await tester.sendEventToBinding(pointer.hover(target!));
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('poster-tile-hover-ring')),
      findsOneWidget,
      reason: '悬停的那一格要有细描边',
    );

    // 鼠标移出窗口：MouseRegion 的 onExit 该把描边收掉
    await tester.sendEventToBinding(pointer.removePointer());
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('poster-tile-hover-ring')),
      findsNothing,
      reason: '移到空白处应该收回描边',
    );
  });

  testWidgets('Tab 进入键盘导航：方向键走位、Enter 放大、Esc 逐层退出', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '导航曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 500));

    // 没进导航时方向键仍是快进，不画光标
    expect(
      find.byKey(const ValueKey<String>('poster-tile-focus-ring')),
      findsNothing,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final Finder ring = find.byKey(
      const ValueKey<String>('poster-tile-focus-ring'),
    );
    expect(ring, findsOneWidget, reason: 'Tab 一按就要有键盘光标');

    final Offset before = tester.getCenter(ring);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 500));
    expect(ring, findsOneWidget, reason: '走位后光标还在墙上');
    expect(tester.getCenter(ring), isNot(before), reason: '方向键应该把光标挪到另一格');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      find.byKey(const ValueKey<String>('poster-grown-card')),
      findsOneWidget,
      reason: 'Enter 应该把光标那一格放大',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(ring, findsNothing, reason: 'Esc 先退出键盘导航');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      find.byKey(const ValueKey<String>('poster-grown-card')),
      findsNothing,
      reason: '第二下 Esc 收起大卡，不是直接关掉整面墙',
    );
  });

  testWidgets('触摸板双指缩放跨一档', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '缩放曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 500));

    final TestPointer pointer = TestPointer(7, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(
      pointer.panZoomStart(const Offset(400, 400)),
    );
    await tester.sendEventToBinding(
      pointer.panZoomUpdate(const Offset(400, 400), scale: 1.8),
    );
    await tester.sendEventToBinding(pointer.panZoomEnd());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 打开设置看视角：1.8 倍按最近的档位落到 1.25×
    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('1.25×'), findsOneWidget);
  });

  testWidgets('滚轮纵向平移，Shift+滚轮横向平移', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '滚轮曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 600));

    final Finder card = find.byKey(const ValueKey<String>('poster-grown-card'));
    final Rect start = tester.getRect(card);

    // 普通滚轮：只动纵向
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: const Offset(550, 400),
        scrollDelta: const Offset(0, 80),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await tester.pump();
    final Rect vertical = tester.getRect(card);
    expect(
      (vertical.top - start.top).abs(),
      greaterThan(8),
      reason: '滚轮应该让墙面纵向移动',
    );
    expect(
      (vertical.left - start.left).abs(),
      lessThan(0.5),
      reason: '普通滚轮不该横向移动',
    );

    // Shift+滚轮：只动横向
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: const Offset(550, 400),
        scrollDelta: const Offset(0, 80),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    final Rect horizontal = tester.getRect(card);
    expect(
      (horizontal.left - vertical.left).abs(),
      greaterThan(8),
      reason: 'Shift+滚轮应该走横向',
    );
    expect(
      (horizontal.top - vertical.top).abs(),
      lessThan(0.5),
      reason: 'Shift+滚轮不该再纵向移动',
    );
  });

  testWidgets('窗口改尺寸有 80ms 防抖，不会每帧重铺', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '防抖曲目 $i', artist: '歌手 $i'),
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
    await tester.pump(const Duration(milliseconds: 600));

    final Finder card = find.byKey(const ValueKey<String>('poster-grown-card'));
    final Size before = tester.getSize(card);

    // 拖边框那种一小步一小步的尺寸变化（面积差 < 1.25 倍）才走防抖。
    tester.view.physicalSize = const Size(1180, 860);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getSize(card), before, reason: '40ms 时还没到防抖窗口，版式应该还是旧的');

    await tester.pump(const Duration(milliseconds: 120));
    expect(tester.getSize(card), isNot(before), reason: '过了 80ms 应该按新窗口重铺一次');
  });

  testWidgets('窗口变大后大卡还在画面中央', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '缩放曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 0,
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

    Offset relativeGrown() {
      final Rect rect = tester.getRect(
        find.byKey(const ValueKey<String>('poster-grown-card')),
      );
      final Size view = tester.view.physicalSize / tester.view.devicePixelRatio;
      return rect.center - Offset(view.width / 2, view.height / 2);
    }

    final Offset before = relativeGrown();
    // 最大化：视口一夜变大，格子尺寸不变
    tester.view.physicalSize = const Size(1600, 1000);
    await tester.pump();
    // 第一帧就要在新窗口里居中：先按旧版式画一帧的话，大卡会留在全屏那个
    // 中心（缩小后的窗口里就是右下角），闪一下才归位
    expect(
      (relativeGrown() - before).distance,
      lessThan(40),
      reason: '最大化那一帧不该先用旧版式顶一下',
    );
    await tester.pump(const Duration(milliseconds: 500));

    final Offset after = relativeGrown();
    expect(
      (after - before).distance,
      lessThan(40),
      reason: '窗口变大后原来居中的大卡应该还在中央，不能被挤到左上角',
    );

    // 还原成窗口：反过来那一下最容易看到「右下角闪过一张大卡」
    tester.view.physicalSize = const Size(1100, 800);
    await tester.pump();
    expect(
      (relativeGrown() - before).distance,
      lessThan(40),
      reason: '还原那一帧也该直接落在新窗口中央',
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect((relativeGrown() - before).distance, lessThan(40));
  });

  testWidgets('设置里可以关掉歌词翻译，选择会存下来', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '译文曲目 $i', artist: '歌手 $i'),
    ];
    final PlaybackQueue queue = PlaybackQueue(tracks: tracks, index: 2);
    final ValueNotifier<NowPlayingData> data = ValueNotifier<NowPlayingData>(
      NowPlayingData(
        track: tracks[2],
        isPlaying: true,
        position: 25,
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
          lyricsOf: _translatedSheet,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('第二句的译文'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('显示歌词翻译'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.byKey(const ValueKey<String>('poster-wall-settings-close')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('第二句的译文'), findsNothing, reason: '关掉之后歌词区不该再排译文');
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('poster_wall_translation'), isFalse);
  });

  testWidgets('点相邻的格子时旧卡也缩回、新卡从那一格长起来', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '同位曲目 $i', artist: '歌手 $i'),
    ];

    Future<void> open() async {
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
    }

    Future<void> tapTile(String key) async {
      final TestGesture gesture = await tester.startGesture(
        tester.getCenter(find.byKey(ValueKey<String>(key))),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.up();
      await tester.pump();
    }

    // 0:0:1 放大后的 6×6 槽位和正在播放那张（0:0:2）重合，镜头原地不动：
    // 换卡全靠两张卡——旧的缩回原位、新的从被点那一格长起来。
    await open();
    await tapTile('poster-tile-0:0:1');
    expect(
      find.byKey(const ValueKey<String>('poster-outgoing-card')),
      findsOneWidget,
      reason: '镜头不动时旧卡也要有退场，否则画面上就是「啪」地换了一张',
    );
    expect(
      find.byKey(const ValueKey<String>('poster-play-this')),
      findsOneWidget,
    );
  });

  testWidgets('点格换卡有放大动画，不是一帧到位', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '放大曲目 $i', artist: '歌手 $i'),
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

    Rect card() =>
        tester.getRect(find.byKey(const ValueKey<String>('poster-grown-card')));

    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey<String>('poster-tile-0:0:6'))),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    final Rect midway = card();
    await tester.pump(const Duration(milliseconds: 700));
    final Rect settled = card();

    expect(
      midway.width,
      lessThan(settled.width * 0.9),
      reason: '刚点下去那一帧应该还是小格大小，不是直接铺成 6×6',
    );
    expect(settled.width, closeTo(599.5, 0.5));
  });

  testWidgets('已经居中时点定位，不再重演退场（不会闪出虚影）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '定位曲目 $i', artist: '歌手 $i'),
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

    final Finder outgoing = find.byKey(
      const ValueKey<String>('poster-outgoing-card'),
    );
    expect(outgoing, findsNothing, reason: '打开时大卡就位，没有退场层');

    // 已经居中：定位只该是个空操作。以前这里会「旧卡退场 + 新卡长出」，
    // 大卡背后缩出一层半透明副本
    await tester.tap(find.byKey(const ValueKey<String>('poster-wall-locate')));
    await tester.pump();
    expect(outgoing, findsNothing, reason: '第一帧不该有退场卡');
    await tester.pump(const Duration(milliseconds: 120));
    expect(outgoing, findsNothing, reason: '动画途中也不该有退场卡');
    await tester.pump(const Duration(milliseconds: 500));
    expect(outgoing, findsNothing, reason: '整段下来都没有虚影');
  });

  testWidgets('把墙拖走之后点定位，镜头回到大卡上', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '拖走曲目 $i', artist: '歌手 $i'),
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

    Rect card() =>
        tester.getRect(find.byKey(const ValueKey<String>('poster-grown-card')));
    final Rect before = card();

    // 拖走 220px：大卡跟着墙一起挪开
    await tester.drag(
      find.byKey(const ValueKey<String>('poster-wall-gesture')),
      const Offset(-220, 0),
    );
    await tester.pumpAndSettle();
    expect(
      card().center.dx,
      lessThan(before.center.dx - 40),
      reason: '拖动之后大卡不该还在原位',
    );

    await tester.tap(find.byKey(const ValueKey<String>('poster-wall-locate')));
    await tester.pumpAndSettle();
    expect(
      card().center.dx,
      closeTo(before.center.dx, 2),
      reason: '定位要把大卡带回画面中央',
    );
    expect(card().center.dy, closeTo(before.center.dy, 2));
  });

  testWidgets('拖到别的块之后点定位，切到离画面最近的那一份拷贝', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final List<Track> tracks = <Track>[
      for (int i = 0; i < 12; i += 1)
        sampleTrack(title: '近拷贝 $i', artist: '歌手 $i'),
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

    Rect card() =>
        tester.getRect(find.byKey(const ValueKey<String>('poster-grown-card')));
    final Rect before = card();
    final Finder outgoing = find.byKey(
      const ValueKey<String>('poster-outgoing-card'),
    );

    // 横着拖过一整块：原来那张大卡已经被拖出屏幕，同一首歌在隔壁块里还有
    // 一份，那份离画面中心更近
    await tester.drag(
      find.byKey(const ValueKey<String>('poster-wall-gesture')),
      const Offset(-1300, 0),
    );
    await tester.pumpAndSettle();
    expect(card().right, lessThan(0), reason: '拖过一整块之后原来那张大卡应该在屏幕外');

    // 定位要就近换卡：不能把镜头拉回一千多像素外那张，而是切到最近的一份
    await tester.tap(find.byKey(const ValueKey<String>('poster-wall-locate')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(outgoing, findsOneWidget, reason: '最近的那份不是原来那张，应该就地换卡');

    await tester.pumpAndSettle();
    final Rect landed = card();
    expect(
      landed.center.dx,
      closeTo(before.center.dx, 2),
      reason: '换过来的那份要被摆到画面中央',
    );
    expect(landed.center.dy, closeTo(before.center.dy, 2));
  });
}
