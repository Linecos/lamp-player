import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/session_store.dart';
import 'package:lamp_player/src/app/update_check.dart';
import 'package:lamp_player/src/features/library/library_sort.dart';
import 'package:lamp_player/src/features/player/lyric_alignment.dart';
import 'package:lamp_player/src/features/player/playback_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('没有存档时返回默认会话', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SessionSnapshot snapshot = await const PrefsSessionStore().load();

    expect(snapshot.volume, 1);
    expect(snapshot.lastTrackPath, isNull);
    expect(snapshot.repeat, LoopMode.off);
    expect(snapshot.shuffle, isFalse);
    expect(snapshot.section, isNull);
    expect(snapshot.railExpanded, isTrue);
    expect(snapshot.sort, LibrarySort.title);
    expect(snapshot.coverBackfillAttempted, isFalse, reason: '老用户升级后应触发一次封面补扫');
    expect(snapshot.flowBackground, isTrue, reason: '默认开启流光背景');
    expect(snapshot.circularCovers, isFalse, reason: '圆形封面默认关闭');
    expect(snapshot.detailSort, LibrarySort.title, reason: '专辑 / 艺术家详情默认标题');
    expect(snapshot.manualSort, isNull, reason: '歌单 / 收藏默认「自定义」');
    expect(snapshot.favoriteOrder, isEmpty);
    expect(snapshot.immersive, isFalse, reason: '默认不带沉浸');
  });

  test('保存后可以完整读回', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(
      const SessionSnapshot(
        volume: 0.35,
        lastVolume: 0.35,
        lastTrackPath: '/music/夜航.mp3',
        lastPositionSecs: 42.5,
        repeat: LoopMode.one,
        shuffle: true,
        section: 'favorites',
        railExpanded: false,
        sort: LibrarySort.title,
        detailSort: LibrarySort.duration,
        detailAscending: false,
        manualSort: LibrarySort.artist,
        manualAscending: false,
        favoriteOrder: <String>['/music/a.mp3', '/music/b.mp3'],
        coverBackfillAttempted: true,
        immersive: true,
        showTranslation: false,
      ),
    );

    final SessionSnapshot snapshot = await store.load();
    expect(snapshot.volume, closeTo(0.35, 0.001));
    expect(snapshot.lastVolume, closeTo(0.35, 0.001));
    expect(snapshot.lastTrackPath, '/music/夜航.mp3');
    expect(snapshot.lastPositionSecs, closeTo(42.5, 0.001));
    expect(snapshot.repeat, LoopMode.one);
    expect(snapshot.shuffle, isTrue);
    expect(snapshot.section, 'favorites');
    expect(snapshot.railExpanded, isFalse);
    expect(snapshot.sort, LibrarySort.title);
    expect(snapshot.detailSort, LibrarySort.duration);
    expect(snapshot.detailAscending, isFalse);
    expect(snapshot.manualSort, LibrarySort.artist);
    expect(snapshot.manualAscending, isFalse);
    expect(snapshot.favoriteOrder, <String>['/music/a.mp3', '/music/b.mp3']);
    expect(snapshot.coverBackfillAttempted, isTrue);
    expect(snapshot.showTranslation, isFalse);
    expect(snapshot.immersive, isTrue, reason: '沉浸状态要能跨重启读回');
  });

  test('清掉上次曲目与分区后不再残留', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      PrefsSessionStore.lastTrackKey: '/music/夜航.mp3',
      PrefsSessionStore.sectionKey: 'history',
    });
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(const SessionSnapshot());

    final SessionSnapshot snapshot = await store.load();
    expect(snapshot.lastTrackPath, isNull);
    expect(snapshot.section, isNull);
  });

  test('启动期保存只写设置，不碰上次曲目与进度', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      PrefsSessionStore.lastTrackKey: '/music/夜航.mp3',
      PrefsSessionStore.lastPositionKey: 128.5,
    });
    const PrefsSessionStore store = PrefsSessionStore();

    // 会话还没读完：曲目未知、音量已经恢复成存档值
    await store.save(
      const SessionSnapshot(
        volume: 0.6,
        lastVolume: 0.6,
        writeLastTrack: false,
      ),
    );

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PrefsSessionStore.lastTrackKey),
      '/music/夜航.mp3',
      reason: '启动期保存不能把上次曲目冲掉',
    );
    expect(
      prefs.getDouble(PrefsSessionStore.lastPositionKey),
      128.5,
      reason: '启动期保存不能把进度冲成 0',
    );
    // 音量走新存档（整份一个 blob），读回来验
    final SessionSnapshot readBack = await store.load();
    expect(readBack.volume, closeTo(0.6, 0.001));
    expect(readBack.lastTrackPath, '/music/夜航.mp3');
    expect(readBack.lastPositionSecs, closeTo(128.5, 0.001));
  });

  test('异常音量读回时被夹到 0~1', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.volumeKey}': 1.8,
    });
    final SessionSnapshot snapshot = await const PrefsSessionStore().load();
    expect(snapshot.volume, 1);
  });

  test('静音退出后仍记得静音前的音量', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(const SessionSnapshot(volume: 0, lastVolume: 0.4));

    final SessionSnapshot snapshot = await store.load();
    expect(snapshot.volume, 0, reason: '启动时应保持静音');
    expect(snapshot.lastVolume, closeTo(0.4, 0.001), reason: '取消静音回到 40%');
  });

  test('无法识别的排序方式回退到默认顺序', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.sortKey}': 'unknown',
    });

    final SessionSnapshot snapshot = await const PrefsSessionStore().load();
    expect(snapshot.sort, LibrarySort.title);
  });

  test('「最近添加」仍能被存档解析', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.sortKey}': 'added',
    });

    final SessionSnapshot snapshot = await const PrefsSessionStore().load();
    expect(snapshot.sort, LibrarySort.added);
  });

  test('流光背景偏好可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(const SessionSnapshot(flowBackground: false));
    expect((await store.load()).flowBackground, isFalse);

    await store.save(const SessionSnapshot(flowBackground: true));
    expect((await store.load()).flowBackground, isTrue);
  });

  test('圆形封面偏好可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(const SessionSnapshot(circularCovers: true));
    expect((await store.load()).circularCovers, isTrue);

    await store.save(const SessionSnapshot(circularCovers: false));
    expect((await store.load()).circularCovers, isFalse);
  });

  test('自动检查更新的开关、频率与上次检查时间可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    final SessionSnapshot initial = await store.load();
    expect(initial.autoUpdateCheck, isFalse, reason: '默认不主动联网');
    expect(initial.updateCheckPeriod, UpdateCheckPeriod.daily);
    expect(initial.lastUpdateCheckAt, isNull);

    final DateTime checkedAt = DateTime(2026, 11, 20, 9, 30);
    await store.save(
      SessionSnapshot(
        autoUpdateCheck: true,
        updateCheckPeriod: UpdateCheckPeriod.weekly,
        lastUpdateCheckAt: checkedAt,
      ),
    );

    final SessionSnapshot restored = await store.load();
    expect(restored.autoUpdateCheck, isTrue);
    expect(restored.updateCheckPeriod, UpdateCheckPeriod.weekly);
    expect(
      restored.lastUpdateCheckAt,
      DateTime.fromMillisecondsSinceEpoch(checkedAt.millisecondsSinceEpoch),
      reason: '按 epoch 毫秒存，读回来必须同一时刻',
    );
  });

  test('认不出的检查频率回落到每天', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.updateCheckPeriodKey}': 'hourly',
    });
    expect(
      (await const PrefsSessionStore().load()).updateCheckPeriod,
      UpdateCheckPeriod.daily,
    );
  });

  test('坏掉的上次检查时间当作从没查过', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.lastUpdateCheckKey}': -5,
    });
    expect((await const PrefsSessionStore().load()).lastUpdateCheckAt, isNull);
  });

  test('歌词对齐方式可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    expect(
      (await store.load()).lyricAlignment,
      LyricAlignment.center,
      reason: '没有存档时默认居中',
    );

    await store.save(
      const SessionSnapshot(lyricAlignment: LyricAlignment.right),
    );
    expect((await store.load()).lyricAlignment, LyricAlignment.right);
  });

  test('认不出的歌词对齐方式回落到居中', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'flutter.${PrefsSessionStore.lyricAlignmentKey}': 'diagonal',
    });
    expect(
      (await const PrefsSessionStore().load()).lyricAlignment,
      LyricAlignment.center,
    );
  });

  test('桌面歌词窗口位置可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    expect((await store.load()).desktopLyricX, isNull, reason: '没存过就是 null');

    await store.save(
      const SessionSnapshot(desktopLyricX: 320, desktopLyricY: 540),
    );
    final SessionSnapshot loaded = await store.load();
    expect(loaded.desktopLyricX, 320);
    expect(loaded.desktopLyricY, 540);

    // 之后清掉（窗口位置被重置）也不该残留旧的半份坐标
    await store.save(const SessionSnapshot());
    expect((await store.load()).desktopLyricX, isNull);
    expect((await store.load()).desktopLyricY, isNull);
  });

  test('桌面歌词双行与译文开关可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    final SessionSnapshot fresh = await store.load();
    expect(fresh.desktopLyricTwoLines, isFalse, reason: '默认一行，与加功能前一致');
    expect(fresh.desktopLyricTranslation, isFalse, reason: '默认不显示译文');

    await store.save(
      const SessionSnapshot(
        desktopLyricTwoLines: true,
        desktopLyricTranslation: true,
      ),
    );
    final SessionSnapshot loaded = await store.load();
    expect(loaded.desktopLyricTwoLines, isTrue);
    expect(loaded.desktopLyricTranslation, isTrue);

    await store.save(const SessionSnapshot());
    final SessionSnapshot cleared = await store.load();
    expect(cleared.desktopLyricTwoLines, isFalse);
    expect(cleared.desktopLyricTranslation, isFalse);
  });

  test('歌词字号与字重可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    final SessionSnapshot fresh = await store.load();
    expect(fresh.lyricFontSize, 22, reason: '默认字号与加设置前一致');
    expect(fresh.lyricFontWeight, 400, reason: '默认字重是常规');
    expect(fresh.desktopLyricFontWeight, 700, reason: '桌面歌词默认粗体');

    await store.save(
      const SessionSnapshot(
        lyricFontSize: 30,
        lyricFontWeight: 700,
        desktopLyricFontWeight: 400,
      ),
    );
    final SessionSnapshot loaded = await store.load();
    expect(loaded.lyricFontSize, 30);
    expect(loaded.lyricFontWeight, 700);
    expect(loaded.desktopLyricFontWeight, 400);

    // 越界的存档读回来要夹进范围
    await store.save(
      const SessionSnapshot(lyricFontSize: 99, lyricFontWeight: 1200),
    );
    final SessionSnapshot clamped = await store.load();
    expect(clamped.lyricFontSize, PrefsSessionStore.lyricFontSizeMax);
    expect(clamped.lyricFontWeight, PrefsSessionStore.lyricFontWeightMax);
  });

  test('译文显示开关可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    expect((await store.load()).showTranslation, isTrue, reason: '没有存档时默认显示译文');

    await store.save(const SessionSnapshot(showTranslation: false));
    expect((await store.load()).showTranslation, isFalse);

    await store.save(const SessionSnapshot(showTranslation: true));
    expect((await store.load()).showTranslation, isTrue);
  });

  test('歌词模糊 / 弹性滚动开关可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    final SessionSnapshot defaults = await store.load();
    expect(defaults.lyricBlur, isTrue, reason: '没有存档时两项都默认开');
    expect(defaults.lyricSpring, isTrue);

    await store.save(
      const SessionSnapshot(lyricBlur: false, lyricSpring: false),
    );
    final SessionSnapshot read = await store.load();
    expect(read.lyricBlur, isFalse);
    expect(read.lyricSpring, isFalse);
  });

  test('歌词来源优先级可以存取，坏存档会被补齐', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    expect((await store.load()).lyricSourceOrder, <String>[
      'sidecar',
      'embedded',
    ], reason: '没有存档时默认旁载优先');

    await store.save(
      const SessionSnapshot(lyricSourceOrder: <String>['embedded', 'sidecar']),
    );
    expect((await store.load()).lyricSourceOrder, <String>[
      'embedded',
      'sidecar',
    ]);

    // 老存档 / 手改过：缺的补到末尾，不认识的丢掉
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(PrefsSessionStore.lyricSourceOrderKey, <String>[
      'embedded',
      'sidecar',
      'cloud',
    ]);
    expect((await store.load()).lyricSourceOrder, <String>[
      'embedded',
      'sidecar',
    ]);

    await prefs.setStringList(PrefsSessionStore.lyricSourceOrderKey, <String>[
      'embedded',
    ]);
    expect((await store.load()).lyricSourceOrder, <String>[
      'embedded',
      'sidecar',
    ]);
  });

  test('独占输出偏好可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(const SessionSnapshot(exclusiveOutput: true));

    final SessionSnapshot snapshot = await store.load();
    expect(snapshot.exclusiveOutput, isTrue);
  });

  test('均衡器开关与各段增益可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    await store.save(
      const SessionSnapshot(
        eqEnabled: true,
        eqGains: <double>[1.5, -2.5, 0, 0, 0, 3, 0, 0, -1, 0],
      ),
    );

    final SessionSnapshot snapshot = await store.load();
    expect(snapshot.eqEnabled, isTrue);
    expect(snapshot.eqGains, <double>[1.5, -2.5, 0, 0, 0, 3, 0, 0, -1, 0]);
  });

  test('播放队列的路径与下标可以存取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();

    expect((await store.load()).queuePaths, isNull, reason: '没存过 = 老存档，恢复时走老路');

    await store.save(
      const SessionSnapshot(
        queuePaths: <String>['/music/a.mp3', '/music/b.mp3'],
        queueIndex: 1,
      ),
    );
    final SessionSnapshot loaded = await store.load();
    expect(loaded.queuePaths, <String>['/music/a.mp3', '/music/b.mp3']);
    expect(loaded.queueIndex, 1);

    // 结构没变时只带下标：路径要沿用上一次那份，不能被冲掉
    await store.save(const SessionSnapshot(queueIndex: 0));
    final SessionSnapshot again = await store.load();
    expect(again.queuePaths, <String>['/music/a.mp3', '/music/b.mp3']);
    expect(again.queueIndex, 0);

    // 清空队列要落成空列表，而不是「没存过」
    await store.save(
      const SessionSnapshot(queuePaths: <String>[], queueIndex: -1),
    );
    final SessionSnapshot cleared = await store.load();
    expect(cleared.queuePaths, isEmpty);
    expect(cleared.queueIndex, -1);
  });

  _volumeCurveMigrationTests();
}

