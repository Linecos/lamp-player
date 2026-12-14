import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/app/window_controls.dart';
import 'package:lamp_player/src/common/widgets/toast_pill.dart';
import 'package:lamp_player/src/app/session_store.dart';
import 'package:lamp_player/src/features/library/library_revision.dart';
import 'package:lamp_player/src/features/library/library_sort.dart';
import 'package:lamp_player/src/features/player/player_bar.dart';
import 'package:lamp_player/src/features/library/widgets/library_rail.dart';
import 'package:lamp_player/src/features/library/widgets/collection_grids.dart';
import 'package:lamp_player/src/features/library/widgets/track_list_view.dart';
import 'package:lamp_player/src/rust/api/model.dart';

import '../../support/fake_library.dart';
import '../../support/page_harness.dart';

void main() {
  testWidgets('展示曲目列表与数量', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    expect(find.text('2 首音乐'), findsOneWidget);
    expect(find.text('夜航'), findsOneWidget);
    expect(find.text('潮汐'), findsOneWidget);
    expect(find.text('夜之专辑'), findsOneWidget);
    // 两行都在虚拟列表里
    expect(find.text('03:00'), findsWidgets);
  });

  testWidgets('右键单曲可隐藏，菜单项在第一组内', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );

    final Finder row = find.text('夜航');
    final TestGesture gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await gesture.down(tester.getCenter(row));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.text('加入歌单…'), findsOneWidget);
    expect(find.text('隐藏歌曲'), findsOneWidget);
    // 文件系统那两项搬去数据编辑页的「存储信息」卡了，菜单里不该再有
    expect(find.text('在资源管理器中显示'), findsNothing);
    expect(find.text('复制文件路径'), findsNothing);
    // 位置：排在「加入歌单…」之后、「修改元数据…」之前，即恰好收掉歌单那一组的末尾
    final double removeY = tester.getCenter(find.text('隐藏歌曲')).dy;
    expect(removeY, greaterThan(tester.getCenter(find.text('加入歌单…')).dy));
    expect(removeY, lessThan(tester.getCenter(find.text('修改元数据…')).dy));

    await tester.tap(find.text('隐藏歌曲'));
    await tester.pumpAndSettle();

    expect(repository.hideTracksCalls, 1);
    expect(repository.lastHiddenPaths, hasLength(1));
    expect(find.text('夜航'), findsNothing, reason: '移除后该行应从列表消失');
    expect(find.text('潮汐'), findsOneWidget, reason: '其它曲目不受影响');
  });

  testWidgets('隐藏歌曲会广播一次曲库变化，音乐库的隐藏列表才跟着重拉', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );
    int changes = 0;
    void listener() => changes += 1;
    libraryRevision.addListener(listener);
    addTearDown(() => libraryRevision.removeListener(listener));

    final TestGesture gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await gesture.down(tester.getCenter(find.text('夜航')));
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('隐藏歌曲'));
    await tester.pumpAndSettle();

    expect(repository.hideTracksCalls, 1);
    expect(
      changes,
      greaterThan(0),
      reason: '音乐库里「被隐藏的歌曲」只在 initState 拉一次，只靠这个信号重拉',
    );
  });

  testWidgets('别处恢复隐藏歌曲后曲库自动重载', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );
    final int before = repository.loadCalls;

    // 设置页里点了「恢复」：仓库里多回一首，然后通知曲库页
    repository.tracks = <Track>[
      ...repository.tracks,
      sampleTrack(title: '回来的'),
    ];
    markLibraryChanged();
    await tester.pumpAndSettle();

    expect(repository.loadCalls, before + 1, reason: '收到通知要重新拉列表');
    expect(find.text('回来的'), findsOneWidget, reason: '恢复的曲子要立刻出现在列表里');
  });

  testWidgets('长按播放键把列表滚回当前曲目', (WidgetTester tester) async {
    final List<Track> tracks = List<Track>.generate(
      30,
      (int index) =>
          sampleTrack(title: '曲目 $index', path: '/music/track_$index.mp3'),
    );
    await pumpLibrary(tester, tracks: tracks);

    // 播放第一首，再把列表拖到底
    await tester.tap(find.text('曲目 0'));
    await tester.pumpAndSettle();

    final Finder list = find.byKey(
      const PageStorageKey<String>('tracks:music'),
    );
    // 音乐页现在带拖拽排序，列表是 ReorderableListView，不是 ListView；
    // 位置一律从 Scrollable 读，免得绑死在具体实现上
    double offset() => tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position
        .pixels;

    await tester.drag(list, const Offset(0, -2400));
    await tester.pumpAndSettle();
    final double before = offset();
    expect(before, greaterThan(200), reason: '先滚到下面才有意义');

    // 长按播放键触发定位：先确认回调确实接上了，再验证手势
    final Finder playBtn = find.byKey(
      const ValueKey<String>('player-play-pause'),
    );
    expect(
      tester.widget<PlayerBar>(find.byType(PlayerBar)).onLocateCurrent,
      isNotNull,
      reason: '播放岛应接上长按定位回调',
    );

    final TestGesture press = await tester.startGesture(
      tester.getCenter(playBtn),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await press.up();
    await tester.pumpAndSettle();

    final double after = offset();
    expect(after, lessThan(before), reason: '长按应把列表滚回当前曲目');
    expect(after, lessThan(80), reason: '第一首在列表顶部');
  });

  testWidgets('Windows 的紧凑密度下，排序按钮和「播放全部」一样高', (WidgetTester tester) async {
    // 主题用的是 VisualDensity.adaptivePlatformDensity：桌面平台取 compact，
    // 会把按钮的 minimumSize 高度再削 8（40 → 32）。排序那颗胶囊是手写的
    // Container(height: 40)，不受密度影响，于是真机上就一高一矮。
    // 测试默认跑在 android（standard），不切平台根本测不出这个差异。
    // 这变量必须在测试体结束前还原，放 addTearDown 会被框架判成「改了没还」
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await pumpLibrary(tester, tracks: twoTracks());

      final Rect playAll = tester.getRect(
        find
            .ancestor(
              of: find.text('播放全部'),
              matching: find.byType(FilledButton),
            )
            .first,
      );
      final Rect pill = tester.getRect(
        find.byKey(const ValueKey<String>('library-sort')),
      );

      expect(playAll.height, 40, reason: '桌面密度下别被 compact 削成 32');
      expect(pill.height, 40, reason: '排序胶囊本来就是 40');
      expect(
        playAll.top,
        closeTo(pill.top, 0.5),
        reason: '同一行的两个控件要顶边对齐，不然看着一高一矮',
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('排序胶囊：文字靠左、方向箭头自绘、墨迹裁在胶囊里', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    final Rect pill = tester.getRect(
      find.byKey(const ValueKey<String>('library-sort')),
    );

    // 文字块要贴着左端：左段不放前导图标，只有一层内边距
    final Rect label = tester.getRect(
      find.byKey(const ValueKey<String>('library-sort-label')),
    );
    expect(
      label.left - pill.left,
      closeTo(16, 2),
      reason: '文字到胶囊左端应当只有内边距的距离，不留给空占位',
    );

    // 方向箭头走内置字形（升序 arrow_upward / 降序 arrow_downward），
    // 且只出现一个：两段式控件里不能同时挂两个箭头
    final Finder arrow = find.descendant(
      of: find.byKey(const ValueKey<String>('library-sort')),
      matching: find.byWidgetPredicate(
        (Widget w) =>
            w is Icon &&
            (w.icon == Icons.arrow_upward || w.icon == Icons.arrow_downward),
      ),
    );
    expect(arrow, findsOneWidget);
    expect(tester.widget<Icon>(arrow).icon, Icons.arrow_upward);

    // 墨迹画在胶囊自己的透明 Material 上，才会被胶囊圆角裁住；
    // 不垫这层的话高亮一路画到 Scaffold 的 Material 上，跨出胶囊
    final Finder ink = find.descendant(
      of: find.byKey(const ValueKey<String>('library-sort')),
      matching: find.byType(Material),
    );
    expect(ink, findsOneWidget);
    expect(tester.widget<Material>(ink).type, MaterialType.transparency);

    // 左段的悬停高亮要铺满整段：InkWell 高亮跟着 child 走，
    // child 不撑到胶囊高度的话就只有贴着文字的一条
    final Iterable<Rect> inkRects = find
        .descendant(
          of: find.byKey(const ValueKey<String>('library-sort')),
          matching: find.byType(InkWell),
        )
        .evaluate()
        .map(
          (Element element) =>
              (element.renderObject! as RenderBox).localToGlobal(Offset.zero) &
              (element.renderObject! as RenderBox).size,
        );
    expect(inkRects, isNotEmpty);
    // 胶囊 40 高，但 1px 边框会把内容区压到 38：高亮铺满内容区就是对的
    final double innerHeight = pill.height - 2;
    expect(
      inkRects.every((Rect rect) => (rect.height - innerHeight).abs() < 0.5),
      isTrue,
      reason: '两个分段的墨迹都要铺满内容区（40 减去边框）',
    );
  });

  testWidgets('定位：Ctrl+L 也能触发，目标行短暂高亮', (WidgetTester tester) async {
    final List<Track> tracks = List<Track>.generate(
      30,
      (int index) =>
          sampleTrack(title: '曲目 $index', path: '/music/track_$index.mp3'),
    );
    await pumpLibrary(tester, tracks: tracks);

    await tester.tap(find.text('曲目 0'));
    await tester.pumpAndSettle();

    final Finder list = find.byKey(
      const PageStorageKey<String>('tracks:music'),
    );
    // 收藏列表现在带拖拽把手（ReorderableListView），控制器的取法不能再写死
    // ListView：直接问滚动位置
    double listOffset() => tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position
        .pixels;

    await tester.drag(list, const Offset(0, -2400));
    await tester.pumpAndSettle();
    final double before = listOffset();
    expect(before, greaterThan(200));

    // 快捷键与按钮走同一条路径
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(listOffset(), lessThan(before), reason: 'Ctrl+L 应把列表滚回当前曲目');

    /// 目标行外面那层强调容器（静止时是透明）
    Color flashColor() {
      final BoxDecoration decoration =
          tester
                  .widget<AnimatedContainer>(
                    find
                        .ancestor(
                          of: find.text('曲目 0'),
                          matching: find.byType(AnimatedContainer),
                        )
                        .first,
                  )
                  .decoration!
              as BoxDecoration;
      return decoration.color!;
    }

    expect(flashColor().a, greaterThan(0), reason: '定位后目标行要亮一下');

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(flashColor().a, 0, reason: '短暂高亮后自动熄灭');
  });

  testWidgets('收藏分区也能定位正在播放的曲目', (WidgetTester tester) async {
    final List<Track> tracks = List<Track>.generate(
      30,
      (int index) =>
          sampleTrack(title: '曲目 $index', path: '/music/track_$index.mp3'),
    );
    await pumpLibrary(
      tester,
      tracks: tracks,
      seed: (FakeLibraryRepository repo) async {
        await repo.setFavorites(
          tracks.map((Track track) => track.path).toList(),
          true,
        );
      },
    );

    await tester.tap(find.text('曲目 0'));
    await tester.pumpAndSettle();
    await openFavorites(tester);

    final Finder list = find.byKey(
      const PageStorageKey<String>('tracks:favorites'),
    );
    // 收藏列表带拖拽把手（ReorderableListView），别再写死 ListView 取控制器
    double listOffset() => tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position
        .pixels;

    await tester.drag(list, const Offset(0, -2400));
    await tester.pumpAndSettle();
    final double before = listOffset();
    expect(before, greaterThan(200));

    // 收藏分区同样能在播放岛上长按定位（回调按分区切换）
    await tester.longPress(
      find.byKey(const ValueKey<String>('player-play-pause')),
    );
    await tester.pumpAndSettle();

    expect(listOffset(), lessThan(before), reason: '收藏分区的列表要滚回当前曲目');

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  });

  testWidgets('艺术家详情页也能定位正在播放的曲目', (WidgetTester tester) async {
    final List<Track> tracks = List<Track>.generate(
      30,
      (int index) => sampleTrack(
        title: '曲目 $index',
        path: '/music/track_$index.mp3',
        artist: '林间电台',
        album: '夜之专辑',
      ),
    );
    await pumpLibrary(tester, tracks: tracks);

    await tester.tap(find.text('曲目 0'));
    await tester.pumpAndSettle();

    // 切到艺术家分区并进详情：这里以前会提示「当前没有正在播放的曲目」
    await tester.tap(find.byIcon(Icons.person_outline));
    await tester.pumpAndSettle();
    // 播放岛的副标题也叫这个艺术家，只在艺术家网格里点
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('artists-list')),
        matching: find.text('林间电台'),
      ),
    );
    await tester.pumpAndSettle();

    final Finder list = find.byKey(
      const PageStorageKey<String>('tracks:artist:林间电台'),
    );
    await tester.drag(list, const Offset(0, -2400));
    await tester.pumpAndSettle();
    final double before = tester.widget<ListView>(list).controller!.offset;
    expect(before, greaterThan(200));

    await tester.longPress(
      find.byKey(const ValueKey<String>('player-play-pause')),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<ListView>(list).controller!.offset,
      lessThan(before),
      reason: '艺术家详情里的列表同样要滚回当前曲目',
    );
    expect(find.text('当前没有正在播放的曲目'), findsNothing);

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  });

  testWidgets('专辑详情页也能定位正在播放的曲目', (WidgetTester tester) async {
    final List<Track> tracks = List<Track>.generate(
      30,
      (int index) => sampleTrack(
        title: '曲目 $index',
        path: '/music/track_$index.mp3',
        artist: '林间电台',
        album: '夜之专辑',
      ),
    );
    await pumpLibrary(tester, tracks: tracks);

    await tester.tap(find.text('曲目 0'));
    await tester.pumpAndSettle();

    // 专辑分区改用自绘唱片图标，按侧栏文字定位
    await tester.tap(
      find.descendant(of: find.byType(LibraryRail), matching: find.text('专辑')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('albums-list')),
        matching: find.text('夜之专辑'),
      ),
    );
    await tester.pumpAndSettle();

    // 专辑分组的 key 是「艺术家\u0000专辑」拼出来的（见 albumGroupKey）
    final Finder list = find.byKey(
      const PageStorageKey<String>('tracks:album:林间电台\u0000夜之专辑'),
    );
    await tester.drag(list, const Offset(0, -2400));
    await tester.pumpAndSettle();
    final double before = tester.widget<ListView>(list).controller!.offset;
    expect(before, greaterThan(200));

    await tester.longPress(
      find.byKey(const ValueKey<String>('player-play-pause')),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<ListView>(list).controller!.offset,
      lessThan(before),
      reason: '专辑详情里的列表同样要滚回当前曲目',
    );

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  });

  testWidgets('空曲库展示空态', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: const <Track>[]);

    expect(find.text('曲库还是空的'), findsOneWidget);
    expect(find.text('重新读取'), findsOneWidget);
  });

  // 补扫前会先探目录在不在（移动硬盘拔了就别扫），所以这里用真实临时目录
  Directory tempFolder() {
    final Directory dir = Directory.systemTemp.createTempSync('lamp-backfill-');
    addTearDown(() => dir.deleteSync(recursive: true));
    return dir;
  }

  testWidgets('升级后缺封面时自动补扫已添加目录一次', (WidgetTester tester) async {
    final String folder = tempFolder().path;
    final FakeMusicFolderStore folders = FakeMusicFolderStore(
      folders: <String>[folder],
    );
    final FakeSessionStore session = FakeSessionStore(
      snapshot: const SessionSnapshot(coverBackfillAttempted: false),
    );
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
      folderStore: folders,
      sessionStore: session,
    );

    expect(repository.scannedFolders, <String>[folder]);
    expect(session.snapshot.coverBackfillAttempted, isTrue);
    expect(find.byType(ToastPill), findsNothing, reason: '补扫应静默进行');
  });

  testWidgets('补扫多个目录只在最后重载一次曲库', (WidgetTester tester) async {
    // 逐目录重载等于把整份列表（和其中的封面）重复建一遍：启动后列表连闪几下。
    // 补扫期间没有新增曲目可看，扫完统一重载一次就够。
    final String first = tempFolder().path;
    final String second = tempFolder().path;
    final FakeMusicFolderStore folders = FakeMusicFolderStore(
      folders: <String>[first, second],
    );
    final FakeSessionStore session = FakeSessionStore(
      snapshot: const SessionSnapshot(coverBackfillAttempted: false),
    );
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
      folderStore: folders,
      sessionStore: session,
    );

    expect(repository.scannedFolders, <String>[first, second]);
    expect(repository.loadCalls, 2, reason: '启动读一次 + 补扫结束统一重载一次');
  });

  testWidgets('已尝试过补扫时启动不再自动扫描', (WidgetTester tester) async {
    final String folder = tempFolder().path;
    final FakeMusicFolderStore folders = FakeMusicFolderStore(
      folders: <String>[folder],
    );
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
      folderStore: folders,
    );

    expect(repository.scannedFolders, isEmpty);
  });

  testWidgets('音乐目录不可达时这一轮不补扫，也不记为已尝试', (WidgetTester tester) async {
    // 移动硬盘 / 网络盘没挂：扫也扫不出东西，`file_size` 仍是 0；
    // 要是记了「已尝试」，盘挂回来也不会再补了
    final FakeMusicFolderStore folders = FakeMusicFolderStore(
      folders: <String>[r'D:\LampMissingFolder'],
    );
    final FakeSessionStore session = FakeSessionStore(
      snapshot: const SessionSnapshot(coverBackfillAttempted: false),
    );
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
      folderStore: folders,
      sessionStore: session,
    );

    expect(repository.scannedFolders, isEmpty);
    expect(
      session.snapshot.coverBackfillAttempted,
      isFalse,
      reason: '不可达时不能占掉这次补扫机会',
    );
  });

  // 曲库升到 v10 后老行的音质原始量全是 0，不补扫的话音质分布永远「全部未知」；
  // 封面早就补扫过（会话标志已记）也不能挡住这一次。
  testWidgets('音质原始量全为 0 时即使补扫过也再扫一次', (WidgetTester tester) async {
    final String folder = tempFolder().path;
    final FakeMusicFolderStore folders = FakeMusicFolderStore(
      folders: <String>[folder],
    );
    final FakeSessionStore session = FakeSessionStore(
      snapshot: const SessionSnapshot(coverBackfillAttempted: true),
    );
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: '甲', fileSize: 0),
        sampleTrack(title: '乙', fileSize: 0),
      ],
      folderStore: folders,
      sessionStore: session,
    );

    expect(repository.scannedFolders, <String>[folder]);
    expect(find.byType(ToastPill), findsNothing, reason: '补扫应静默进行');
  });

  testWidgets('空曲库可添加音乐目录并触发扫描', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: const <Track>[],
      directoryPicker: () async => ' /music ',
    );

    await tester.tap(find.text('添加音乐目录'));
    await tester.pumpAndSettle();

    expect(repository.scannedFolders, <String>['/music']);
    expect(repository.loadCalls, 2, reason: '扫描后应重新读取曲库');
    expect(find.textContaining('扫描完成'), findsOneWidget);

    // 一次性反馈：停留一会儿就自己消失，不再像以前那样占着一条常驻 banner
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.textContaining('扫描完成'), findsNothing);
  });

  testWidgets('读取失败展示错误态，重试后恢复', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
      configure: (FakeLibraryRepository repo) {
        repo.loadError = Exception('数据库打不开');
      },
    );

    expect(find.text('曲库读取失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    repository.loadError = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('夜航'), findsOneWidget);
  });

  testWidgets('搜索平时收成右上角放大镜，点开向左展开', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    final Finder area = find.byKey(
      const ValueKey<String>('library-search-area'),
    );
    final Finder toggle = find.byKey(
      const ValueKey<String>('library-search-toggle'),
    );

    // 收起态：只剩一个按钮的槽位（与窗口按钮同宽，中心距才相等）
    final Rect collapsed = tester.getRect(area);
    expect(collapsed.width, closeTo(46, 0.5), reason: '平时不该占一整条顶栏');
    expect(toggle, findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final Rect opened = tester.getRect(area);
    expect(opened.width, greaterThan(200), reason: '点开后向左展开');
    expect(
      opened.right,
      closeTo(collapsed.right, 0.5),
      reason: '右端固定在窗口按钮左边，只往左长',
    );
    // 展开只是为了搜索：顺手就把焦点给了输入框
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
      isTrue,
    );

    // Esc：没词时交还焦点，框子跟着收起
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.getRect(area).width, closeTo(46, 0.5));
  });

  testWidgets('有搜索词时失焦不收起，否则过滤还在却看不到词', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    final Finder area = find.byKey(
      const ValueKey<String>('library-search-area'),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('library-search-toggle')),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '夜');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    // 点列表里剩下的那首（输入框失焦）
    await tester.tap(find.text('夜航').first);
    await tester.pumpAndSettle();

    expect(
      tester.getRect(area).width,
      greaterThan(200),
      reason: '过滤仍在生效，框子得一真留着，否则用户找不到「清除」',
    );
  });

  testWidgets('搜索输入防抖 300ms 后才发起请求', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );

    await tester.enterText(find.byType(TextField), '夜');
    await tester.pump(const Duration(milliseconds: 200));
    expect(repository.searchCalls, 0, reason: '防抖窗口内不应请求');

    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();

    expect(repository.searchCalls, 1);
    expect(repository.lastQuery, '夜');
    expect(find.text('找到 1 首'), findsOneWidget);
    expect(find.text('潮汐'), findsNothing);
  });

  testWidgets('拼音首字母也能搜到中文曲目', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    // 假仓库按字面匹配，'yh' 不会命中「夜航」；拼音兜底应当补上
    await tester.enterText(find.byType(TextField), 'yh');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(find.text('找到 1 首'), findsOneWidget);
    expect(find.text('夜航'), findsWidgets);
    expect(find.text('潮汐'), findsNothing);
  });

  testWidgets('搜索命中超过 500 条时提示 500+', (WidgetTester tester) async {
    final List<Track> many = <Track>[
      for (int index = 0; index < 501; index += 1)
        sampleTrack(title: '夜航 $index', path: '/music/$index.mp3'),
    ];
    await pumpLibrary(tester, tracks: many);

    await tester.enterText(find.byType(TextField), '夜航');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(find.text('找到 500+ 首（仅显示前 500）'), findsOneWidget);
  });

  testWidgets('清空搜索恢复完整列表', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    await tester.enterText(find.byType(TextField), '夜');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('潮汐'), findsNothing);

    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();

    expect(find.text('2 首音乐'), findsOneWidget);
    expect(find.text('潮汐'), findsOneWidget);
  });

  testWidgets('搜索无结果展示空态', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    await tester.enterText(find.byType(TextField), '不存在的歌');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(find.text('没有找到匹配的音乐'), findsOneWidget);
  });

  testWidgets('搜索失败展示错误态，重试后恢复', (WidgetTester tester) async {
    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );
    repository.searchError = Exception('FTS 语法错误');

    await tester.enterText(find.byType(TextField), '夜');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(find.text('搜索失败'), findsOneWidget);

    repository.searchError = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('找到 1 首'), findsOneWidget);
  });

  testWidgets('艺术家分区可聚合并进入详情、返回', (WidgetTester tester) async {
    final List<Track> tracks = <Track>[
      ...twoTracks(),
      sampleTrack(title: '灯下', artist: '林间电台', album: '夜之专辑'),
    ];
    await pumpLibrary(tester, tracks: tracks);

    await tester.tap(find.byIcon(Icons.person_outline));
    await tester.pumpAndSettle();

    expect(find.text('2 位艺术家'), findsOneWidget);
    expect(find.text('1 张专辑 · 2 首'), findsOneWidget);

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
    expect(find.byTooltip('返回'), findsOneWidget);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('2 位艺术家'), findsOneWidget);
  });

  testWidgets('艺术家详情能在歌曲与专辑之间切换', (WidgetTester tester) async {
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: '夜航', artist: '林间电台', album: '夜之专辑'),
        sampleTrack(title: '灯下', artist: '林间电台', album: '夜之专辑'),
        sampleTrack(
          title: '晨雾',
          artist: '林间电台',
          album: '晨光',
          path: '/music/晨雾.mp3',
        ),
      ],
    );
    await tester.tap(find.byIcon(Icons.person_outline));
    await tester.pumpAndSettle();

    final Rect artistCard = tester.getRect(
      find
          .ancestor(of: find.text('林间电台'), matching: find.byType(InkWell))
          .first,
    );
    await tester.tapAt(Offset(artistCard.center.dx, artistCard.top + 24));
    await tester.pumpAndSettle();

    // 头部那两个数就是入口：3 首歌曲 / 2 张专辑
    expect(find.text('3 首歌曲'), findsOneWidget);
    expect(find.text('2 张专辑'), findsOneWidget);
    // 高亮要完整包住文字：胶囊两端是半圆，左边不留白时弧线会切进第一个字
    final Rect songsButton = tester.getRect(
      find.byKey(const ValueKey<String>('artist-view-songs')),
    );
    final Rect songsText = tester.getRect(find.text('3 首歌曲'));
    expect(songsText.left - songsButton.left, greaterThanOrEqualTo(8));
    expect(songsButton.right - songsText.right, greaterThanOrEqualTo(8));
    // 默认在歌曲视图
    expect(find.byType(TrackListView), findsOneWidget);
    expect(find.byType(AlbumGridView), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('artist-view-albums')));
    await tester.pumpAndSettle();

    expect(find.byType(AlbumGridView), findsOneWidget, reason: '切到专辑视图');
    expect(find.byType(TrackListView), findsNothing);
    // 两张专辑各有卡片
    expect(find.text('夜之专辑'), findsWidgets);
    expect(find.text('晨光'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('artist-view-songs')));
    await tester.pumpAndSettle();
    expect(find.byType(TrackListView), findsOneWidget, reason: '切回歌曲视图');
  });

  testWidgets('首次进入艺术家分区直接显示真实数据，不闪空快照', (WidgetTester tester) async {
    await pumpLibrary(
      tester,
      tracks: <Track>[
        ...twoTracks(),
        sampleTrack(title: '灯下', artist: '林间电台', album: '夜之专辑'),
      ],
    );

    await tester.tap(find.byIcon(Icons.person_outline));
    // 第一帧只换侧栏高亮，第二帧才切内容
    await tester.pump();
    await tester.pump();

    expect(find.text('0 位艺术家'), findsNothing, reason: '从未访问过的分区不该用空曲库建快照');
    expect(find.text('2 位艺术家'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.text('2 位艺术家'), findsOneWidget);
  });

  testWidgets('音乐分区右键加入歌单能看到已有歌单', (WidgetTester tester) async {
    final FakePlaybackService playback = FakePlaybackService(
      isAvailable: true,
      durationSecs: 180,
    );
    await pumpLibrary(
      tester,
      tracks: twoTracks(),
      playback: playback,
      seed: (FakeLibraryRepository repo) async {
        await repo.createPlaylist('晨间');
      },
    );

    // 页面停在「音乐」分区，从未进入歌单页
    await tester.tap(find.text('夜航').first, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入歌单…'));
    await tester.pumpAndSettle();

    expect(find.text('晨间'), findsOneWidget, reason: '应能列出已有歌单');
    expect(find.text('还没有歌单，点右下角新建一个。'), findsNothing);

    await tester.tap(find.text('晨间'));
    await tester.pumpAndSettle();
    expect(find.text('已加入「晨间」'), findsOneWidget);
  });

  testWidgets('启动时恢复上次选择的排序方式', (WidgetTester tester) async {
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: 'B 曲', artist: '甲'),
        sampleTrack(title: 'A 曲', artist: '乙'),
      ],
      sessionStore: FakeSessionStore(
        snapshot: const SessionSnapshot(sort: LibrarySort.title),
      ),
    );

    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('library-sort-label')),
          )
          .data,
      '标题',
    );
    final double aY = tester.getTopLeft(find.text('A 曲')).dy;
    final double bY = tester.getTopLeft(find.text('B 曲')).dy;
    expect(aY, lessThan(bY), reason: '应按标题排序，而不是保留默认顺序');
  });

  testWidgets('切换排序方式会写回会话', (WidgetTester tester) async {
    final FakeSessionStore session = FakeSessionStore();
    await pumpLibrary(tester, tracks: twoTracks(), sessionStore: session);

    await tester.tap(find.byKey(const ValueKey<String>('library-sort')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('library-sort-item-artist')),
    );
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('library-sort-label')),
          )
          .data,
      '艺术家',
    );
    expect(session.snapshot.sort, LibrarySort.artist);
  });

  testWidgets('拖入文件夹会复用扫描流程并显示导入结果', (WidgetTester tester) async {
    final Directory dropped = Directory.systemTemp.createTempSync('lamp_drop_');
    addTearDown(() => dropped.deleteSync(recursive: true));

    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: const <Track>[],
    );

    Future<void> sendDropEvent(String method, Object arguments) async {
      final ByteData data = const StandardMethodCodec().encodeMethodCall(
        MethodCall(method, arguments),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        data,
        (ByteData? _) {},
      );
    }

    await sendDropEvent('entered', <double>[100, 100]);
    await tester.pump();
    expect(find.text('松开即可导入音乐'), findsOneWidget);

    await sendDropEvent('performOperation', <String>[dropped.path]);
    await tester.pumpAndSettle();

    expect(find.text('松开即可导入音乐'), findsNothing);
    expect(repository.scannedFolders, <String>[dropped.path]);
    expect(find.textContaining('导入完成'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('扫描后的静默刷新不会闪加载态', (WidgetTester tester) async {
    final Directory dropped = Directory.systemTemp.createTempSync(
      'lamp_silent_',
    );
    addTearDown(() => dropped.deleteSync(recursive: true));

    final FakeLibraryRepository repository = await pumpLibrary(
      tester,
      tracks: twoTracks(),
    );
    // 挂住扫描后的那次读取，模拟大曲库读得慢
    repository.loadGate = Completer<void>();

    Future<void> sendDropEvent(String method, Object arguments) async {
      final ByteData data = const StandardMethodCodec().encodeMethodCall(
        MethodCall(method, arguments),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        data,
        (ByteData? _) {},
      );
    }

    await sendDropEvent('entered', <double>[100, 100]);
    await tester.pump();
    await sendDropEvent('performOperation', <String>[dropped.path]);
    // 扫描已经结束，刷新还挂在 loadGate 上；这里不能 pumpAndSettle，
    // 扫描中的进度圈会一直转
    await tester.pump();
    await tester.pump();

    expect(repository.scannedFolders, <String>[dropped.path]);
    expect(find.text('正在读取曲库…'), findsNothing, reason: '静默刷新不该把列表换成加载态');
    expect(find.text('夜航'), findsOneWidget);
    expect(find.text('潮汐'), findsOneWidget);

    repository.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('导入完成'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('音乐页可以拖成自定义顺序，并写回会话', (WidgetTester tester) async {
    final FakeSessionStore session = FakeSessionStore();
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: 'B 曲', path: '/music/b.mp3'),
        sampleTrack(title: 'A 曲', path: '/music/a.mp3'),
        sampleTrack(title: 'C 曲', path: '/music/c.mp3'),
      ],
      sessionStore: session,
    );

    double topOf(String title) => tester.getTopLeft(find.text(title)).dy;
    final Finder sort = find.byKey(const ValueKey<String>('library-sort'));
    final Finder label = find.byKey(
      const ValueKey<String>('library-sort-label'),
    );

    // 默认按标题：A 在 B 前
    expect(tester.widget<Text>(label).data, '标题');
    expect(topOf('A 曲'), lessThan(topOf('B 曲')));

    // 菜单里和歌单 / 收藏一样有「自定义」
    await tester.tap(sort);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('library-sort-item-manual')),
      findsOneWidget,
      reason: '音乐页的排序菜单应当和歌单 / 收藏一样有「自定义」',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('library-sort-item-manual')),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(label).data, '自定义');

    // 拖：把最后一行拖到最前（标题序 A、B、C → C、A、B）
    final TrackListView list = tester.widget<TrackListView>(
      find.byWidgetPredicate(
        (Widget w) =>
            w is TrackListView &&
            w.storageKey is PageStorageKey<String> &&
            (w.storageKey! as PageStorageKey<String>).value == 'tracks:music',
      ),
    );
    expect(list.onReorder, isNotNull, reason: '音乐页要有六点抓手');
    list.onReorder!(2, 0);
    await tester.pumpAndSettle();

    expect(tester.widget<Text>(label).data, '自定义');
    expect(session.snapshot.musicOrder, <String>[
      '/music/c.mp3',
      '/music/a.mp3',
      '/music/b.mp3',
    ], reason: '自定义顺序 = 当前列表拖完的结果');
    expect(topOf('C 曲'), lessThan(topOf('A 曲')));
  });

  testWidgets('搜索时不给拖：那是子集，顺序没意义', (WidgetTester tester) async {
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: '夜航', path: '/music/夜航.mp3'),
        sampleTrack(title: '潮汐', path: '/music/潮汐.mp3'),
      ],
    );

    TrackListView listView() => tester.widget<TrackListView>(
      find.byWidgetPredicate(
        (Widget w) =>
            w is TrackListView &&
            w.storageKey is PageStorageKey<String> &&
            (w.storageKey! as PageStorageKey<String>).value == 'tracks:search',
      ),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('library-search-toggle')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '夜');
    await tester.pumpAndSettle();

    expect(listView().onReorder, isNull, reason: '搜索结果是子集，拖出来的顺序没意义');
  });

  testWidgets('点播放岛上的艺术家进艺术家详情', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    // 先放一首，播放岛才有曲目
    await tester.tap(find.text('夜航').first);
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('player-bar-open-artist')),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('返回'), findsOneWidget, reason: '进了艺术家详情');
    expect(find.text('林间电台'), findsWidgets);
  });

  testWidgets('播放时窗口标题换成曲名', (WidgetTester tester) async {
    final _TitleRecordingControls controls = _TitleRecordingControls();
    await pumpLibrary(
      tester,
      playback: FakePlaybackService(isAvailable: true, durationSecs: 180),
      windowControls: controls,
      tracks: <Track>[
        sampleTrack(title: '夜航', album: '甲', path: '/music/夜航.mp3'),
        sampleTrack(title: '潮汐', album: '乙', path: '/music/潮汐.mp3'),
      ],
    );

    // 任务栏悬停卡片的抬头就是窗口标题：没曲目时保持应用名
    expect(controls.titles, isEmpty);

    await tester.tap(find.text('夜航').first);
    await tester.pump(const Duration(milliseconds: 50));
    expect(controls.titles, <String>['夜航']);
  });

  testWidgets('点专辑名跳到那张专辑的详情', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    // 专辑列只在宽布局出现；点它应当切到专辑分区、直接落到这张专辑
    await tester.tap(find.text('夜之专辑'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('返回'), findsOneWidget, reason: '进入专辑详情');
    expect(find.text('夜航'), findsWidgets, reason: '详情里是这张专辑的曲目');

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('返回'), findsNothing, reason: '退回专辑列表');
    expect(find.text('夜之专辑'), findsWidgets);
  });

  testWidgets('专辑详情的歌手名可以点进歌手详情', (WidgetTester tester) async {
    await pumpLibrary(tester, tracks: twoTracks());

    // 借「点专辑名」先进到这张专辑的详情
    await tester.tap(find.text('夜之专辑'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('返回'), findsOneWidget);

    // 副标题里的歌手名是个链接
    final Finder artist = find.byKey(
      const ValueKey<String>('album-detail-artist'),
    );
    expect(artist, findsOneWidget);
    expect(find.text('林间电台'), findsWidgets);

    await tester.tap(artist);
    await tester.pumpAndSettle();

    // 落到这位歌手的详情：头部有歌曲 / 专辑两个数字
    expect(find.byType(TrackListView), findsOneWidget);
    expect(find.text('1 首歌曲'), findsOneWidget);
    expect(find.text('1 张专辑'), findsOneWidget);

    // 返回回到的是那张专辑，不是艺术家列表
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('夜航'), findsWidgets, reason: '回到专辑详情');
  });

  testWidgets('长按序号就能拖动排序，行尾不再有六点把手', (WidgetTester tester) async {
    final FakeSessionStore session = FakeSessionStore();
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: 'A 曲', path: '/music/a.mp3', album: '甲'),
        sampleTrack(title: 'B 曲', path: '/music/b.mp3', album: '甲'),
        sampleTrack(title: 'C 曲', path: '/music/c.mp3', album: '甲'),
      ],
      sessionStore: session,
    );

    expect(
      find.byIcon(Icons.drag_indicator),
      findsNothing,
      reason: '六点把手已经从行尾撤掉',
    );
    expect(
      // 用的是自定义子类（长按 340ms），按基类判等的话 byType 匹不上
      find.byWidgetPredicate((Widget w) => w is ReorderableDragStartListener),
      findsNWidgets(3),
      reason: '每行的序号都是长按把手',
    );

    // 长按第 1 行的序号，往下拖一格（分几帧移，一次性跳过去不会被认成拖动）
    final TestGesture drag = await tester.startGesture(
      tester.getCenter(find.text('1')),
    );
    // 这里的长按是 340ms（比系统的 500ms 短），等 420ms 足够
    await tester.pump(const Duration(milliseconds: 420));
    for (int i = 0; i < 6; i += 1) {
      await drag.moveBy(const Offset(0, 12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await tester.pumpAndSettle();

    expect(session.snapshot.musicOrder, <String>[
      '/music/b.mp3',
      '/music/a.mp3',
      '/music/c.mp3',
    ], reason: 'A 拖到 B 后面：长按序号就是拖动把手');
  });

  testWidgets('启动时按会话里的自定义顺序铺开曲库', (WidgetTester tester) async {
    final FakeSessionStore session = FakeSessionStore(
      snapshot: const SessionSnapshot(
        coverBackfillAttempted: true,
        sort: null,
        musicOrder: <String>['/music/c.mp3', '/music/a.mp3', '/music/b.mp3'],
      ),
    );
    await pumpLibrary(
      tester,
      tracks: <Track>[
        sampleTrack(title: 'A 曲', path: '/music/a.mp3'),
        sampleTrack(title: 'B 曲', path: '/music/b.mp3'),
        sampleTrack(title: 'C 曲', path: '/music/c.mp3'),
      ],
      sessionStore: session,
    );

    double topOf(String title) => tester.getTopLeft(find.text(title)).dy;
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('library-sort-label')),
          )
          .data,
      '自定义',
    );
    expect(topOf('C 曲'), lessThan(topOf('A 曲')));
    expect(topOf('A 曲'), lessThan(topOf('B 曲')));
  });
}

/// 只记窗口标题的假实现（`WindowControls` 其余方法都不关心）
class _TitleRecordingControls implements WindowControls {
  final List<String> titles = <String>[];

  @override
  Future<void> setTitle(String title) async => titles.add(title);

  @override
  Future<void> minimize() async {}

  @override
  Future<bool> toggleMaximize() async => false;

  @override
  Future<bool> isMaximized() async => false;

  @override
  Future<void> close() async {}

  @override
  Future<void> startDragging() async {}

  @override
  Stream<bool> get maximizeChanges => const Stream<bool>.empty();
}