/// 音量曲线从「滑块值=振幅」升级到三次曲线后，老存档要按等响度搬过来，
/// 否则同一个滑块值会突然安静 12 dB（用户以为音量丢了）。
void _volumeCurveMigrationTests() {
  test('老存档的音量按立方根迁移，且只迁移一次', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      PrefsSessionStore.volumeKey: 0.5,
      PrefsSessionStore.lastVolumeKey: 0.8,
    });
    const PrefsSessionStore store = PrefsSessionStore();

    final SessionSnapshot first = await store.load();
    expect(first.volume, closeTo(0.7937, 0.001), reason: 'cbrt(0.5)≈0.794');
    expect(first.lastVolume, closeTo(0.9283, 0.001), reason: 'cbrt(0.8)≈0.928');

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getInt(PrefsSessionStore.volumeCurveVersionKey),
      PrefsSessionStore.volumeCurveVersion,
      reason: '迁移后要立刻落版本号，否则每次启动都会再搬一次',
    );

    // 第二次读不能再次取立方根
    final SessionSnapshot second = await store.load();
    expect(second.volume, closeTo(first.volume, 0.0001));
  });

  test('已经是新曲线的存档原样读出', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      PrefsSessionStore.volumeKey: 0.5,
      PrefsSessionStore.volumeCurveVersionKey:
          PrefsSessionStore.volumeCurveVersion,
    });

    final SessionSnapshot snapshot = await const PrefsSessionStore().load();
    expect(snapshot.volume, 0.5);
  });

  test('保存时写入曲线版本', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    const PrefsSessionStore store = PrefsSessionStore();
    await store.save(const SessionSnapshot(volume: 0.3));

    // 版本号落在存档里，所以读回时不会再按旧曲线搬一次
    expect((await store.load()).volume, 0.3);
  });
}
