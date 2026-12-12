import 'dart:async';
import 'dart:io' show Directory, File, Platform, Process;
import 'dart:math';
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, LogicalKeyboardKey;
import 'package:path/path.dart' as p;

import '../../app/memory_guard.dart';
import '../../app/app_toast.dart';
import '../../app/session_store.dart';
import '../../app/taskbar_thumbnail.dart';
import '../../app/update_check.dart';
import '../../app/title_bar.dart';
import '../../app/window_controls.dart';
import '../../app/tray_controller.dart';
import '../../common/common.dart';
import '../../common/frame_log.dart';
import '../../common/hang_log.dart';
import '../../common/memory_log.dart';
import '../../common/text/pinyin_key.dart';
import '../../rust/api/db.dart' as db;
import '../../rust/api/desktop_lyrics.dart' as desktop_lyrics;
import '../../rust/api/cover_override.dart' as cover_api;
import '../../rust/api/lyrics.dart' as lyrics_api;
import '../../rust/api/metadata.dart';
import '../../rust/api/model.dart';
import '../player/cover_palette.dart';
import '../settings/theme_controller.dart';
import 'widgets/cover_backdrop.dart';
import 'widgets/cover_editor_dialog.dart';
import 'widgets/cover_flight.dart';
import 'widgets/lamp_brand_mark.dart';
import 'widgets/sub_page_switcher.dart';
import 'widgets/track_metadata_pane.dart';
import '../../rust/api/player.dart' as rust;
import '../../rust/api/scan.dart' as scan;
import '../player/playback_mode.dart';
import '../player/playback_queue.dart';
import '../player/playback_service.dart';
import '../player/player_bar.dart';
import '../../app/app_lifecycle.dart';
import '../../app/image_cache_config.dart';
import '../player/artist_picker_dialog.dart';
import '../player/equalizer.dart';
import '../player/equalizer_dialog.dart';
import '../player/lyric_alignment.dart';
import '../player/lyric_source.dart';
import '../player/now_playing_page.dart';
import '../player/now_playing_route.dart';
import '../player/desktop_lyric_cue.dart';
import '../player/poster_wall_page.dart';
import '../player/queue_dialog.dart';
import '../player/shortcuts.dart';
import '../player/sleep_timer.dart';
import '../settings/shortcuts_dialog.dart';
import '../player/smtc_bridge.dart';
import '../player/spectrum_controller.dart';
import '../settings/listening_stats_repository.dart';
import '../settings/listening_stats_view.dart';
import '../settings/music_folder_store.dart';
import '../settings/settings_view.dart';
import '../settings/update_dialog.dart';
import 'drop_import.dart';
import 'library_repository.dart';
import 'library_revision.dart';
import 'library_sort.dart';
import 'music_tag.dart';
import 'playlist_io.dart';
import 'widgets/collection_grids.dart';
import 'widgets/library_rail.dart';
import 'widgets/playlist_dialogs.dart';
import 'widgets/playlist_grid.dart';
import 'widgets/quality_ring.dart';
import 'views/library_manage_view.dart';
import 'widgets/track_list_view.dart';
import '../../theme/tokens.dart';

part 'sections/output_section.dart';
part 'sections/data_section.dart';
part 'sections/directory_section.dart';
part 'sections/playback_section.dart';
part 'sections/search_section.dart';
part 'sections/selection_section.dart';
part 'sections/library_section.dart';
part 'sections/settings_section.dart';
part 'sections/history_section.dart';
part 'sections/favorites_section.dart';
part 'sections/playlists_section.dart';
part 'sections/music_section.dart';
part 'sections/artists_section.dart';
part 'sections/albums_section.dart';
part 'sections/filter_section.dart';
part 'sections/quality_section.dart';
part 'sections/folder_detail_section.dart';
part 'sections/update_section.dart';

/// 目录选择器，测试可注入假实现。
typedef DirectoryPicker = Future<String?> Function();

/// 分区详情页（专辑 / 艺术家 / 歌单）头部大封面的边长。
///
/// 128 那一档在 1180 宽的窗口里只有巴掌大，标题与统计挤在旁边像附录注释；
/// 放到 240 既明显大一档，又不会把曲目列表挤到看不见（360 在 1440×900 下
/// 只剩不到 300 高的列表区）。
const double detailCoverSize = 240;

/// 详情页头部封面的左边距：把封面顶到返回箭头那条竖线上。
///
/// 返回键是 `IconButton`，图标盒子本身相对行首内缩 12，箭头图形在 24 的图标
/// 里再留 3 左右的左边距，加起来 15；取 16 让两者视觉齐平（差 1px 看不出）。
const double _detailHeaderInset = 16;

/// 艺术家详情里看的是歌曲列表还是专辑网格。
///
/// 头部那句「N 首歌曲 · M 张专辑」原来只是说明文字，现在两个数字本身就是
/// 切换入口 —— 想说「这个人有几张专辑」就点专辑那个数。
enum _ArtistDetailView { songs, albums }

/// 主界面：侧边导航 + 顶部搜索 + 曲库 / 艺术家 / 专辑 + 底部播放条。
///
/// 状态都收敛在本页（`StatefulWidget` + `setState`），不引入第三方状态管理；
/// 数据与播放通过构造参数注入，`test/` 下可以完全脱离 Rust 运行。
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    this.repository,
    this.playbackService,
    this.directoryPicker,
    this.musicFolderStore,
    this.sessionStore,
    this.appLifecycle,
    this.windowControls,
    this.trayController,
    this.spectrum,
    this.statsRepository,
    this.musicTagLauncher,
    this.shortcuts = kDefaultShortcuts,
    this.prefetchReplayGain = true,
  });

  /// 曲库数据源；不传则走 Rust。
  final LibraryRepository? repository;

  /// 播放能力；不传则走 Rust / BASS。
  final PlaybackService? playbackService;

  /// 选择音乐目录；不传则打开系统目录选择框。
  final DirectoryPicker? directoryPicker;

  /// 已添加目录的持久化；不传则用 shared_preferences。
  final MusicFolderStore? musicFolderStore;

  /// 外部标签编辑器 MusicTag；不传则自动查找 / 让用户选 MusicTag.exe
  final MusicTagLauncher? musicTagLauncher;

  /// 播放 / 界面快捷键表；默认 [kDefaultShortcuts]。
  ///
  /// 这是给「自定义键位」留的入口：实现 `ShortcutStore` 读出用户配置后，
  /// 在这里传进来即可——曲库页与正在播放页都从这里取绑定，不用改页面代码。
  final List<ShortcutBinding> shortcuts;

  /// 音量 / 上次播放 / 分区等会话状态；不传则用 shared_preferences。
  final SessionStore? sessionStore;

  /// 应用级行为（关闭到托盘）；不传时设置页里的开关禁用
  final AppLifecycle? appLifecycle;

  /// 窗口控制；不传时走真实的 window_manager
  final WindowControls? windowControls;

  /// 托盘：把播放控制绑上去，关窗后在托盘菜单里也能暂停 / 切歌
  final TrayController? trayController;

  /// 频谱数据源；不传则不画频谱，也不会去订阅引擎流（测试默认走这条）
  final ValueListenable<List<double>>? spectrum;

  /// 听歌统计的数据源；不传则统计子界面自己走 Rust，测试注入假实现
  final ListeningStatsRepository? statsRepository;

  /// 启动后是否在后台补算曲库缺失的 ReplayGain。
  ///
  /// 关掉只影响「第一次播放前把增益准备好」，起播逻辑不受影响；测试关掉它，
  /// 免得启动就把整库曲目分析一遍、打乱分析顺序相关的断言。
  final bool prefetchReplayGain;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const Duration _searchDebounce = Duration(milliseconds: 300);

  /// 进度轮询周期。
  ///
  /// 500ms（2fps）时进度条与时间文字是一格一格挪的，看着像卡；250ms 是
  /// 「够顺滑、又不至于让 FFI 每秒跑十几次」的折中（`_ticking` 会挡重入）。
  static const Duration _pollInterval = Duration(milliseconds: 250);

  /// 桌面歌词逐字的推进节奏（约 30fps）。只在「播放中 + 这一行有逐字时间轴 +
  /// 桌面歌词开着」时才跑
  static const Duration _karaokeInterval = Duration(milliseconds: 33);

  /// 听歌时长攒够这么多秒再写库：每拍写一次会把 SQLite 打满。
  static const double _playTimeFlushSeconds = 15;

  /// 播放岛最大宽度：超过就居中收窄。
  ///
  /// 全宽岛会把滚动中的列表行整条横切，看起来像被一块板子压住；收窄到
  /// 900 后同一行在左右两侧仍然露出来，读起来是「悬浮在上面」。900 是
  /// 三段式布局的下限（左段歌词 + 右段时间都能完整显示），再窄就要开始
  /// 逐级收起右段控件了。
  static const double _playerBarMaxWidth = 900;

  /// 音量滑块的合并窗口：拖动时最多每 80ms 发一次 FFI。
  static const Duration _volumeThrottle = Duration(milliseconds: 80);

  /// 位置轮询连续失败多少次后停止（单次瞬时异常不应冻结进度条）。
  static const int _maxPollFailures = 3;

  /// 自然播完后连续多少首播放失败就停止自动跳转（避免整库损坏时空转）。
  static const int _maxAutoSkips = 5;

  late final LibraryRepository _repository =
      widget.repository ?? const RustLibraryRepository();
  late final PlaybackService _playback =
      widget.playbackService ?? const RustPlaybackService();
  late final WindowControls _windowControls =
      widget.windowControls ?? const WindowManagerControls();
  late final MusicFolderStore _folderStore =
      widget.musicFolderStore ?? const PrefsMusicFolderStore();
  late final SessionStore _sessionStore =
      widget.sessionStore ?? const PrefsSessionStore();
  late final MusicTagLauncher _musicTag =
      widget.musicTagLauncher ?? MusicTagLauncher();

  /// 系统媒体控制（媒体键 / 任务栏缩略图 / 音量浮层）
  late final SmtcBridge _media = SmtcBridge(
    onPlay: _mediaPlay,
    onPause: _mediaPause,
    onNext: _next,
    onPrevious: _previous,
    onStop: _mediaStop,
    onRepeatChanged: _mediaRepeatChanged,
    onShuffleChanged: _mediaShuffleChanged,
    onSeek: _seekFromMediaCenter,
  );

  /// 上一次推给任务栏悬停预览的封面路径：同一首的播放 / 暂停不必重读文件
  String? _taskbarCoverPath;

  /// 上一次设过的窗口标题（任务栏悬停卡片的抬头）：没变就不必再走平台通道
  String? _windowTitle;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  /// 页面级焦点节点：快捷键挂在页面内部的 `CallbackShortcuts` 上，
  /// 焦点必须留在这一层，按键才会往下派发（见 [_releaseSearchFocus]）
  final FocusNode _pageFocus = FocusNode(debugLabel: 'library-page');

  /// 搜索框此刻是否有焦点。
  ///
  /// 快捷键绑定要跟着它变：`CallbackShortcuts` 一旦命中就把事件标成**已处理**，
  /// 空格 / 方向键就再也到不了输入框——表现就是「输入框打不出空格」。所以输入
  /// 期间干脆不绑这些键，而不是绑了之后再在回调里判断要不要执行。
  bool _searchFocused = false;

  /// 搜索框是否展开。
  ///
  /// 平时顶栏右侧（窗口按钮左边）只有一个放大镜，点开才向左长出搜索框——
  /// 常驻一条通栏输入框在曲库页太占地方，而搜索是低频动作。
  bool _searchExpanded = false;

  /// 展开 / 收起的动画时长；两段（宽度与图标淡入淡出）共用同一个值
  static const Duration _searchExpandDuration = Duration(milliseconds: 220);

  /// 收起时只留一个按钮：宽度与窗口按钮的槽位一致（46），
  /// 这样四个按钮的中心距相等，看起来才是同一排控件
  static const double _searchSlotWidth = 46;

  /// 输入框（以及它外面那层裁剪容器）的高度
  static const double _searchFieldHeight = 36;

  /// 收起态圆形按钮的直径：与窗口按钮的悬停圆（32）对齐
  static const double _searchButtonDiameter = 32;

  /// 展开后的宽度上限；窗口更窄时按可用宽度收
  static const double _searchOpenWidth = 320;

  /// 顶栏给品牌（图标 + 名称）预留的宽度：搜索展开时不能压到它上面
  static const double _brandReserveWidth = 180;

  /// 播放队列：曲目顺序、循环 / 随机、上一首历史都在里面
  final PlaybackQueue _queue = PlaybackQueue();

  /// 队列结构上次落盘时的修订号；`-1` 表示还没写过（第一次保存必带路径）
  int _savedQueueRevision = -1;

  /// 会话恢复完成前不写队列：那时 `_queue` 还是空的，写下去会把存档里的队列冲掉
  bool _sessionLoaded = false;

  Timer? _debounce;
  Timer? _positionTimer;
  Timer? _volumeTimer;
  Timer? _saveTimer;
  Timer? _sessionTimer;
  double? _pendingVolume;
  int _pollFailures = 0;
  int _searchToken = 0;
  bool _ticking = false;
  bool _handlingEnd = false;

  /// 启动时恢复的位置：第一次按播放才真正 seek 到该处
  double? _pendingResumePosition;

  LibrarySection _section = LibrarySection.music;

  /// 听歌统计是否已经预热过：只在第一次进入音乐库分区时查一趟
  bool _statsPrefetched = false;

  /// 只驱动侧栏高亮的通知器：点导航时先只改它，整页不重建
  final ValueNotifier<LibrarySection> _sectionNotifier =
      ValueNotifier<LibrarySection>(LibrarySection.music);

  /// 只驱动侧栏展开 / 收起的通知器：折叠时整页不重建，
  /// 内容区宽度交给 Row 的重新布局，不必走一遍 build
  /// 侧栏展开状态的**真实来源**；`LibraryRail.expandedNotifier` 是给曲库页之外
  /// 的浮层用的镜像，两处必须一起写（见 [_toggleRailExpanded]）
  final ValueNotifier<bool> _railNotifier = LibraryRail.expandedNotifier;

  /// 内容区实际显示的分区。
  ///
  /// 切分区时先只改 [_section]（侧栏高亮立即响应点击），下一帧再更新这个字段
  /// 并换内容：新分区首次构建较重（列表 / 网格 / 图片解码），同步做会把点击的
  /// 水波纹动画压住，用户看到的就是「点了卡一下」。
  late LibrarySection _displayedSection = _section;

  /// 分区快照：访问过的分区留在这里，切回来直接复用，不必重建整棵子树。
  final Map<LibrarySection, Widget> _sections = <LibrarySection, Widget>{};
  final Map<LibrarySection, int> _sectionVersions = <LibrarySection, int>{};

  /// 每个分区快照是「列表」还是「某条详情」的签名。
  ///
  /// 列表与详情共用同一个分区、共用同一份快照缓存，只看版本号分不出来。
  /// 切分区会清掉选中，若仍拿旧快照顶着，切回来就会先闪一下之前那条详情
  /// （歌单 / 艺术家 / 专辑 / 统计都踩得到）。
  final Map<LibrarySection, String> _sectionSelections =
      <LibrarySection, String>{};

  /// 最多保留几个访问过的分区快照（含当前分区）。
  ///
  /// 每个快照是一整棵列表（Element 树 + 列表项里的封面 `Image`）。`Offstage`
  /// 不绘制，但那些 `Image` 仍 attach 着，解码结果算 live image ——
  /// **不计入** `ImageCache.maximumSizeBytes`。逛遍七个分区、各自滚一遍就是
  /// 七份，这就是「放着不动也会一路涨到 500MB」的主因。
  ///
  /// 留 3 个够覆盖「A → B → A」这类来回切；更早的丢掉，切回来重建——
  /// 数据都在内存里，不产生 IO，滚动位置由 `PageStorageKey` 恢复。
  static const int _keptSectionLimit = 3;

  /// 分区最近使用顺序，越靠前越新；配合 [_keptSectionLimit] 淘汰最早的
  final List<LibrarySection> _sectionRecency = <LibrarySection>[];

  /// 分区被「切入」的世代。跨分区切回来时 +1。
  ///
  /// 分区内部的过渡（歌单列表 ↔ 详情、设置 ↔ 统计）靠 `AnimatedSwitcher`
  /// 的 State 记住上一份内容；跨分区时这份记忆反而是负担——切回来会把
  /// 切走前的详情再淡出 180ms。用它当那层 `AnimatedSwitcher` 的 key，
  /// 只在跨分区时把它重置；同分区内来回切仍然保留过渡动画。
  final Map<LibrarySection, int> _sectionEpochs = <LibrarySection, int>{};

  /// 任何影响分区内容的状态变化都会 +1（统一走 [_update]）
  int _stateVersion = 0;

  /// 分区被整页盖住期间发生过需要分区重建的改动（换歌等），关掉页面再补。
  bool _sectionsStale = false;

  /// 上一次建分区快照时用的配色；变了就推进版本号，让快照重建
  ColorScheme? _lastSectionScheme;

  /// 刚切换过来的分区：数据虽已变化，但这一帧先显示旧快照，
  /// 等淡入结束再补，避免重建正卡在动画中间
  LibrarySection? _justSwitched;
  Timer? _sectionRefreshTimer;

  /// 切换分区时的淡入：只对新内容做不透明度合成，成本接近零
  late final AnimationController _sectionFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    value: 1,
  );

  /// 淡入用的缓出曲线：线性淡入在开头「亮起来」得太生硬
  late final Animation<double> _sectionFadeCurve = CurvedAnimation(
    parent: _sectionFade,
    curve: Curves.easeOutCubic,
  );

  /// 不透明度从 0.35 起而不是 0：切过去的第一帧若是全透明，会先闪一下
  /// 空背景再长出来，那一下比没有动画还突兀
  late final Animation<double> _sectionOpacity = Tween<double>(
    begin: 0.35,
    end: 1,
  ).animate(_sectionFadeCurve);

  /// 新分区从下方 8px 浮上来一点点。
  ///
  /// 纯淡入读起来还是「闪一下」：内容从空白里长出来没有任何方向感。加一点
  /// 上浮就有了「翻页」的感觉；位移只作用在内容区的绘制层上（下面已经有
  /// RepaintBoundary），逐帧只改矩阵，不重画。
  late final Animation<Offset> _sectionSlide = Tween<Offset>(
    begin: const Offset(0, 0.012),
    end: Offset.zero,
  ).animate(_sectionFadeCurve);
  bool _railExpanded = true;

  /// 侧栏宽度动画正在跑
  bool _railAnimating = false;
  Timer? _railSettleTimer;

  /// 隐藏分区按这个宽度布局。
  ///
  /// 取**静止时**内容区的实际宽度，和显示中的分区一模一样：这样切过去时约束
  /// 不变，整个分区子树不用重排（实测切一次省掉 150ms 上下的重排）。
  /// 以前写死「窗口宽 − 收起后的侧栏宽」，展开状态下两者差 148，于是每次
  /// 切换都要把新旧两棵子树各重排一遍。
  ///
  /// 侧栏展开 / 收起动画期间**保持旧值**：那 180ms 里内容区宽度每帧都在变，
  /// 跟着变就等于每帧把所有访问过的分区重排一遍（当年测到 20~30ms/帧）。
  double? _sectionRestWidth;

  /// 曲库列表的排序方式；`null` = **自定义**（手动拖出来的顺序）。
  ///
  /// 与歌单 / 收藏用同一种表达：在任意排序下拖一次行尾的六点抓手，顺序就
  /// 落成自定义，排序按钮也跟着变回这一项。
  LibrarySort? _sort = LibrarySort.defaultSort;

  /// 当前排序方向：true = 升序（标题 A→Z、时长短→长），false = 降序。
  ///
  /// 「最近添加」切过来时默认降序（新的在前），见 [LibrarySort.defaultAscending]。
  /// 自定义顺序下这个方向没有意义。
  bool _sortAscending = true;

  /// 专辑详情 / 艺术家详情的排序方式：默认标题 A→Z（这两处没有「自定义」，
  /// 专辑曲序本来就在音轨号里，想按 CD 顺序看就是「专辑」这一项）。
  LibrarySort _detailSort = LibrarySort.title;

  /// 上面那种排序的方向：true = 升序
  bool _detailAscending = true;

  /// 歌单详情 / 收藏的排序方式；`null` = **自定义**（手动拖出来的顺序）。
  ///
  /// 这两处的原顺序是用户自己拖的，所以「不排序」这个状态该叫自定义；
  /// 在任意排序下拖动一次六点抓手，就会落库并把排序切回这里。
  LibrarySort? _manualSort;

  /// 上面那种排序的方向：true = 升序
  bool _manualAscending = true;

  /// 收藏的自定义顺序（路径列表）；空表示还没拖过，按收藏先后显示
  List<String> _favoriteOrder = const <String>[];

  /// 曲库的自定义顺序（路径列表）；空表示还没拖过
  List<String> _musicOrder = const <String>[];

  /// 曲库按当前排序整理一份曲目；自定义（null）时按拖出来的顺序
  List<Track> _sortedTracks(Iterable<Track> tracks) {
    final LibrarySort? mode = _sort;
    if (mode == null) {
      return _applyMusicOrder(tracks);
    }
    return sortTracks(tracks, mode, ascending: _sortAscending);
  }

  /// 按自定义顺序铺开曲库：表里没有的（新扫描进来的）接在末尾。
  ///
  /// 收藏那边把新条目放**最前面**（收藏是「新的在前」），曲库反过来——新加
  /// 的歌不该插到用户已经排好的表头上。
  List<Track> _applyMusicOrder(Iterable<Track> tracks) {
    final List<String> order = _musicOrder;
    if (order.isEmpty) {
      return List<Track>.of(tracks);
    }
    final Map<String, Track> byPath = <String, Track>{
      for (final Track track in tracks) track.path: track,
    };
    final List<Track> ordered = <Track>[];
    for (final String path in order) {
      final Track? track = byPath.remove(path);
      if (track != null) {
        ordered.add(track);
      }
    }
    ordered.addAll(byPath.values);
    return ordered;
  }

  /// 专辑 / 艺术家详情按当前排序整理一份曲目
  List<Track> _sortDetailTracks(List<Track> tracks) =>
      sortTracks(tracks, _detailSort, ascending: _detailAscending);

  /// 歌单 / 收藏按当前排序整理一份曲目；自定义（null）时原样返回
  List<Track> _sortManualTracks(List<Track> tracks) {
    final LibrarySort? mode = _manualSort;
    if (mode == null) {
      return tracks;
    }
    return sortTracks(tracks, mode, ascending: _manualAscending);
  }

  /// 切换专辑 / 艺术家详情的排序
  void _changeDetailSort(LibrarySort sort) {
    if (sort == _detailSort) {
      return;
    }
    _update(() {
      _detailSort = sort;
      _detailAscending = sort.defaultAscending;
    });
    _saveSessionNow();
  }

  void _toggleDetailSortDirection() {
    _update(() => _detailAscending = !_detailAscending);
    _saveSessionNow();
  }

  /// 切换歌单 / 收藏的排序；选「自定义」时方向不再有意义
  void _changeManualSort(LibrarySort? sort) {
    if (sort == _manualSort) {
      return;
    }
    _update(() {
      _manualSort = sort;
      if (sort != null) {
        _manualAscending = sort.defaultAscending;
      }
    });
    _saveSessionNow();
  }

  void _toggleManualSortDirection() {
    if (_manualSort == null) {
      return;
    }
    _update(() => _manualAscending = !_manualAscending);
    _saveSessionNow();
  }

  /// 两条曲目列表的路径顺序是否完全一致
  bool _sameTrackOrder(List<Track> a, List<Track> b) {
    if (a.length != b.length) {
      return false;
    }
    for (int i = 0; i < a.length; i += 1) {
      if (a[i].path != b[i].path) {
        return false;
      }
    }
    return true;
  }

  List<Track> _tracks = const <Track>[];

  /// 音质子界面：非空表示音乐库分区里正开着某一档的曲目子页。
  ///
  /// 点环形图的扇区 / 图例进来，不再是「切到音乐分区 + 挂筛选胶囊」——
  /// 那样会占掉整个音乐页，只能靠 × 恢复。
  AudioQuality? _qualityDetail;

  /// 目录子页：非空表示音乐库分区里正开着某个目录的曲目列表。
  String? _folderDetail;

  /// 分档结果与统计，按 `_tracks` 的对象身份缓存
  Map<AudioQuality, List<Track>>? _qualityBuckets;
  List<Track>? _qualityBucketsSource;
  QualityBreakdown? _qualityBreakdownCache;
  List<Track>? _qualityBreakdownSource;

  /// 曲库加载的请求代次。
  ///
  /// 扫描结束后的静默刷新、`libraryChanged` 通知、手动重读可能同时发出，
  /// 只认最后一次发起的那个结果；否则先发后返的旧数据会把新列表盖回去。
  int _loadTracksGeneration = 0;
  List<Track>? _results;
  String _query = '';
  bool _loading = true;
  bool _searching = false;

  /// 命中数超过单次上限（500）时为 true，避免把「只显示前 500 首」说成正好 500 首
  bool _searchTruncated = false;
  bool _scanning = false;

  /// 扫描超过一小段时间才把「正在扫描」画出来。
  ///
  /// 增量扫描常常几十毫秒就结束，副标题「125 首 → 正在扫描… → 125 首」
  /// 一闪而过，看着像页面在抖。短扫描干脆什么都不显示。
  bool _scanSlow = false;
  Timer? _scanSlowTimer;
  bool _backfillingCovers = false;
  bool _coverBackfillAttempted = false;
  String? _lastScanFolder;
  List<String> _folders = const <String>[];
  Object? _scanError;
  Object? _error;
  Object? _searchError;

  String? _selectedArtist;

  /// 列表 → 详情时正在飞的封面的标识：详情头部据此先不画，等飞行落地再显示
  Object? _coverFlightTag;

  /// 详情头部封面的位置，也就是飞行的终点
  final GlobalKey _artistDetailCoverKey = GlobalKey();
  final GlobalKey _albumDetailCoverKey = GlobalKey();
  final GlobalKey _playlistDetailCoverKey = GlobalKey();

  /// 播放岛：飞行层要按它的真实矩形挖洞（宽度封顶居中、底边还留了外边距）
  final GlobalKey _playerBarKey = GlobalKey();

  /// 正在跑的飞行层。页面销毁时要撤回，否则 Overlay 上会留一张永远飞不完的图
  VoidCallback? _cancelCoverFlight;

  /// 各卡片封面的位置（进详情那一刻量的）：退回列表时封面飞回这里。
  ///
  /// 退出时列表刚重建、「卡片」还没布局好，量不到；而这个位置在详情期间不会变
  /// （列表本身不滚，滚动位置由 PageStorageKey 接着），直接用记下的就行。
  final Map<String, Rect> _coverOrigins = <String, Rect>{};

  /// 起飞时卡片所在滚动视口的可见矩形。返程时用它把被挡住的那半边渐隐回去，
  /// 落在卡片上的那一帧才和真实封面（被视口切过）严丝合缝
  final Map<String, Rect?> _coverViewports = <String, Rect?>{};
  String? _selectedAlbumKey;

  /// 跨分区点进详情时的来源分区。
  ///
  /// 「在歌单里点某一首的专辑名」会切到专辑分区进那张专辑的详情，此时按返回
  /// 该回到歌单、而不是专辑列表。手动点侧栏、或在分区内部自己点开的详情不
  /// 记来源（为 null）。
  LibrarySection? _detailReturnSection;

  /// 退回来源时要还原的详情状态（例如刚才那个歌单还开着）。
  ///
  /// 换分区时页面会统一把各个详情字段清空，所以来源页自己的层级得先存一份，
  /// 回来那一帧再塞回去（见 [_selectSection] 的 `restore`）。
  VoidCallback? _detailReturnRestore;

  Set<String> _favoritePaths = <String>{};
  bool _favoritesLoading = false;
  Object? _favoritesError;
  List<Track> _favoriteTracks = const <Track>[];

  List<Track> _historyTracks = const <Track>[];
  bool _historyLoading = false;
  Object? _historyError;

  /* -------------------------------------------------------------- 多选 */

  /// 多选模式：进入后行首出现复选框，点击行只改选择、不播放
  bool _selectionMode = false;
  Set<String> _selectedPaths = <String>{};

  /// Shift 范围选择的起点
  String? _selectionAnchorPath;

  /* ------------------------------------------------------ 缺失文件清理 */

  bool _pruningMissing = false;
  int? _prunedMissingCount;
  Object? _pruneMissingError;

  List<Playlist> _playlists = const <Playlist>[];
  bool _playlistsLoading = false;
  Object? _playlistsError;
  int? _selectedPlaylistId;
  List<Track> _playlistTracks = const <Track>[];

  /// 正在把拖拽结果写回数据库：期间先摘掉把手，避免二次拖动打架
  bool _playlistReordering = false;

  /// 频谱流当前是否已订阅：只在放歌时开，暂停就关
  bool _spectrumActive = false;
  bool _playlistTracksLoading = false;
  Object? _playlistTracksError;

  /// 音乐库分区里是否正开着「听歌统计」子界面。
  ///
  /// 只在打开时构建它（关掉即销毁）：统计要查四次库、还要铺一年热力图，
  /// 没进来没必要留着。
  bool _libraryStatsOpen = false;

  Track? _currentTrack;
  bool _isPlaying = false;
  bool _isAvailable = false;
  bool _seeking = false;

  /// 拖动开始前的位置：seek 失败时界面要退回这里，不能停在假位置上
  double? _seekOrigin;
  double _position = 0;
  double _duration = 0;

  /// 睡眠定时：到点自动暂停。
  ///
  /// 由本页持有而不是播放页：播放页一关就销毁，而定时恰恰是关掉界面
  /// （按 Esc 回曲库继续听）之后才要生效。
  late final SleepTimer _sleepTimer = SleepTimer(
    isPlaying: () => _isPlaying,
    position: () => _position,
    duration: () => _duration,
    pause: () => _playback.pause(),
    onFired: _showMessage,
  );

  /// 听歌时长累计：当前曲目 + 本地日期 + 尚未写库的秒数（含小数）。
  String? _playSessionPath;
  int _playSessionDay = 0;
  double _playSessionSeconds = 0;

  /// 本轮播放（一次起播）真正听过的秒数。
  ///
  /// 只累加「自然推进」的增量：seek 跳变不算听过，暂停期间也不涨。
  /// 次数与时长两个门槛都按它判，所以拖回、暂停、跳着听都不会骗到统计。
  double _playedSinceStart = 0;

  /// 本轮播放是否已经记过一次「播放次数」；起播时清零
  bool _playCountedThisStart = false;

  /// 听过全曲的多少比例才记一次播放次数
  static const double _playCountRatio = 0.5;

  /// 听过多少比例之后才开始累计听歌时长（前四分之一整段不计）
  static const double _playTimeRatio = 0.25;

  /// 上一次轮询到的位置，用来算「这一拍真正听了多久」。
  double _lastPollPosition = 0;

  /// 音量（滑块语义 0..1）。
  ///
  /// 用 notifier 而不是普通字段：拖动滑块时只重建播放条的音量控件，
  /// 不推进 `_stateVersion`——否则当前分区（可能是一整页封面网格）会被重建。
  final ValueNotifier<double> _volumeNotifier = ValueNotifier<double>(1);
  double get _volume => _volumeNotifier.value;
  set _volume(double value) => _volumeNotifier.value = value;

  double _lastVolume = 1;
  bool _engineNoticeShown = false;

  /// 键盘调音量时让播放条弹出音量浮层（只有悬停才显示，快捷键下看不见百分比）
  final VolumePanelPeek _volumePeek = VolumePanelPeek();

  /// 是否请求 WASAPI 独占输出（偏好；设备不支持时引擎会回落共享）
  bool _exclusive = false;

  /// 拼音键缓存（path → 全拼|首字母）。
  ///
  /// 由后台分帧预热（一次 200 条）：万级曲库同步构建会把 UI 卡住几百毫秒。
  /// 曲库整体换新（扫描 / 重扫）时必须清空——标签可能已经变了。
  final Map<String, String> _pinyinKeys = <String, String>{};

  /// 已预热到第几条；小于 `_tracks.length` 说明缓存还没建完
  int _pinyinWarmedCount = 0;
  bool _pinyinWarming = false;

  /// 专辑 / 艺术家 / 歌单名称的拼音键，供分区内过滤使用
  final Map<String, String> _namePinyinKeys = <String, String>{};

  /// 共享输出设备索引（`-1` = 系统默认）与可用设备列表
  int _outputDevice = -1;
  List<rust.PlayerDevice> _devices = const <rust.PlayerDevice>[];

  /// 设备列表与当前选择的通知器：正在播放页是独立路由，
  /// 父页 setState 到不了它，只能靠通知器把变化推过去
  final ValueNotifier<List<rust.PlayerDevice>> _devicesNotifier =
      ValueNotifier<List<rust.PlayerDevice>>(const <rust.PlayerDevice>[]);
  final ValueNotifier<int> _outputDeviceNotifier = ValueNotifier<int>(-1);

  /// 设置页打开时的设备轮询：热插拔系统不会主动通知
  Timer? _deviceTimer;

  /// 正在播放页打开时的设备轮询：与设置页各用一支，互不取消
  Timer? _nowPlayingDeviceTimer;

  /// 「强调色跟随封面」的节流计时器。
  ///
  /// 换主题会让整棵树重建一次（实测一次性尖峰 ~70ms，debug），连点「下一首」
  /// 时逐首换就白烧了。这里做前沿节流：第一首立刻生效，400ms 内的后续只记下
  /// 最新的那个，到点再落一次。
  Timer? _coverSeedTimer;

  /// 节流窗口里攒下的、待应用的封面色
  Color? _pendingCoverSeed;

  /// 主题控制器（「跟随封面」要用）。用 `readOf` 拿到的，不登记依赖。
  ThemeController? _theme;

  /// 上一次看到的「是否跟随封面」，用来识别开关的翻转
  bool _followCoverWasOn = false;

  /// 已经发过取色请求的曲目路径。
  ///
  /// 取色是异步的（解码 + 统计），回来时用户可能已经切到别的歌了——路径对不上
  /// 就丢掉，否则会拿 A 的封面色去配 B 的界面。
  String? _coverSeedPath;

  /// 正在播放页是否已经在路由栈上。
  ///
  /// 播放条、快捷键、托盘都能打开它，手快连点会叠出多页全屏播放页，
  /// 每页一份流光 + 歌词 + 大封面，内存成倍跳。
  bool _nowPlayingOpen = false;
  bool _posterWallOpen = false;
  bool _posterWallClosing = false;

  /// 是否按标签里的 ReplayGain 统一响度
  bool _replayGain = false;

  /// ReplayGain 的参考响度（LUFS）：-23 / -18（默认）/ -14
  double _replayGainReference = replayGainDefaultReference;

  /// ReplayGain 的峰值类型：false = 采样峰值（默认），true = 真峰值
  bool _replayGainTruePeak = false;

  /// 当前生效的键位表；会话里有自定义配置时覆盖 [LibraryPage.shortcuts]
  late List<ShortcutBinding> _shortcuts = widget.shortcuts;

  /// 现场分析出的响度与峰值缓存（路径 → 测量值），本次会话内复用
  final Map<String, rust.LoudnessAnalysis> _autoLoudness =
      <String, rust.LoudnessAnalysis>{};

  /// 正在分析的路径：后台补算与「起播后补算」撞上时共用一个任务
  final Map<String, Future<rust.LoudnessAnalysis?>> _autoLoudnessPending =
      <String, Future<rust.LoudnessAnalysis?>>{};

  /// 页面已销毁：后台补算的循环看到它就收手
  bool _warmGainsCancelled = false;

  /// 慢补时的空档计时器：销毁时取消（也让挂在空档上的循环自然停在原地）
  Timer? _warmGainTimer;

  /// 换曲交叉淡变时长（秒）；0 关闭
  double _crossfadeSeconds = 0;

  /// 关闭淡变前的时长：重新打开时恢复到它，而不是掉回默认值
  double _lastCrossfadeSeconds = 2;

  /// 音量过渡：暂停 / 停止淡出，起播与定位后淡入
  bool _volumeFade = true;

  /// 桌面歌词窗口是否打开
  bool _desktopLyrics = false;

  /// 桌面歌词字号（96 DPI 逻辑像素）与锁定状态；跟着会话存档走
  int _desktopLyricFontSize = PrefsSessionStore.desktopLyricFontSizeDefault;

  /// 桌面歌词字重（100–900）；GDI+ 按 >= 600 取粗体
  int _desktopLyricFontWeight = PrefsSessionStore.desktopLyricFontWeightDefault;

  /// 主界面歌词字号与字重
  int _lyricFontSize = PrefsSessionStore.lyricFontSizeDefault;
  int _lyricFontWeight = PrefsSessionStore.lyricFontWeightDefault;

  /// 歌词字体族名（空串 = 跟随界面字体）。主界面歌词与桌面歌词共用同一项设置。
  String _lyricFontFamily = '';
  bool _desktopLyricLocked = false;

  /// 桌面歌词是否分两行（第二行 = 下一句 / 译文）
  bool _desktopLyricTwoLines = false;

  /// 桌面歌词第二行放译文而不是下一句；只在 [_desktopLyricTwoLines] 打开时生效
  bool _desktopLyricTranslation = false;

  /// 桌面歌词窗口上次的位置（屏幕坐标）；从没显示过时是 null
  (int, int)? _desktopLyricWindow;

  /// 桌面歌词窗口按钮（上一首 / 播放暂停 / 下一首 / 关闭 / 字号 / 锁定）
  StreamSubscription<desktop_lyrics.DesktopLyricsCommand>? _lyricCommands;

  /// 当前曲目的歌词；换曲才重新读，进度轮询里只做线性查找
  lyrics_api.TrackLyrics? _lyrics;
  String? _lyricsPath;
  String _desktopLine = '';

  /// 已经推给窗口的第二行（以及当时的双行开关）：只要三者都没变就不必重发
  String _desktopSecond = '';
  bool _desktopTwoLines = false;

  /// 桌面歌词的换行调度。
  ///
  /// 引擎位置每 500ms 才读一次，靠轮询去发现换行最多会慢半拍。这里记下
  /// 「读位置那一刻的墙钟与位置」，播放中按墙钟外推当前时刻，再按歌词行的
  /// 时间戳定一个定时器到点推送——推送次数没变多（每行仍只推一次），
  /// 也没有提高轮询频率或重建次数。
  Timer? _desktopLyricTimer;

  /// 上面那个定时器对应的换行时刻（毫秒）：同一行还没到点时 `_publishProgress`
  /// 不必每拍都拆掉重建（轮询 250ms 一次，重建次数是白给的）
  int? _desktopLyricDueMs;
  DateTime? _lyricAnchorWall;
  double _lyricAnchorPosition = 0;

  /// 桌面歌词的逐字进度：当前行的字宽 / 时间轴，换行时算一次
  Timer? _karaokeTimer;
  lyrics_api.TrackLyrics? _karaokeLyrics;
  int _karaokeLineIndex = -1;
  List<int>? _karaokeTimes;
  List<double>? _karaokeWeights;
  int _karaokeEndMs = 0;

  /// 各分区列表的滚动控制：「定位正在播放」要按行高算目标偏移。
  ///
  /// 一个控制器只能挂一个 `ScrollView`，所以每个分区各备一个，按正在显示的分区取
  /// （见 [_locatableScroll]）。
  final SmoothScrollController _musicScroll = SmoothScrollController();
  final SmoothScrollController _favoritesScroll = SmoothScrollController();
  final SmoothScrollController _historyScroll = SmoothScrollController();
  final SmoothScrollController _playlistScroll = SmoothScrollController();

  /// 艺术家 / 专辑详情页的列表：详情页里也能「定位正在播放」
  final SmoothScrollController _artistScroll = SmoothScrollController();
  final SmoothScrollController _albumScroll = SmoothScrollController();

  /// 音乐库里的两个曲目子页（某一档音质 / 某个目录）：都挂同一份列表组件，
  /// 不传控制器它就会退回框架的私有控制器，滚轮又是一格一顿，所以各备一个
  final SmoothScrollController _qualityDetailScroll = SmoothScrollController();
  final SmoothScrollController _folderDetailScroll = SmoothScrollController();

  /// 子页换了内容：把共用的控制器拉回顶部。
  ///
  /// 共用控制器会记住上一个档位 / 目录的偏移，大列表再进来就会从中间开始；
  /// 挂下一帧是因为新列表要等这一帧布局完才挂得上控制器。
  void _resetDetailScroll(SmoothScrollController controller) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (controller.hasClients) {
        controller.jumpTo(0);
      }
    });
  }

  /// 刚被定位到的那一行：短暂强调一下，否则目标本来就在屏幕中间时毫无反馈
  String? _flashTrackPath;
  Timer? _flashTimer;

  /// 正在播放页是否启用封面取色流光；关闭后只保留静态取色背景
  bool _flowBackground = true;

  /// 封面是否显示成圆形（设置里的开关，默认关）
  bool _circularCovers = false;

  /// 是否在启动时自动检查新版本
  bool _autoUpdateCheck = false;

  /// 自动检查的间隔
  UpdateCheckPeriod _updatePeriod = UpdateCheckPeriod.daily;

  /// 上次成功检查更新的时间
  DateTime? _lastUpdateCheckAt;

  /// 正在检查更新：按钮转圈并禁用，避免连点发出多条请求
  bool _checkingUpdate = false;

  /// 最近一次检查结果的短句，显示在「检查更新」那一行的副标题
  String? _updateStatus;

  /// 已确认有新版本可用：设置页「检查更新」行的图标上挂圆点
  bool _updateAvailable = false;

  /// 正在播放页歌词的水平对齐（居中 / 左 / 右），按钮点一下循环。
  ///
  /// 用通知器而不是普通字段：正在播放页是独立路由，只在 push 时构建一次，
  /// 曲库页 setState 不会重建它；走通知器就只重画歌词那一块
  final ValueNotifier<LyricAlignment> _lyricAlignment =
      ValueNotifier<LyricAlignment>(LyricAlignment.center);

  /// 正在播放页是否显示译文 / 罗马音；同样走通知器，切换只重画歌词
  final ValueNotifier<bool> _showTranslation = ValueNotifier<bool>(true);

  /// 歌词远处的行是否糊开（设置项，默认开）
  ///
  /// 普通字段即可：设置页与播放页不可能同屏，改完下次进播放页就生效。
  bool _lyricBlur = true;

  /// 换行时整列是否弹簧地跟到新行（设置项，默认开）
  bool _lyricSpring = true;

  /// 歌词来源的优先级（设置项，默认旁载优先）
  ///
  /// 读取歌词的两个入口（正在播放页、桌面歌词）都要按这个顺序来；改了顺序
  /// 之后桌面歌词立刻按新顺序重读，播放页下次进入自然生效。
  List<LyricSource> _lyricSourceOrder = lyricSourceOrderDefault;

  /// 正在播放页是否停在沉浸模式。
  ///
  /// 状态放在曲库页（跨页常驻）而不是播放页自己身上：播放页是 push 出来的路由，
  /// 关掉就销毁，重进只能读到这里记住的值。跟着会话存档一起落盘。
  bool _immersive = false;

  /// 均衡器开关与 10 段增益（dB，31Hz→16kHz）
  bool _eqEnabled = false;
  List<double> _eqGains = normalizeEqGains(const <double>[]);

  /// 当前套用的预设名；null 表示手动调过
  String? _eqPresetName;

  /// 用户自存的预设（内置 5 套不在此列）
  List<EqualizerPreset> _eqCustomPresets = const <EqualizerPreset>[];
  bool _switchingOutput = false;

  /// 播放进度单独放进 notifier：轮询只刷新播放条，不重建整个曲库页面。
  final ValueNotifier<_PlaybackProgress> _progress =
      ValueNotifier<_PlaybackProgress>(const _PlaybackProgress());

  /// 正在播放页的数据源：曲目、播放状态、进度
  final ValueNotifier<NowPlayingData> _nowPlaying =
      ValueNotifier<NowPlayingData>(const NowPlayingData());

  /// 播放 / 暂停：列表里的跳动柱自己监听它。
  ///
  /// 分区按 `_stateVersion` 缓存，暂停不重建列表，所以只能推 notifier，
  /// 否则柱子会一直停在首次构建时的播放态。
  final ValueNotifier<bool> _playingNotifier = ValueNotifier<bool>(false);

  /// 是否有文件正拖在窗口上（显示导入提示）
  bool _dragging = false;

  /// 艺术家 / 专辑聚合缓存；`_tracks` 换新对象时才重算
  List<Track>? _groupedTracks;
  List<ArtistGroup>? _artistGroups;
  List<AlbumGroup>? _albumGroups;

  /// 艺术家名 → 这位艺术家的专辑（合唱曲目的专辑会挂在多个人名下）
  Map<String, List<AlbumGroup>> _artistAlbums =
      const <String, List<AlbumGroup>>{};

  /// 艺术家详情里选的是歌曲还是专辑；换一位艺术家时回到歌曲
  _ArtistDetailView _artistDetailView = _ArtistDetailView.songs;

  /// 用户自定义的艺术家封面：艺术家名 → 图片路径
  Map<String, String> _artistCovers = const <String, String>{};

  /// 用户自定义的专辑封面：专辑聚合键（见 [albumKeyOf]）→ 图片路径
  Map<String, String> _albumCovers = const <String, String>{};

  /// 用户自定义的歌单封面：歌单 id 的字符串 → 图片路径
  Map<String, String> _playlistCovers = const <String, String>{};

  /// 自定义封面的版本号：换图 / 恢复后 +1，逼分组缓存重算。
  ///
  /// 分组结果按 `_tracks` 的**对象身份**缓存（播放进度刷新时不该重算），
  /// 但封面覆盖变了 `_tracks` 并不会变——不加这个版本号，换完封面要等下次
  /// 扫描或切分区才看得出效果。
  int _coverEpoch = 0;

  /* -------------------------------------------------- 元数据编辑区块 */

  /// 正在编辑元数据的曲目；非空时内容区整块换成编辑界面（与「历史」这类
  /// 分区同级，占满右侧，不是弹窗）
  Track? _metadataTrack;

  /// 编辑界面的初始数据：进来时读一次，之后由界面自己管
  TrackTags? _metadataTags;
  String _metadataLyrics = '';
  String _metadataSource = 'none';
  bool _metadataLoading = false;

  /// 延迟显示「正在读取标签…」的定时器。
  ///
  /// 读标签是文件 IO，本地 SSD 上常常几十毫秒就回来了；立刻铺一屏占位反而
  /// 是闪一下。超过 [_metadataLoadingDelay] 还没读出来才显示占位。
  Timer? _metadataOpenTimer;

  /// 每次打开 / 关闭编辑界面自增，用来作废还在飞的读取
  int _metadataRequest = 0;

  /// 元数据编辑区的淡入淡出：和分区详情同款 180ms + 一点上浮
  late final AnimationController _metadataFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  late final Animation<double> _metadataFadeCurve = CurvedAnimation(
    parent: _metadataFade,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeOutCubic,
  );
  late final Animation<Offset> _metadataSlide = Tween<Offset>(
    begin: const Offset(0, 0.012),
    end: Offset.zero,
  ).animate(_metadataFadeCurve);

  /// 关闭动画还在播：这期间界面留着（底下分区已经放开），播完再清状态
  bool _metadataClosing = false;

  int _groupedCoverEpoch = 0;

  /// 拆到 `sections/` 的代码不能直接调 `@protected` 的 `setState`，统一走这里。
  /// 顺带推进状态版本：分区快照据此判断自己是否过期。
  void _update(VoidCallback fn) {
    if (_coveredByPage) {
      // 整页（正在播放页 / 海报墙）盖在上面：这棵树重建一遍没人看得见，
      // 却和盖在上面的那层抢同一帧（debug 实测换歌那一帧 build 70ms，
      // 其中一半是这里白做的）。字段照改，等整页关掉再补一次
      // （见 [_flushSectionsIfStale]）。
      fn();
      _sectionsStale = true;
      return;
    }
    setState(() {
      fn();
      _stateVersion += 1;
    });
  }

  /// 整页盖着：这时对底下这棵树的任何 `setState` 都是纯浪费
  bool get _coveredByPage => _posterWallOpen || _nowPlayingOpen;

  /// 被整页盖住期间攒下的分区刷新，关掉页面之后补一次。
  void _flushSectionsIfStale() {
    if (!_sectionsStale || !mounted) {
      return;
    }
    _sectionsStale = false;
    setState(() => _stateVersion += 1);
  }

  /// 只改「播放态」（`_isPlaying` / `_position` / `_duration`）时用它：不推进版本。
  ///
  /// 分区快照只关心内容本身（列表数据与 `_currentTrack` → `playingPath`），
  /// 只有列表里的跳动柱要读 `isPlaying`——暂停时它得停住。走 [_update] 的话，播放 / 暂停 / 停止 /
  /// 自然播完每一条命令都会让可见分区整体重建一次——上千行的列表、整页封面网格
  /// 重建出来的内容与上一次完全相同，纯属白做；换歌还会有两次（起播前后各一次）。
  void _updatePlayer(VoidCallback fn) {
    if (_coveredByPage) {
      fn();
      _sectionsStale = true;
      return;
    }
    setState(fn);
  }

  /// 首帧画完再探测音频引擎，避免引擎线程异常时卡住启动。
  ///
  /// `Future.delayed(Duration.zero)` 不够：零延时 timer 排在 vsync 之前，
  /// 实际仍会卡住首帧。`endOfFrame` 保证第一帧已经提交渲染后再探测。
  Future<void> _probeAvailability() async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) {
      return;
    }
    final bool available = _readAvailability();
    if (available != _isAvailable) {
      _update(() => _isAvailable = available);
    }
    // 探测晚于 _bootstrap：可用时把跳过的启动音频初始化补上
    if (available && !_startupAudioApplied) {
      _applyStartupAudio(_exclusive);
    }
  }

  /// 启动时的音频初始化：音量、输出偏好、均衡器。只做一次。
  bool _startupAudioApplied = false;

  /// 启动预加载是否已经尝试过（成功失败都算，只试一次）。
  ///
  /// 放在这里而不是 `playback_section` 的 extension 里：Dart 的 extension
  /// 不允许声明实例字段。
  bool _preloadAttempted = false;

  void _applyStartupAudio(bool exclusive) {
    _startupAudioApplied = true;
    unawaited(_applyVolume(_volume));
    // 先按偏好切输出，再刷新描述：启动时还没有曲目，切换几乎没有代价
    unawaited(_applyOutputPreference(exclusive));
    unawaited(_applyEqualizer());
    unawaited(_applyOutputDevice());
    unawaited(_applyCrossfade());
    unawaited(_applyVolumeFade());
    // 引擎已就绪：把曲库里缺的 ReplayGain 补算出来，别等第一首歌点了才开始算
    unawaited(_warmAutoGains());
    // 输出设备 / 独占模式定下来之后再预加载：这两样切换都会重开当前曲目，
    // 提前装进去等于白装一次
    _maybePreloadRestoredTrack();
  }

  /// Windows 路径大小写与分隔符不敏感：回车恢复上次曲目、
  /// 会话里存的是 `/` 还是 `\` 都不该导致「静默不恢复」
  static String _pathKey(String path) =>
      path.replaceAll('\\', '/').toLowerCase();

  static bool _samePath(String a, String b) => _pathKey(a) == _pathKey(b);

  /// 退出前落盘用的稳定引用（方法 tear-off 每次都是新对象，无法注销）
  /// 退出前把没写库的听歌时长补上：托盘退出时 `dispose` 不一定来得及跑。
  Future<void> _exitHook() async {
    await _saveSession();
    await _flushPlayTime();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 分区快照会原样复用整棵已建好的 widget，而分区里内联写的
    // `Text(style: theme.textTheme.…)` 颜色是在**建快照那一刻**定死的。
    // 主题（深浅 / 强调色）一变就得让当前分区重建一次，否则标题、副标题
    // 会停在上一种主题的颜色上（浅色下剩一片近白字、深色下剩一片灰字）。
    // 推进版本号即可，不必自己 setState：依赖变化本来就会紧接着重建。
    final ColorScheme scheme = Theme.of(context).colorScheme;
    if (_lastSectionScheme != null && scheme != _lastSectionScheme) {
      _stateVersion += 1;
    }
    _lastSectionScheme = scheme;

    // 「强调色跟随封面」在播放侧要用到主题控制器。用 readOf 而不是 maybeOf：
    // 这里只在设置切换时读一次，不应该让整个曲库页跟着每次换主题重建。
    final ThemeController? theme = ThemeScope.readOf(context);
    if (identical(theme, _theme)) {
      return;
    }
    _theme?.removeListener(_onThemeChanged);
    _theme = theme;
    _theme?.addListener(_onThemeChanged);
    _followCoverWasOn = theme?.followsCover ?? false;
  }

  /// 用户在设置里打开 / 关掉「跟随封面」时，让当前正在放的这首立刻跟上
  ///
  /// 不然要等下一首歌才生效，开关看起来像没反应。
  void _onThemeChanged() {
    final bool on = _theme?.followsCover ?? false;
    if (on == _followCoverWasOn) {
      return;
    }
    _followCoverWasOn = on;
    if (on) {
      _syncCurrentCoverSeed();
    }
  }

  /// 给当前曲目取一次封面色（仅在「跟随封面」时动手）
  ///
  /// 两个入口：用户在设置里打开跟随、以及**启动时恢复出来的曲目**。
  /// 恢复出来的曲目并没有起播，而取色原先只挂在 `_startCurrent` 上，
  /// 于是开机后主题一直停在上次的手选色 / 系统色，要等按播放或换歌才变。
  void _syncCurrentCoverSeed() {
    final Track? track = _currentTrack;
    final ThemeController? theme = _theme;
    if (track == null || theme == null || !theme.followsCover) {
      return;
    }
    _coverSeedPath = null; // 强制重取；取色有缓存，代价是一次查表
    _syncCoverSeed(track);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _searchFocus.addListener(_onSearchFocusChanged);
    // 引擎探测要 spawn 引擎线程并等就绪，音频子系统异常时会阻塞好几秒；
    // 放在首帧之后做，界面先按可用渲染，探测结果再回填
    unawaited(_probeAvailability());
    // 托盘播放控制：关窗隐藏后仍能暂停 / 切歌
    widget.trayController?.bindPlayback(
      onTogglePlay: () => unawaited(_togglePlayback()),
      onNext: () => unawaited(_next()),
      onPrevious: () => unawaited(_previous()),
    );
    // 托盘里的桌面歌词开关：和正在播放页的按钮走同一套实现
    widget.trayController?.bindDesktopLyrics(
      onToggle: () => unawaited(_setDesktopLyrics(!_desktopLyrics)),
      onToggleLock: () =>
          unawaited(_setDesktopLyricLocked(!_desktopLyricLocked)),
    );
    unawaited(_bootstrap());
    // 别的页面改了曲库（设置页恢复隐藏歌曲）时重载列表，恢复的曲子才看得见
    libraryRevision.addListener(_onLibraryChanged);
    // 系统媒体控制：失败只影响系统浮层，不影响播放
    // start 完再把播放模式推过去：此时 SMTC 会话才存在，Windows 也才会
    // 点亮浮层里的循环 / 随机按钮（启动恢复的模式不能等到切歌才同步）
    unawaited(_media.start().then((_) => _publishPlayMode()));
    // 任务栏缩略图工具栏：悬停任务栏图标出现的那三枚按钮，动作与托盘 / 媒体键同一套
    TaskbarThumbnail.init(onButtonClick: _handleTaskbarButton);
    _listenDesktopLyricCommands();
    widget.appLifecycle
      ?..addListener(_onLifecycleChanged)
      ..setBeforeExit(_exitHook);
  }

  /// 订阅桌面歌词窗口的按钮事件流。
  ///
  /// 只在用户打开桌面歌词后才有窗口可点，但流本身一直挂着：反复开关歌词时
  /// 不必重新订阅。Rust 库没初始化（单元测试）时订阅失败，忽略即可。
  void _listenDesktopLyricCommands() {
    try {
      _lyricCommands = desktop_lyrics.desktopLyricsCommands().listen(
        _handleDesktopLyricCommand,
        onError: (Object error) => debugPrint('桌面歌词事件流异常：$error'),
      );
    } catch (error) {
      debugPrint('订阅桌面歌词事件失败：$error');
    }
  }

  /// 桌面歌词窗口上的按钮：播放控制复用播放条那套实现
  void _handleDesktopLyricCommand(desktop_lyrics.DesktopLyricsCommand command) {
    switch (command) {
      case desktop_lyrics.DesktopLyricsCommand.playPause:
        unawaited(_togglePlayback());
      case desktop_lyrics.DesktopLyricsCommand.previous:
        unawaited(_previous());
      case desktop_lyrics.DesktopLyricsCommand.next:
        unawaited(_next());
      case desktop_lyrics.DesktopLyricsCommand.close:
        unawaited(_setDesktopLyrics(false));
      case desktop_lyrics.DesktopLyricsCommand.lockToggled:
        // 命令里不带值：锁定 / 字号以 Rust 侧为准，读回来写进会话
        _update(() {
          _desktopLyricLocked = desktop_lyrics.desktopLyricsLocked();
        });
        _publishProgress();
        _saveSessionNow();
      case desktop_lyrics.DesktopLyricsCommand.fontSizeChanged:
        _update(() {
          _desktopLyricFontSize = desktop_lyrics.desktopLyricsFontSize();
        });
        _saveSessionNow();
    }
  }

  /// 任务栏缩略图工具栏上的按钮：播放控制复用播放条那套实现
  void _handleTaskbarButton(TaskbarButtonAction action) {
    if (!mounted) {
      return;
    }
    switch (action) {
      case TaskbarButtonAction.prev:
        unawaited(_previous());
      case TaskbarButtonAction.toggle:
        unawaited(_togglePlayback());
      case TaskbarButtonAction.next:
        unawaited(_next());
    }
  }

  /// 关闭到托盘的开关变化：让设置页跟着刷新
  void _onLifecycleChanged() {
    if (mounted) {
      _update(() {});
    }
  }

  /// 系统报内存压力：放掉封面缓存。
  ///
  /// 可见的那几张会重新解码，但总比被系统挑一个进程杀掉强。
  @override
  void didHaveMemoryPressure() {
    trimImageCache();
  }

  @override
  void dispose() {
    _warmGainsCancelled = true;
    _warmGainTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_lyricCommands?.cancel());
    _debounce?.cancel();
    _positionTimer?.cancel();
    _volumeTimer?.cancel();
    _saveTimer?.cancel();
    _sessionTimer?.cancel();
    _sectionRefreshTimer?.cancel();
    _railSettleTimer?.cancel();
    _deviceTimer?.cancel();
    _nowPlayingDeviceTimer?.cancel();
    _coverSeedTimer?.cancel();
    _metadataOpenTimer?.cancel();
    _scanSlowTimer?.cancel();
    _metadataFade.dispose();
    libraryRevision.removeListener(_onLibraryChanged);
    _theme?.removeListener(_onThemeChanged);
    _sectionFade.dispose();
    _sleepTimer.dispose();
    _sectionNotifier.dispose();
    _devicesNotifier.dispose();
    _outputDeviceNotifier.dispose();
    if (_spectrumActive) {
      _spectrumActive = false;
      SpectrumController.instance.detach();
    }
    unawaited(_saveSession());
    unawaited(_flushPlayTime());
    widget.trayController?.unbindPlayback();
    widget.trayController?.unbindDesktopLyrics();
    widget.appLifecycle
      ?..removeListener(_onLifecycleChanged)
      ..clearBeforeExit(_exitHook);
    _cancelCoverFlight?.call();
    _cancelCoverFlight = null;
    _musicScroll.dispose();
    _favoritesScroll.dispose();
    _historyScroll.dispose();
    _playlistScroll.dispose();
    _artistScroll.dispose();
    _albumScroll.dispose();
    _qualityDetailScroll.dispose();
    _folderDetailScroll.dispose();
    _flashTimer?.cancel();
    _desktopLyricTimer?.cancel();
    _karaokeTimer?.cancel();
    unawaited(_media.dispose());
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchFocus.dispose();
    _pageFocus.dispose();
    _searchController.dispose();
    _progress.dispose();
    _nowPlaying.dispose();
    _playingNotifier.dispose();
    _volumeNotifier.dispose();
    _volumePeek.dispose();
    _lyricAlignment.dispose();
    _showTranslation.dispose();
    super.dispose();
  }

  /// 启动顺序：并行读会话与曲库，再恢复上次播放。
  ///
  /// 曲库读完才能把上次播放的路径对回 `Track`，所以恢复曲目放在两者之后。
  /// 读会话失败只会失去“记住上次”的能力，不影响曲库展示。
  /// 读取用户自定义的艺术家 / 专辑封面，并让分组缓存失效。
  ///
  /// 失败只记日志：曲库没起来（单元测试、引擎异常）时不该挡住整个界面，
  /// 拿不到就按扫描出来的封面显示，功能仍然可用。
  Future<void> _loadCoverOverrides() async {
    final List<cover_api.CoverOverride> items;
    try {
      items = await cover_api.listCoverOverrides();
    } catch (error) {
      debugPrint('读取自定义封面失败：$error');
      return;
    }
    if (!mounted) {
      return;
    }

    final Map<String, String> artists = <String, String>{};
    final Map<String, String> albums = <String, String>{};
    final Map<String, String> playlists = <String, String>{};
    for (final cover_api.CoverOverride item in items) {
      if (item.kind == 'artist') {
        artists[item.name] = item.path;
      } else if (item.kind == 'album') {
        // 库里按「专辑名 + 艺术家」两列存，内存里的分组键是两者拼起来的
        albums[albumKeyOf(item.artist, item.name)] = item.path;
      } else if (item.kind == 'playlist') {
        playlists[item.name] = item.path;
      }
    }

    _update(() {
      _artistCovers = artists;
      _albumCovers = albums;
      _playlistCovers = playlists;
      // 曲目列表没变，但封面变了：推进版本号逼分组重算
      _coverEpoch += 1;
    });
  }

  /// 把后端抛上来的异常转成一句话：`anyhow` 的消息带 `AnyhowException:` 前缀，
  /// 直接展示在提示条里很难看。
  String _errorText(Object error) {
    final String text = error.toString();
    const String prefix = 'AnyhowException: ';
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  Future<void> _bootstrap() async {
    final Future<SessionSnapshot> sessionLoader = _sessionStore.load();
    final Future<void> tracksLoader = _loadTracks();
    // 自定义封面与曲库并行读：两者互不依赖，串起来只是白等一轮 IO
    final Future<void> coversLoader = _loadCoverOverrides();
    // 读会话失败只该丢「记住上次」：漏接的话 `_sessionLoaded` 永远为 false，
    // 而 `_saveSession` 在它置位前不落盘 —— 整个会话的设置与进度都跟着丢
    SessionSnapshot snapshot;
    try {
      snapshot = await sessionLoader;
    } catch (error) {
      debugPrint('读取会话失败：$error');
      snapshot = const SessionSnapshot();
    }
    await tracksLoader;
    await coversLoader;
    if (!mounted) {
      return;
    }
    final LibrarySection section = _sectionFromName(snapshot.section);
    setState(() {
      _volume = snapshot.volume;
      // 静音退出时 volume 为 0，取消静音要回到静音前的音量而不是 100%
      _lastVolume = snapshot.lastVolume > 0
          ? snapshot.lastVolume
          : (snapshot.volume > 0 ? snapshot.volume : 1);
      _queue
        ..setRepeat(snapshot.repeat)
        ..setShuffle(snapshot.shuffle);
      // 恢复分区时三者一起就位，否则内容区还停在音乐页
      _section = section;
      _displayedSection = section;
      _sectionNotifier.value = section;
      _railExpanded = snapshot.railExpanded;
      _railNotifier.value = _railExpanded;
      _sort = snapshot.sort;
      _sortAscending = snapshot.sortAscending;
      _detailSort = snapshot.detailSort;
      _detailAscending = snapshot.detailAscending;
      _manualSort = snapshot.manualSort;
      _manualAscending = snapshot.manualAscending;
      _favoriteOrder = snapshot.favoriteOrder;
      _musicOrder = snapshot.musicOrder;
      _tracks = _sortedTracks(_tracks);
      _coverBackfillAttempted = snapshot.coverBackfillAttempted;
      _exclusive = snapshot.exclusiveOutput;
      _eqEnabled = snapshot.eqEnabled;
      _eqGains = normalizeEqGains(snapshot.eqGains);
      _eqPresetName = snapshot.eqPresetName;
      _eqCustomPresets = snapshot.eqCustomPresets;
      _outputDevice = snapshot.outputDevice;
      _outputDeviceNotifier.value = snapshot.outputDevice;
      _replayGain = snapshot.replayGain;
      _replayGainReference = snapshot.replayGainReference;
      _replayGainTruePeak = snapshot.replayGainTruePeak;
      if (snapshot.shortcutsJson.isNotEmpty) {
        _shortcuts = decodeShortcuts(snapshot.shortcutsJson);
      }
      _crossfadeSeconds = snapshot.crossfadeSeconds;
      if (snapshot.crossfadeSeconds > 0) {
        _lastCrossfadeSeconds = snapshot.crossfadeSeconds;
      }
      _volumeFade = snapshot.volumeFade;
      _desktopLyrics = snapshot.desktopLyrics;
      _desktopLyricFontSize = snapshot.desktopLyricFontSize;
      _desktopLyricFontWeight = snapshot.desktopLyricFontWeight;
      _lyricFontSize = snapshot.lyricFontSize;
      _lyricFontWeight = snapshot.lyricFontWeight;
      _lyricFontFamily = snapshot.lyricFontFamily;
      _desktopLyricLocked = snapshot.desktopLyricLocked;
      _desktopLyricTwoLines = snapshot.desktopLyricTwoLines;
      _desktopLyricTranslation = snapshot.desktopLyricTranslation;
      if (snapshot.desktopLyricX != null && snapshot.desktopLyricY != null) {
        _desktopLyricWindow = (
          snapshot.desktopLyricX!,
          snapshot.desktopLyricY!,
        );
      }
      _flowBackground = snapshot.flowBackground;
      _circularCovers = snapshot.circularCovers;
      _autoUpdateCheck = snapshot.autoUpdateCheck;
      _updatePeriod = snapshot.updateCheckPeriod;
      _lastUpdateCheckAt = snapshot.lastUpdateCheckAt;
      _lyricAlignment.value = snapshot.lyricAlignment;
      _showTranslation.value = snapshot.showTranslation;
      _lyricBlur = snapshot.lyricBlur;
      _lyricSpring = snapshot.lyricSpring;
      _lyricSourceOrder = lyricSourceOrderFromIds(snapshot.lyricSourceOrder);
      _immersive = snapshot.immersive;
      // 封面形状是全局通知器：曲库列表、播放条、正在播放页都靠它，恢复后
      // 立刻同步，免得界面先按方形画一遍再跳成圆形
      circularCovers.value = snapshot.circularCovers;
    });

    // 会话恢复了「音乐库」分区：那时不会再走一次 _selectSection，得在这里预热
    if (section == LibrarySection.library) {
      _prefetchStatsOnce();
    }

    if (!mounted) {
      return;
    }
    _restoreLastTrack(snapshot);
    _sessionLoaded = true;
    // 「动态主题色」开机即生效：恢复出来的曲目不会起播，这里主动取一次封面色
    _syncCurrentCoverSeed();
    _maybePreloadRestoredTrack();
    unawaited(_restoreDesktopLyrics());

    unawaited(_refreshFavoritePaths());
    unawaited(_loadFoldersAndMaybeBackfill());
    // 注意这里不能加「已做过就跳过」的去重：探测回调可能早于会话恢复触发，
    // 那一次带的是还没恢复完的旧偏好（比如独占开关），bootstrap 恢复完后
    // 这一次才是权威值 —— 重复下发对均衡器 / 淡变这类覆盖式设置没有副作用。
    if (_isAvailable) {
      _applyStartupAudio(snapshot.exclusiveOutput);
    }
    switch (section) {
      case LibrarySection.playlists:
        unawaited(_loadPlaylists());
      case LibrarySection.favorites:
        unawaited(_loadFavorites());
      case LibrarySection.history:
        unawaited(_loadHistory());
      default:
        break;
    }
    _sessionTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _isPlaying ? unawaited(_saveSession()) : null,
    );
    // 启动时按设置的频率自动查一次；没开开关就什么都不做
    unawaited(_maybeAutoCheckUpdates());
  }

  /// 恢复上次的播放队列、当前曲目与进度。
  ///
  /// 队列优先：上次从歌单 / 专辑开始放的，队列就是那一小份，重启后不该变成
  /// 整个曲库。队列里的路径要按曲库重建 `Track`（扫描后封面等字段会更新），
  /// 对不上的曲目（文件被删）直接跳过，当前下标跟着往前挪。
  ///
  /// 老存档没有队列：退回「整个曲库 + 上次曲目下标」的老做法。
  void _restoreLastTrack(SessionSnapshot snapshot) {
    final Track? fromQueue = _restoreQueue(snapshot);
    final Track? track = fromQueue ?? _trackByPath(snapshot.lastTrackPath);
    if (track == null) {
      return;
    }
    final double duration = track.durationSecs;
    // 位置只在恢复出来的正是上次那首时续上；当前曲目被删、顶上来的成了另一首，
    // 就从 0 开始
    final String? savedPath = snapshot.lastTrackPath;
    final double saved = savedPath != null && _samePath(track.path, savedPath)
        ? snapshot.lastPositionSecs
        : 0;
    final bool finished = duration > 0 && saved >= duration - 2;
    final double position = finished ? 0 : saved.clamp(0.0, max(duration, 0));
    if (fromQueue == null) {
      final int index = _tracks.indexWhere(
        (Track item) => _samePath(item.path, track.path),
      );
      _queue.reset(_tracks, index: index < 0 ? 0 : index);
    }
    setState(() {
      _currentTrack = track;
      _duration = duration;
      _position = position;
      _pendingResumePosition = position > 1 ? position : null;
      _isPlaying = false;
    });
    _publishProgress();
  }

  /// 按存档里的路径重建播放队列，返回恢复出来的当前曲目。
  ///
  /// 返回 `null` 表示没有可恢复的队列（老存档 / 路径全对不上），调用方走老路。
  Track? _restoreQueue(SessionSnapshot snapshot) {
    final List<String>? paths = snapshot.queuePaths;
    if (paths == null) {
      return null;
    }
    final Map<String, Track> byPath = <String, Track>{
      for (final Track track in _tracks) _pathKey(track.path): track,
    };
    final int savedIndex = snapshot.queueIndex ?? -1;
    final List<Track> restored = <Track>[];
    int index = 0;
    bool currentFound = false;
    int droppedBefore = 0;
    for (int i = 0; i < paths.length; i += 1) {
      final Track? track = byPath[_pathKey(paths[i])];
      if (track == null) {
        if (i < savedIndex) {
          droppedBefore += 1;
        }
        continue;
      }
      if (i == savedIndex) {
        index = restored.length;
        currentFound = true;
      }
      restored.add(track);
    }
    if (restored.isEmpty) {
      return null;
    }
    if (!currentFound) {
      index = (savedIndex - droppedBefore).clamp(0, restored.length - 1);
    }
    _queue.reset(restored, index: index);
    return _queue.current;
  }

  Track? _trackByPath(String? path) {
    if (path == null || path.isEmpty) {
      return null;
    }
    for (final Track track in _tracks) {
      if (_samePath(track.path, path)) {
        return track;
      }
    }
    return null;
  }

  LibrarySection _sectionFromName(String? name) {
    for (final LibrarySection section in LibrarySection.values) {
      if (section.name == name) {
        return section;
      }
    }
    return LibrarySection.music;
  }

  /// 立即写入会话状态（切歌 / 暂停 / 退出等关键时刻）。
  void _saveSessionNow() {
    _saveTimer?.cancel();
    _saveTimer = null;
    unawaited(_saveSession());
  }

  /// 合并短时间内的多次变化（例如拖动音量），避免每 80ms 写一次盘。
  void _scheduleSessionSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      _saveTimer = null;
      unawaited(_saveSession());
    });
  }

  /// 保存串行链：写盘是异步的，而 [_scheduleSessionSave]、[_saveSessionNow]、
  /// 10 秒定时器和 dispose 四个来源都会触发。不串行的话 11 个 key 的写入会交错，
  /// 可能落出「曲目是新的、位置是旧的」这种撕裂快照，重启就恢复到错的位置。
  Future<void> _saveChain = Future<void>.value();

  /// 播放命令串行链：键盘、媒体键、托盘、队列面板、自动播完都会发命令，
  /// 两个入口交错时会出现「队列被 advance 两次只播了一首」或旧曲目被重新播出。
  final _SerialChain _playChain = _SerialChain();

  /// 收藏写库串行链：快速双击会把「加收藏」和「取消收藏」两个无序 FFI 写
  /// 一起发出去，先发的后到就会让数据库终态与界面相反。
  final _SerialChain _favoriteChain = _SerialChain();

  Future<void> _saveSession() {
    // 会话还没恢复完：内存里此刻全是构造时的默认值（音量 1.0、默认排序、
    // 空 EQ、默认快捷键…），这一笔写下去等于把用户的设置和上次曲目清空。
    // 恢复完成前一律不落盘；`_bootstrap` 保证最终会置位（读会话失败也兜底）。
    if (!_sessionLoaded) {
      return _saveChain;
    }
    // 窗口位置不在 Dart 侧维护：拖动由系统处理，只能问窗口线程要
    final (int, int)? lyricPosition = _currentDesktopLyricPosition();
    // 队列结构没变就只写下标：几千首的路径每次切歌都重写一遍没意义。
    // 曲库读失败时 `_queue` 必然是空的，这时候写下去等于把存档里的队列冲掉
    final bool writeQueue = _error == null;
    final int queueRevision = _queue.structureRevision;
    final List<String>? queuePaths =
        !writeQueue || queueRevision == _savedQueueRevision
        ? null
        : _queue.tracks
              .map((Track track) => track.path)
              .toList(growable: false);
    final SessionSnapshot snapshot = SessionSnapshot(
      volume: _volume,
      lastVolume: _lastVolume,
      lastTrackPath: _currentTrack?.path,
      lastPositionSecs: _currentTrack == null ? 0 : _position,
      // 曲库读失败时曲目就是空的（恢复不出 Track），写下去等于清空上次的存档。
      // 会话本身已由函数开头的 `_sessionLoaded` 守卫挡住，这里只需再看读库结果。
      writeLastTrack: _error == null,
      repeat: _queue.repeat,
      shuffle: _queue.shuffle,
      queuePaths: queuePaths,
      queueIndex: writeQueue ? _queue.index : null,
      section: _section.name,
      railExpanded: _railExpanded,
      sort: _sort,
      sortAscending: _sortAscending,
      detailSort: _detailSort,
      detailAscending: _detailAscending,
      manualSort: _manualSort,
      manualAscending: _manualAscending,
      favoriteOrder: _favoriteOrder,
      musicOrder: _musicOrder,
      coverBackfillAttempted: _coverBackfillAttempted,
      exclusiveOutput: _exclusive,
      eqEnabled: _eqEnabled,
      eqGains: _eqGains,
      eqPresetName: _eqPresetName,
      eqCustomPresets: _eqCustomPresets,
      outputDevice: _outputDevice,
      replayGain: _replayGain,
      replayGainReference: _replayGainReference,
      replayGainTruePeak: _replayGainTruePeak,
      shortcutsJson: encodeShortcuts(_shortcuts),
      crossfadeSeconds: _crossfadeSeconds,
      volumeFade: _volumeFade,
      desktopLyrics: _desktopLyrics,
      desktopLyricFontSize: _desktopLyricFontSize,
      desktopLyricFontWeight: _desktopLyricFontWeight,
      lyricFontSize: _lyricFontSize,
      lyricFontWeight: _lyricFontWeight,
      lyricFontFamily: _lyricFontFamily,
      desktopLyricLocked: _desktopLyricLocked,
      desktopLyricX: lyricPosition?.$1,
      desktopLyricY: lyricPosition?.$2,
      desktopLyricTwoLines: _desktopLyricTwoLines,
      desktopLyricTranslation: _desktopLyricTranslation,
      flowBackground: _flowBackground,
      circularCovers: _circularCovers,
      autoUpdateCheck: _autoUpdateCheck,
      updateCheckPeriod: _updatePeriod,
      lastUpdateCheckAt: _lastUpdateCheckAt,
      lyricAlignment: _lyricAlignment.value,
      showTranslation: _showTranslation.value,
      lyricBlur: _lyricBlur,
      lyricSpring: _lyricSpring,
      lyricSourceOrder: lyricSourceOrderIds(_lyricSourceOrder),
      immersive: _immersive,
    );
    // 快照在调用时定稿，排队只影响写入时机，不会读到时才取字段。
    //
    // 单次写盘失败不能毒化整条链：链一旦变成 error future，后续 `.then` 全部跳过，
    // 之后每次会话变化都被静默丢弃，异常还会逃逸成未处理错误。所以在这里吞掉，
    // 只记日志——退出前那次保存失败也不该阻断退出。
    _saveChain = _saveChain.then((_) async {
      try {
        await _sessionStore.save(snapshot);
        _savedQueueRevision = queueRevision;
      } catch (error) {
        debugPrint('保存会话失败：$error');
      }
    });
    return _saveChain;
  }

  /* ---------------------------------------------------------------- 界面 */

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    // 放在页面根部：文本框聚焦时由 EditableText 自己消费空格与方向键，
    // 其余情况下才落到播放控制上。
    // 绑定表来自 shortcuts.dart：曲库页与正在播放页共用一份，改键只改那里。
    // 页面只负责把「动作」映射到自己能做的事上；不提供的动作不会绑定。
    final Map<ShortcutAction, VoidCallback> handlers =
        <ShortcutAction, VoidCallback>{
          ShortcutAction.togglePlay: _handleSpace,
          ShortcutAction.seekForward: () =>
              _unlessTyping(() => unawaited(_seekBy(5))),
          ShortcutAction.seekBackward: () =>
              _unlessTyping(() => unawaited(_seekBy(-5))),
          ShortcutAction.next: () => _unlessTyping(() => unawaited(_next())),
          ShortcutAction.previous: () =>
              _unlessTyping(() => unawaited(_previous())),
          ShortcutAction.volumeUp: () => _unlessTyping(() {
            _setVolume(_volume + 0.05);
            _volumePeek.peek();
          }),
          ShortcutAction.volumeDown: () => _unlessTyping(() {
            _setVolume(_volume - 0.05);
            _volumePeek.peek();
          }),
          ShortcutAction.toggleMute: _toggleMute,
          ShortcutAction.focusSearch: _focusSearch,
          ShortcutAction.locateCurrent: _locateCurrentTrack,
          ShortcutAction.mediaTogglePlay: () => unawaited(_togglePlayback()),
          ShortcutAction.mediaNext: () => unawaited(_next()),
          ShortcutAction.mediaPrevious: () => unawaited(_previous()),
        };
    // 输入框有焦点时不绑会抢输入的键（见 [_searchFocused]）
    final Map<ShortcutAction, VoidCallback> activeHandlers = _searchFocused
        ? <ShortcutAction, VoidCallback>{
            for (final ShortcutAction action in _typingSafeActions)
              if (handlers[action] != null) action: handlers[action]!,
          }
        : handlers;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        ...shortcutBindings(activeHandlers, bindings: _shortcuts),
        // 多选时 Ctrl+A 全选当前列表：表头那个复选框之外的键盘入口。
        // 搜索框有焦点时不绑——那里 Ctrl+A 是「全选输入的文字」
        if (_selectionMode && !_searchFocused)
          const SingleActivator(LogicalKeyboardKey.keyA, control: true):
              _toggleSelectAll,
        const SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            _handleEscape,
      },
      child: Focus(
        focusNode: _pageFocus,
        autofocus: true,
        child: Scaffold(
          // 岛式布局的底色：比卡片再深一档，卡片之间的缝才看得出来
          backgroundColor: scheme.surfaceContainerLowest,
          body: DropTarget(
            onDragEntered: (DropEventDetails _) => _setDragging(true),
            onDragExited: (DropEventDetails _) => _setDragging(false),
            onDragDone: (DropDoneDetails details) {
              _setDragging(false);
              unawaited(_handleDrop(details.files));
            },
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Column(
                  children: <Widget>[
                    // 顶部通栏：品牌、拖动区、搜索；窗口按钮由标题条浮层画在右端
                    _buildTopBar(context),
                    Expanded(
                      // 侧栏与主内容各是一块圆角卡片，之间留 12px 的缝
                      child: Row(
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              LibraryRail.islandGap,
                              LibraryRail.islandGap,
                              0,
                              LibraryRail.islandGap,
                            ),
                            // 高亮与展开状态各用独立通知驱动：点侧栏 / 折叠侧栏时
                            // 都不必重建整页，动画不会被「顶栏 + 播放岛 + 内容区」
                            // 的重建压住
                            child: ValueListenableBuilder<LibrarySection>(
                              valueListenable: _sectionNotifier,
                              builder:
                                  (
                                    BuildContext context,
                                    LibrarySection section,
                                    Widget? child,
                                  ) => ValueListenableBuilder<bool>(
                                    valueListenable: _railNotifier,
                                    builder:
                                        (
                                          BuildContext context,
                                          bool expanded,
                                          Widget? child,
                                        ) => LibraryRail(
                                          expanded: expanded,
                                          section: section,
                                          onSelect: _selectSection,
                                          onToggle: _toggleRail,
                                        ),
                                  ),
                            ),
                          ),
                          const SizedBox(width: LibraryRail.islandGap),
                          Expanded(child: _buildContentCard(context)),
                        ],
                      ),
                    ),
                  ],
                ),
                if (_dragging) const _DropOverlay(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 图片选择器只列常见位图：svg / heic 解不出来，选进来只会得到一个
  /// 「不是有效的图片」的提示。
  static const XTypeGroup _coverTypeGroup = XTypeGroup(
    label: '图片',
    extensions: <String>['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'],
  );

  /// 三个封面入口（艺术家 / 专辑 / 歌单）共用一份目标描述。
  ///
  /// `name` 对艺术家是名字、对专辑是专辑名、对歌单是 **id 的字符串**——
  /// 歌单可以重命名，用名字当键的话改完名字封面就找不回来了。
  ({String kind, String name, String artist}) _coverTargetOf({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) {
    if (artist != null) {
      return (kind: 'artist', name: artist.name, artist: '');
    }
    if (album != null) {
      return (kind: 'album', name: album.title, artist: album.artist);
    }
    return (kind: 'playlist', name: playlist!.id.toString(), artist: '');
  }

  /// 当前生效的歌单封面：自定义优先，否则用「最新加入那首歌」的封面。
  String? _playlistCover(Playlist playlist) {
    final String? custom = _playlistCovers[playlist.id.toString()];
    if (custom != null && custom.isNotEmpty) {
      return custom;
    }
    return playlist.coverPath;
  }

  /// 该目标是否已有自定义封面（决定「恢复默认」可不可点、右键菜单多不多一项）。
  bool _hasCustomCover({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) {
    if (artist != null) {
      return _artistCovers.containsKey(artist.name);
    }
    if (album != null) {
      return _albumCovers.containsKey(albumKeyOf(album.artist, album.title));
    }
    return _playlistCovers.containsKey(playlist!.id.toString());
  }

  /// 选图并写入，返回新的封面路径（用户取消或失败返回 null）。
  ///
  /// 不弹成功提示：编辑窗里的预览已经换掉了，再弹一条是噪音；
  /// 失败要提示，因为那时代码没有别的地方能告诉用户。
  Future<String?> _applyCoverPick({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) async {
    final XFile? file = await openFile(
      acceptedTypeGroups: <XTypeGroup>[_coverTypeGroup],
    );
    if (file == null) {
      return null;
    }
    final ({String kind, String name, String artist}) target = _coverTargetOf(
      artist: artist,
      album: album,
      playlist: playlist,
    );
    try {
      final String stored = await cover_api.setCoverOverride(
        kind: target.kind,
        name: target.name,
        artist: target.artist,
        sourcePath: file.path,
      );
      await _loadCoverOverrides();
      return stored;
    } catch (error) {
      if (mounted) {
        AppToast.show(context, '更换封面失败：${_errorText(error)}');
      }
      return null;
    }
  }

  /// 撤掉自定义封面，回到扫描出来的那张。
  Future<bool> _applyCoverReset({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) async {
    final ({String kind, String name, String artist}) target = _coverTargetOf(
      artist: artist,
      album: album,
      playlist: playlist,
    );
    try {
      final bool removed = await cover_api.clearCoverOverride(
        kind: target.kind,
        name: target.name,
        artist: target.artist,
      );
      await _loadCoverOverrides();
      return removed;
    } catch (error) {
      if (mounted) {
        AppToast.show(context, '恢复默认封面失败：${_errorText(error)}');
      }
      return false;
    }
  }

  /// 恢复默认之后应该显示的那张封面（**不含**自定义，取扫描结果）。
  ///
  /// 对话框自己不知道「默认封面」是哪一张：艺术家的默认封面是组内第一首
  /// 有封面的曲目、专辑同理、歌单是最新加入那首的封面。这里统一算一遍，
  /// 撤掉自定义后预览才不会停在旧图上。
  String? _autoCoverOf({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) {
    if (playlist != null) {
      // 歌单的自动封面就是仓储查出来的那张，`coverPath` 本身不含自定义
      return playlist.coverPath;
    }
    if (artist != null) {
      for (final ArtistGroup group in _artistGroupsCache) {
        if (group.name == artist.name) {
          return firstCoverPath(group.tracks);
        }
      }
      return null;
    }
    final AlbumGroup target = album!;
    for (final AlbumGroup group in _albumGroupsCache) {
      if (group.key == target.key) {
        return firstCoverPath(group.tracks);
      }
    }
    return null;
  }

  /// 打开封面编辑窗（左预览 + 右操作）。
  Future<void> _openCoverEditorFor({
    ArtistGroup? artist,
    AlbumGroup? album,
    Playlist? playlist,
  }) {
    String title;
    String kindLabel;
    String? coverPath;
    bool circular = false;
    Widget Function(double side)? placeholderBuilder;

    if (artist != null) {
      title = artist.name;
      kindLabel = '艺术家';
      coverPath = artist.coverPath;
      circular = true;
      placeholderBuilder = (double side) =>
          artistInitialsAvatar(context, artist.name, side);
    } else if (album != null) {
      title = album.title;
      kindLabel = '专辑';
      coverPath = album.coverPath;
      placeholderBuilder = (double side) =>
          _coverPlaceholder(side, Icons.album_outlined);
    } else {
      title = playlist!.name;
      kindLabel = '歌单';
      coverPath = _playlistCover(playlist);
      placeholderBuilder = (double side) =>
          _coverPlaceholder(side, Icons.queue_music);
    }

    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => CoverEditorDialog(
        title: title,
        kindLabel: kindLabel,
        coverPath: coverPath,
        circular: circular,
        hasCustomCover: _hasCustomCover(
          artist: artist,
          album: album,
          playlist: playlist,
        ),
        placeholderBuilder: placeholderBuilder,
        onPick: () =>
            _applyCoverPick(artist: artist, album: album, playlist: playlist),
        onReset: () async {
          await _applyCoverReset(
            artist: artist,
            album: album,
            playlist: playlist,
          );
          // 覆盖表已重读、分组缓存已失效，这里取的是撤掉自定义之后的自动封面
          return _autoCoverOf(artist: artist, album: album, playlist: playlist);
        },
      ),
    );
  }

  /// 没有封面时的占位：与卡片上的样式同一套（浅底 + 图标）
  Widget _coverPlaceholder(double side, IconData icon) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: side,
      height: side,
      color: scheme.secondaryContainer,
      alignment: Alignment.center,
      child: Icon(icon, size: side * 0.32, color: scheme.onSecondaryContainer),
    );
  }

  /// 进艺术家详情，并让首字母头像从卡片的位置飞到头部。
  void _openArtistDetail(ArtistGroup artist, Rect coverRect, Rect? viewport) {
    _clearSearch();
    _clearSelection();
    final String tag = artistCoverTag(artist.name);
    // 记下卡片在哪、它所在滚动视口长什么样：回列表时从同一个位置飞回去，
    // 且被挡住的那半边要渐隐回去
    _coverOrigins[tag] = coverRect;
    _coverViewports[tag] = viewport;
    _flyCoverInto(
      tag: tag,
      from: coverRect,
      clip: viewport,
      targetKey: _artistDetailCoverKey,
      // 艺术家头像是圆的，没有圆角要插值；有封面时两端都是同一张图
      buildCover: (double size, double radius, double decodeScale) =>
          artistAvatar(
            context,
            artist.name,
            size,
            coverPath: artist.coverPath,
            decodeScale: decodeScale,
          ),
      apply: () {
        _selectedArtist = artist.name;
        // 换一位艺术家，视图回到歌曲：上一位停在「专辑」里不该粘到这个人身上
        _artistDetailView = _ArtistDetailView.songs;
      },
    );
  }

  /// 艺术家详情里点专辑卡：切到专辑分区，落到那张专辑的详情。
  ///
  /// 和「曲目行点专辑名」走同一条路（不飞封面）：跨分区的时候专辑详情头部
  /// 的 Key 还没建出来，量不到落点。返回靠 `_detailReturnSection` 回到这位
  /// 艺术家的详情，且还原成「专辑」视图。
  void _openAlbumFromArtist(AlbumGroup album) {
    // 分组缓存里没有这张（曲库刚变、还没重算）：不跳，免得进了个空详情
    if (!_albumGroupsCache.any((AlbumGroup group) => group.key == album.key)) {
      return;
    }
    _selectSection(
      LibrarySection.albums,
      select: () => _selectedAlbumKey = album.key,
    );
  }

  /// 进专辑详情，封面同样飞过去。
  void _openAlbumDetail(AlbumGroup album, Rect coverRect, Rect? viewport) {
    _clearSearch();
    _clearSelection();
    final String tag = albumCoverTag(album.key);
    _coverOrigins[tag] = coverRect;
    _coverViewports[tag] = viewport;
    _flyCoverInto(
      tag: tag,
      from: coverRect,
      clip: viewport,
      targetKey: _albumDetailCoverKey,
      fromRadius: albumCardCoverRadius,
      toRadius: albumDetailCoverRadius,
      buildCover: (double size, double radius, double decodeScale) =>
          AlbumCover(
            path: album.coverPath,
            size: size,
            radius: radius,
            decodeScale: decodeScale,
          ),
      apply: () => _selectedAlbumKey = album.key,
    );
  }

  /// 从任意曲目列表点专辑名：切到专辑分区，直接落到那张专辑的详情。
  ///
  /// 不飞封面：行是虚拟列表复用的，拿不到稳定的 Key；`_coverOrigins` 里也就
  /// 没有这个 tag，返回时 `_flyCoverBack` 走「没落点」那条路，进出都不飞。
  void _openAlbumOf(Track track) {
    final String key = albumGroupKey(track);
    // 分组缓存里没有这张（曲库刚变、还没重算）：不跳，免得进了个空详情
    if (!_albumGroupsCache.any((AlbumGroup group) => group.key == key)) {
      return;
    }
    _selectSection(
      LibrarySection.albums,
      select: () => _selectedAlbumKey = key,
    );
  }

  /// 播放岛卡片在屏幕上的矩形。
  ///
  /// 飞行层要把它整块挖掉：岛是不透明的，被它盖住的封面本来就不该出现；
  /// 挖掉之后收尾那一帧跟静止时一模一样，不会在岛顶边留下一条渐隐带。
  Rect _playerIslandRect(BuildContext context) {
    // 量播放岛的真实矩形：它宽度封顶居中、底边还有外边距，按窗口高减常数算
    // 会在小窗 / 宽屏下偏出去
    final Rect? bar = rectOfKey(_playerBarKey);
    if (bar != null && !bar.isEmpty) {
      return Rect.fromLTRB(
        bar.left + PlayerBar.cardSidePadding,
        bar.top + PlayerBar.cardTopPadding,
        bar.right - PlayerBar.cardSidePadding,
        bar.bottom - PlayerBar.cardBottomMargin,
      );
    }
    final Size size = MediaQuery.sizeOf(context);
    return Rect.fromLTRB(
      PlayerBar.cardSidePadding,
      size.height - PlayerBar.occludingHeight,
      size.width - PlayerBar.cardSidePadding,
      size.height - PlayerBar.cardBottomMargin,
    );
  }

  /// 切到详情，并在 Overlay 上让封面从 [from] 飞到详情头部。
  ///
  /// 列表和详情是同一个页面里的两个子树（`AnimatedSwitcher` 切换），原生的
  /// `Hero` 只认路由，所以这里自己铺一层：起点是点击时卡片的矩形，终点是
  /// 详情头部布局后的矩形。飞行期间详情那张先藏着（[CoverFlightTarget]），
  /// 免得同一张封面在屏幕上一分为二。
  void _flyCoverInto({
    required Object tag,
    required Rect from,
    required GlobalKey targetKey,
    required Widget Function(double size, double radius, double decodeScale)
    buildCover,
    Rect? clip,
    double fromRadius = 0,
    double toRadius = 0,
    required VoidCallback apply,
  }) {
    _cancelCoverFlight?.call();
    _cancelCoverFlight = null;
    _update(() {
      _coverFlightTag = tag;
      apply();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _coverFlightTag != tag) {
        return;
      }
      final Rect? to = rectOfKey(targetKey);
      if (to == null) {
        // 详情没量到位置（窗口正在缩、或者这一帧还没布局）：直接显示，不飞
        _update(() => _coverFlightTag = null);
        return;
      }
      _cancelCoverFlight = flyCover(
        context,
        from: from,
        to: to,
        clip: clip,
        occluder: _playerIslandRect(context),
        // 详情头部自己还在这 180ms 里上浮（AnimatedSwitcher 的 SlideTransition），
        // 每帧重新量一次终点，落地时才严丝合缝
        toNow: () => rectOfKey(targetKey) ?? to,
        fromRadius: fromRadius,
        toRadius: toRadius,
        buildCover: buildCover,
        onDone: () {
          _cancelCoverFlight = null;
          if (mounted) {
            _update(() => _coverFlightTag = null);
          }
        },
      );
    });
  }

  /// 从详情退回列表：封面按原路飞回卡片。
  ///
  /// 与 [_flyCoverInto] 对称，只是方向相反。起点必须**在切回列表之前**量——
  /// 切过去之后详情子树就开始淡出了。
  void _flyCoverBack({
    required String tag,
    required GlobalKey detailKey,
    required Widget Function(double size, double radius, double decodeScale)
    buildCover,
    double fromRadius = 0,
    double toRadius = 0,
    required VoidCallback leave,
  }) {
    final Rect? from = rectOfKey(detailKey);
    final Rect? to = _coverOrigins[tag];
    _cancelCoverFlight?.call();
    _cancelCoverFlight = null;
    if (from == null || to == null) {
      // 没有起点或没有落点（比如详情是「一步进来」的，没经过列表卡片）：
      // 不做动画，直接回列表
      _update(leave);
      return;
    }

    _update(() {
      _coverFlightTag = tag;
      leave();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _coverFlightTag != tag) {
        return;
      }
      _cancelCoverFlight = flyCover(
        context,
        from: from,
        to: to,
        clip: _coverViewports[tag],
        // 回列表时卡片在终点
        clipAtStart: false,
        occluder: _playerIslandRect(context),
        fromRadius: fromRadius,
        toRadius: toRadius,
        buildCover: buildCover,
        onDone: () {
          _cancelCoverFlight = null;
          if (mounted) {
            _update(() => _coverFlightTag = null);
          }
        },
      );
    });
  }

  /// 从艺术家详情退回列表
  void _closeArtistDetail() {
    final ArtistGroup? group = _selectedArtistGroup;
    if (group == null) {
      _update(() => _selectedArtist = null);
      _returnToOriginSection();
      return;
    }
    _clearSelection();
    _flyCoverBack(
      tag: artistCoverTag(group.name),
      detailKey: _artistDetailCoverKey,
      buildCover: (double size, double radius, double decodeScale) =>
          artistAvatar(
            context,
            group.name,
            size,
            coverPath: group.coverPath,
            decodeScale: decodeScale,
          ),
      leave: () => _selectedArtist = null,
    );
    _returnToOriginSection();
  }

  /// 从专辑详情退回列表
  void _closeAlbumDetail() {
    final AlbumGroup? group = _selectedAlbumGroup;
    if (group == null) {
      _update(() => _selectedAlbumKey = null);
      _returnToOriginSection();
      return;
    }
    _clearSelection();
    _flyCoverBack(
      tag: albumCoverTag(group.key),
      detailKey: _albumDetailCoverKey,
      fromRadius: albumDetailCoverRadius,
      toRadius: albumCardCoverRadius,
      buildCover: (double size, double radius, double decodeScale) =>
          AlbumCover(
            path: group.coverPath,
            size: size,
            radius: radius,
            decodeScale: decodeScale,
          ),
      leave: () => _selectedAlbumKey = null,
    );
    _returnToOriginSection();
  }

  /// 把「这个分区当前停在哪一层」存成闭包，返回时原样还原。
  ///
  /// 只管详情层级，不动列表数据：曲目、分组本来就还在内存里。
  VoidCallback _captureSectionDetail() {
    final int? playlistId = _selectedPlaylistId;
    final String? artist = _selectedArtist;
    final String? albumKey = _selectedAlbumKey;
    final bool statsOpen = _libraryStatsOpen;
    final AudioQuality? quality = _qualityDetail;
    final String? folder = _folderDetail;
    // 艺术家详情里可能停在「专辑」视图：从专辑绕一圈回来要还原成同一个视图，
    // 不然回来发现自己在歌曲列表里，还得再点一次
    final _ArtistDetailView artistView = _artistDetailView;
    return () {
      _selectedPlaylistId = playlistId;
      _selectedArtist = artist;
      _selectedAlbumKey = albumKey;
      _libraryStatsOpen = statsOpen;
      _qualityDetail = quality;
      _folderDetail = folder;
      _artistDetailView = artistView;
    };
  }

  /// 关掉详情后，退回进来的那个分区。
  ///
  /// 从歌单 / 收藏 / 音乐列表点专辑名、从播放岛或播放页点歌手，都算「借道」
  /// 去看详情：返回应该回到原处（来源页自己的详情也还原，歌单还开着就还是
  /// 那个歌单），而不是停在专辑 / 艺术家的列表上。
  ///
  /// 在分区**内部**点开的详情没有来源，行为不变——退回本分区列表。
  void _returnToOriginSection() {
    final LibrarySection? origin = _detailReturnSection;
    final VoidCallback? restore = _detailReturnRestore;
    _detailReturnSection = null;
    _detailReturnRestore = null;
    if (origin == null || origin == _section) {
      return;
    }
    _selectSection(origin, restore: restore);
  }

  /// 正在看的那位艺术家的分组（没进详情就是 null）
  ArtistGroup? get _selectedArtistGroup {
    final String? name = _selectedArtist;
    if (name == null) {
      return null;
    }
    for (final ArtistGroup group in _artistGroupsCache) {
      if (group.name == name) {
        return group;
      }
    }
    return null;
  }

  /// 正在看的那张专辑的分组（没进详情就是 null）
  AlbumGroup? get _selectedAlbumGroup {
    final String? key = _selectedAlbumKey;
    if (key == null) {
      return null;
    }
    for (final AlbumGroup group in _albumGroupsCache) {
      if (group.key == key) {
        return group;
      }
    }
    return null;
  }

  /// 正在显示的分区里那份「可定位」的列表内容；没有列表就 null
  ///
  /// 艺术家 / 专辑的详情页也挂着同一份 [TrackListView]，所以进详情之后
  /// 定位要落到那位的曲目上，而不是判成「没有正在播放的曲目」。
  List<Track>? get _locatableTracks => switch (_displayedSection) {
    LibrarySection.music =>
      _query.isEmpty ? _tracks : (_results ?? const <Track>[]),
    LibrarySection.favorites => _filterTracks(_favoriteTracks),
    LibrarySection.history => _filterTracks(_historyTracks),
    LibrarySection.playlists =>
      _selectedPlaylist == null ? null : _playlistTracks,
    LibrarySection.artists => _selectedArtistGroup?.tracks,
    LibrarySection.albums => _selectedAlbumGroup?.tracks,
    // 音乐库分区的子界面跟主体一样有曲目列表，定位要落到子界面那一份上：
    // 音质档位 / 目录子页各是一份筛过的曲目，听歌统计没有列表
    LibrarySection.library =>
      _libraryStatsOpen
          ? null
          : _qualityDetail != null
          ? _filterTracks(_tracksByQuality[_qualityDetail!]!)
          : _folderDetail != null
          ? _filterTracks(_folderDetailTracks)
          : null,
    LibrarySection.settings => null,
  };

  /// 与 [_locatableTracks] 对应的滚动控制器
  ScrollController? get _locatableScroll => switch (_displayedSection) {
    LibrarySection.music => _musicScroll,
    LibrarySection.favorites => _favoritesScroll,
    LibrarySection.history => _historyScroll,
    LibrarySection.playlists =>
      _selectedPlaylist == null ? null : _playlistScroll,
    LibrarySection.artists =>
      _selectedArtistGroup == null ? null : _artistScroll,
    LibrarySection.albums => _selectedAlbumGroup == null ? null : _albumScroll,
    LibrarySection.library =>
      _libraryStatsOpen
          ? null
          : _qualityDetail != null
          ? _qualityDetailScroll
          : _folderDetail != null
          ? _folderDetailScroll
          : null,
    LibrarySection.settings => null,
  };

  /// 把正在播放的曲目滚到列表中间，并短暂强调那一行。
  ///
  /// 搜索 / 筛选状态下当前曲目可能不在列表里，这时只提示不动滚动条。
  void _locateCurrentTrack() {
    final Track? current = _currentTrack;
    final List<Track>? visible = _locatableTracks;
    final ScrollController? scroll = _locatableScroll;
    if (current == null) {
      _showMessage('当前没有正在播放的曲目');
      return;
    }
    if (visible == null || scroll == null) {
      // 侧栏的艺术家 / 专辑总表、设置这些页面本来就没有曲目列表：
      // 有歌在放却提示「没有正在播放的曲目」会让人以为播放器坏了
      _showMessage('这个页面没有可定位的列表');
      return;
    }
    if (_searching) {
      _showMessage('正在搜索，稍等一下再定位');
      return;
    }
    final int index = visible.indexWhere(
      (Track track) => track.path == current.path,
    );
    if (index < 0) {
      _showMessage('当前曲目不在列表里（可能被隐藏或不在筛选结果中）');
      return;
    }
    if (!scroll.hasClients) {
      return;
    }
    final ScrollPosition position = scroll.position;
    // 行高跟系统文字缩放走，跟列表用的是同一个算法，否则放大后定位会偏
    final double row = TrackListView.rowExtentFor(context);
    // 列表底部给播放岛让了位，居中得按「没被盖住的那截」算，否则目标偏低
    final double visibleHeight =
        position.viewportDimension - PlayerBar.occupiedHeight - 8;
    final double target = (index * row - (visibleHeight - row) / 2).clamp(
      0.0,
      position.maxScrollExtent,
    );
    _flashTrack(current.path);
    unawaited(
      scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  /// 让某一行短暂亮一下（900ms 后自动熄灭）
  void _flashTrack(String path) {
    _flashTimer?.cancel();
    _update(() => _flashTrackPath = path);
    _flashTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) {
        _update(() => _flashTrackPath = null);
      }
    });
  }

  void _setFlowBackground(bool value) {
    _update(() => _flowBackground = value);
    _saveSessionNow();
  }

  void _setCircularCovers(bool value) {
    _update(() => _circularCovers = value);
    // 所有 AlbumCover 都订阅这个通知器，改完立刻生效，不必整页重建
    circularCovers.value = value;
    _saveSessionNow();
  }

  void _setLyricBlur(bool value) {
    _update(() => _lyricBlur = value);
    _saveSessionNow();
  }

  void _setLyricSpring(bool value) {
    _update(() => _lyricSpring = value);
    _saveSessionNow();
  }

  /// 歌词来源优先级变了：落盘，桌面歌词立刻按新顺序重读
  void _setLyricSourceOrder(List<LyricSource> order) {
    if (listEquals(_lyricSourceOrder, order)) {
      return;
    }
    _update(() => _lyricSourceOrder = order);
    _saveSessionNow();
    _reloadDesktopLyrics();
  }

  /// 歌词对齐切到下一档（居中 → 左 → 右 → 居中）
  void _cycleLyricAlignment() {
    _lyricAlignment.value = _lyricAlignment.value.next;
    _saveSessionNow();
  }

  /// 显示 / 隐藏译文：歌词那边用弹簧折叠，整列跟着弹，不必整页重建
  void _toggleTranslation() {
    _showTranslation.value = !_showTranslation.value;
    _saveSessionNow();
  }

  /// 播放页切了沉浸模式：记下来，退出重进（以及重启）都沿用
  void _setImmersive(bool value) {
    if (_immersive == value) {
      return;
    }
    _update(() => _immersive = value);
    _saveSessionNow();
  }

  void _toggleRail() {
    _railExpanded = !_railExpanded;
    // 走通知器而不是 setState：整页（顶栏 / 播放岛 / 分区宿主）不必重建，
    // 侧栏宽度动画每一帧的成本就只剩它自己
    _railNotifier.value = _railExpanded;
    _saveSessionNow();
    // 宽度动画期间藏着的分区不许跟着变宽变窄（见 [_sectionRestWidth]），
    // 动画落定后再按新宽度重排一次
    _railAnimating = true;
    _railSettleTimer?.cancel();
    _railSettleTimer = Timer(LibraryRail.animationDuration, () {
      if (!mounted) {
        return;
      }
      setState(() => _railAnimating = false);
    });
  }

  /// 放歌时订阅频谱流，暂停 / 停止就退订：BASS 取 FFT 也是跨线程命令，
  /// 静音时没必要每 33ms 打扰一次引擎。
  ///
  /// 由 [_syncMediaSession] 在起播 / 暂停 / 停止时调用（见 playback_section）。
  void _syncSpectrum() {
    if (widget.spectrum == null || _isPlaying == _spectrumActive) {
      return;
    }
    _spectrumActive = _isPlaying;
    if (_isPlaying) {
      SpectrumController.instance.attach();
    } else {
      SpectrumController.instance.detach();
    }
  }

  void _focusSearch() {
    // 框子可能还收着（点放大镜 / Ctrl+F）：展开和聚焦同一帧做，
    // 光标位置走的是 controller 的 selection，不依赖布局宽度
    if (!_searchExpanded) {
      setState(() => _searchExpanded = true);
    }
    _searchFocus.requestFocus();
    _searchController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _searchController.text.length,
    );
  }

  void _handleEscape() {
    if (_selectionMode) {
      _exitSelection();
      return;
    }
    if (_query.isNotEmpty) {
      _clearSearch();
      return;
    }
    // 二级界面（歌单 / 艺术家 / 专辑详情、听歌统计）先退一级：
    if (_leaveSubPage()) {
      return;
    }
    _releaseSearchFocus();
  }

  /// 有二级界面就退回上一层，返回这次是否真的退了。
  ///
  /// 顺序与「侧栏再点当前分区」一致；艺术家 / 专辑走 `_closeXxxDetail`，
  /// 顺带保留封面飞回卡片的动画。
  bool _leaveSubPage() {
    if (_folderDetail != null) {
      _update(() => _folderDetail = null);
      return true;
    }
    if (_qualityDetail != null) {
      _update(() => _qualityDetail = null);
      return true;
    }
    if (_libraryStatsOpen) {
      _update(() => _libraryStatsOpen = false);
      return true;
    }
    if (_selectedPlaylistId != null) {
      // 与返回按钮同一条路：封面要飞回列表卡片
      _closePlaylistDetail();
      return true;
    }
    if (_selectedArtist != null) {
      _closeArtistDetail();
      return true;
    }
    if (_selectedAlbumKey != null) {
      _closeAlbumDetail();
      return true;
    }
    return false;
  }

  /// 搜索框失焦后把键盘焦点交还页面。
  ///
  /// `unfocus()` 默认把焦点退给最近的 `FocusScope`（就是路由那一层），而快捷键
  /// 的 `CallbackShortcuts` 挂在页面里面：焦点落在 scope 上，按键不会再往下派发，
  /// 表现就是「用过一次搜索框之后快捷键全哑了」。所以这里显式把焦点要回页面。
  void _releaseSearchFocus() {
    _searchFocus.unfocus();
    _pageFocus.requestFocus();
  }

  /// 焦点在搜索框时，空格 / 方向键留给文本编辑，不触发播放控制。
  ///
  /// 直接执行而不是返回闭包：`() => _unlessTyping(cb)` 一旦返回闭包就等于
  /// 什么都不做，方向键 / 音量键会集体失灵（空格走的是另一条路径，看不出问题）。
  void _unlessTyping(VoidCallback action) {
    if (_searchFocus.hasFocus) {
      return;
    }
    action();
  }

  void _handleSpace() {
    if (_searchFocus.hasFocus) {
      return;
    }
    unawaited(_togglePlayback());
  }

  void _onSearchFocusChanged() {
    final bool focused = _searchFocus.hasFocus;
    // 失焦时如果还有搜索词就别收起来：过滤还在生效，框子收起来用户既看不到
    // 词也找不到「清除」，只剩一个放大镜，会以为列表莫名其妙少了一半
    final bool collapse = !focused && _query.isEmpty;
    if (focused == _searchFocused && !(collapse && _searchExpanded)) {
      return;
    }
    setState(() {
      _searchFocused = focused;
      if (focused) {
        _searchExpanded = true;
      } else if (collapse) {
        _searchExpanded = false;
      }
    });
  }

  /// 点右上角的放大镜：展开并聚焦。
  void _openSearch() => _focusSearch();

  /// 输入框有焦点时仍然保留的动作：媒体键不会打出字符，聚焦搜索本身也无害。
  /// 其余（空格 / ←→ / Ctrl+←→ / Ctrl+↑↓）都要让给文本编辑。
  static const Set<ShortcutAction> _typingSafeActions = <ShortcutAction>{
    ShortcutAction.focusSearch,
    ShortcutAction.mediaTogglePlay,
    ShortcutAction.mediaNext,
    ShortcutAction.mediaPrevious,
  };

  Future<void> _startWindowDrag() async {
    try {
      await _windowControls.startDragging();
    } catch (_) {
      // 测试或平台不支持时忽略
    }
  }

  Future<void> _toggleWindowMaximize() async {
    try {
      await _windowControls.toggleMaximize();
    } catch (_) {
      // 同上
    }
  }

  /// 页面顶栏：搜索与窗口拖动区。
  ///
  /// 多选入口不在这里：它跟着各分区的「播放全部」走，见 [_buildSelectionToggle]。
  ///
  /// 右侧 [LampTitleBar.controlsWidth] 留给悬浮在最上层的窗口按钮，
  /// 空白处交给拖动区，交互控件盖在拖动区之上。
  /// 顶部通栏：应用图标 + 名称、拖动区、搜索；右侧留给自绘窗口按钮。
  ///
  /// 通栏贴住窗口上 / 左 / 右三边、不圆角，与下方两块岛式卡片之间留
  /// [LibraryRail.islandGap] 的缝。品牌原先挂在侧栏顶部，侧栏收起时跟着变
  /// 窄、还要一起参与宽度动画；挪到这里后它不再受侧栏展开 / 收起影响。
  Widget _buildTopBar(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return SizedBox(
      key: const ValueKey<String>('library-top-bar'),
      height: LampTitleBar.height,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          GestureDetector(
            key: const ValueKey<String>('library-window-drag'),
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => unawaited(_startWindowDrag()),
            onDoubleTap: () => unawaited(_toggleWindowMaximize()),
            child: ColoredBox(color: scheme.surfaceContainer),
          ),
          Padding(
            // 右侧不留额外空隙：放大镜的槽位紧挨着最小化按钮，
            // 四个按钮的中心距才是同一个数（46）
            padding: const EdgeInsets.only(
              left: Spacing.md,
              right: LampTitleBar.controlsWidth,
            ),
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                return Row(
                  children: <Widget>[
                    _TopBarBrand(
                      onDragStart: () => unawaited(_startWindowDrag()),
                      onDoubleTap: () => unawaited(_toggleWindowMaximize()),
                    ),
                    const Spacer(),
                    // 搜索展开到 320 宽时不能压到品牌上
                    _buildSearchArea(
                      context,
                      maxWidth: max(
                        _searchSlotWidth,
                        constraints.maxWidth - _brandReserveWidth,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 主内容卡片：圆角只在上方，底边贴住窗口底。
  ///
  /// 播放岛浮在卡片之上：列表一直铺到窗口底，滚动中的行从岛下面穿过去
  /// （窄岛只在中间挡住一段，左右仍看得见）。「滚到底最后一行不被压住」靠
  /// 列表自己的底部留白，见 `TrackListView` 与各网格的 padding。
  Widget _buildContentCard(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        0,
        LibraryRail.islandGap,
        LibraryRail.islandGap,
        LibraryRail.islandGap,
      ),
      child: ClipRRect(
        // 四面都留缝、四角都圆：右下方这一块也要收在「岛」的范围内，
        // 否则只剩它一路贴到窗口底边，和侧栏、右侧缝不对称
        borderRadius: BorderRadius.circular(LibraryRail.islandRadius),
        child: ColoredBox(
          color: scheme.surfaceContainerLow,
          // RepaintBoundary 把内容区独立成一层：侧栏宽度动画时
          // 侧栏自己的重绘不会连带整块内容区一起重画
          child: RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.sm,
                    Spacing.md,
                    0,
                  ),
                  child: FadeTransition(
                    key: const ValueKey<String>('section-fade'),
                    // 只做淡入：交叉淡变会让两份全屏列表同时布局 + 逐帧重绘，
                    // 切换必掉帧；旧内容立即移除、新内容淡入，观感更利落
                    opacity: _sectionOpacity,
                    child: SlideTransition(
                      position: _sectionSlide,
                      child: _buildSectionsHost(context),
                    ),
                  ),
                ),
                // 播放岛浮在内容之上：只有岛本身的形状会遮挡列表。
                // 宽度封顶并居中：全宽岛会把列表行整条横切，
                // 窄一点时同一行在左右两侧仍然看得见，读起来是
                // 「悬浮在上面」而不是「被一块板子盖住」。
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: _buildPlayerIsland(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 顶栏右侧的搜索区：收起时只是一个放大镜，点开后向左长出输入框。
  ///
  /// 输入框按「展开后」的宽度布局、外层只负责裁剪，所以动画途中文字不会
  /// 被挤压重排，看着就是把整条胶囊从右往左拉出来。
  Widget _buildSearchArea(BuildContext context, {required double maxWidth}) {
    final double openWidth = min(_searchOpenWidth, maxWidth);
    return AnimatedContainer(
      key: const ValueKey<String>('library-search-area'),
      duration: _searchExpandDuration,
      curve: Curves.easeOutCubic,
      width: _searchExpanded ? openWidth : _searchSlotWidth,
      height: _searchFieldHeight,
      child: Stack(
        alignment: Alignment.centerRight,
        children: <Widget>[
          AnimatedOpacity(
            opacity: _searchExpanded ? 1 : 0,
            duration: _searchExpandDuration,
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.centerRight,
                minWidth: openWidth,
                maxWidth: openWidth,
                minHeight: _searchFieldHeight,
                maxHeight: _searchFieldHeight,
                // 收着的时候别让鼠标点到这块被裁掉的区域（点它等于点空白，
                // 会落到下面的拖动区上）；键盘 / 程序聚焦仍然可以，聚焦即展开
                child: IgnorePointer(
                  ignoring: !_searchExpanded,
                  child: _buildSearchField(context),
                ),
              ),
            ),
          ),
          // 收起态的放大镜：展开后淡出，但不挡输入框。
          // 在 46 的槽位里居中，中心才落在与窗口按钮相同的位置
          IgnorePointer(
            ignoring: _searchExpanded,
            child: AnimatedOpacity(
              opacity: _searchExpanded ? 0 : 1,
              duration: _searchExpandDuration,
              child: Center(child: _buildSearchToggle(context)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchToggle(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return IconButton(
      key: const ValueKey<String>('library-search-toggle'),
      onPressed: _openSearch,
      tooltip: '搜索',
      padding: EdgeInsets.zero,
      style: IconButton.styleFrom(shape: const CircleBorder()),
      constraints: const BoxConstraints.tightFor(
        width: _searchButtonDiameter,
        height: _searchButtonDiameter,
      ),
      // 放大镜走内置字形即可（`Icons.search` 在 Material 图标集里是稳定的老字形）
      icon: Icon(Icons.search, size: 19, color: scheme.onSurfaceVariant),
    );
  }

  Widget _buildSearchField(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    // 胶囊：半径给足，RRect 会按短边自动夹到高度的一半，改高度也不会变形
    final OutlineInputBorder border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(Radii.pill),
      borderSide: BorderSide.none,
    );

    return TextField(
      controller: _searchController,
      focusNode: _searchFocus,
      // 默认的 onTapOutside 只做 unfocus，会把焦点丢给路由 scope（见
      // [_releaseSearchFocus]），所以这里自己接管
      onTapOutside: (PointerDownEvent _) => _releaseSearchFocus(),
      onChanged: _onSearchChanged,
      textAlignVertical: TextAlignVertical.center,
      style: theme.textTheme.bodyMedium,
      decoration: InputDecoration(
        hintText: _searchHint,
        hintStyle: theme.textTheme.bodyMedium?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
        isDense: true,
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        border: border,
        enabledBorder: border,
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.pill),
          borderSide: BorderSide(color: scheme.primary, width: 1.6),
        ),
        // 与收起态那个放大镜同一支笔：图标字体在 Release 增量构建里可能
        // 缺字形（见 [_buildSearchToggle]），这里也自绘
        prefixIcon: Padding(
          padding: const EdgeInsets.only(left: Spacing.xs),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Icon(Icons.search, size: 17, color: scheme.onSurfaceVariant),
          ),
        ),
        prefixIconConstraints: const BoxConstraints(
          minWidth: 38,
          minHeight: 36,
        ),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                onPressed: _clearSearch,
                tooltip: '清除搜索',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 36,
                  height: 36,
                ),
                iconSize: 18,
                icon: Icon(Icons.close, color: scheme.onSurfaceVariant),
              ),
        contentPadding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      ),
    );
  }

  /// 切换分区。
  ///
  /// [select] 用于「一步进详情」（从列表点专辑名、从听歌统计、正在播放页点
  /// 艺术家 / 专辑）：目标详情的选中与分区切换落在同一帧，不会先露出目标分区
  /// 的列表。
  ///
  /// [restore] 是「退回来源」时用的：切回去之前先把那个分区原来的详情状态
  /// 塞回来（从歌单详情点进专辑，返回时要回到那个歌单而不是歌单列表）。
  void _selectSection(
    LibrarySection section, {
    VoidCallback? select,
    VoidCallback? restore,
  }) {
    hangMark('分区：${section.name}${select == null ? '' : '（带详情）'}');
    // 正在改元数据时点导航：等同于「返回」，别把人困在编辑界面里
    _closeMetadataEditor();
    if (section == _section) {
      // 已在该分区时，再点一次导航相当于「回到列表」：
      // 不应把用户困在歌单 / 艺术家 / 专辑详情里。
      if (select != null) {
        // 带目标详情的调用：先抹掉当前详情，再落到新详情
        _update(() {
          _selectedArtist = null;
          _selectedAlbumKey = null;
          _selectedPlaylistId = null;
          _libraryStatsOpen = false;
          _qualityDetail = null;
          _folderDetail = null;
          select();
        });
        // 本分区内部换详情：之前那次跨分区跳转的来源作废
        _detailReturnSection = null;
        _detailReturnRestore = null;
        _clearSelection();
        return;
      }
      if (_selectedPlaylistId != null ||
          _selectedArtist != null ||
          _selectedAlbumKey != null ||
          _libraryStatsOpen ||
          _qualityDetail != null ||
          _folderDetail != null) {
        _update(() {
          _selectedArtist = null;
          _selectedAlbumKey = null;
          _selectedPlaylistId = null;
          // 再点一次「音乐库」= 从子页退回列表
          _libraryStatsOpen = false;
          _qualityDetail = null;
          _folderDetail = null;
        });
      }
      // 手动回到本分区的列表：之前那次跨分区跳转的来源就作废了
      _detailReturnSection = null;
      _detailReturnRestore = null;
      _clearSelection();
      return;
    }
    // 第一帧只换侧栏高亮：新分区首次构建较重，同步构建会把点击的水波纹卡住。
    // 高亮走独立通知器，所以这一帧整页不重建。
    // 离开前先记下它是不是正开着详情：下面会顺手把统计子页关掉，签名就没了
    final LibrarySection previous = _section;
    final bool leavingDetail = _selectionSignature(previous).isNotEmpty;
    // 带详情目标跨分区跳：记下来源分区与它的详情状态，返回时按原路退回
    if (select != null) {
      _detailReturnSection = previous;
      _detailReturnRestore = _captureSectionDetail();
    } else {
      _detailReturnSection = null;
      _detailReturnRestore = null;
    }

    _section = section;
    _sectionNotifier.value = section;
    if (section == LibrarySection.library) {
      _prefetchStatsOnce();
    }
    // 离开音乐库就收起子页：下次进来是列表，统计的曲线与音质列表也不必
    // 留在 Offstage 里占着内存
    _libraryStatsOpen = false;
    _qualityDetail = null;
    _folderDetail = null;
    _saveSessionNow();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 期间用户又点了别的分区：让最后一次点击自己走完切换
      if (!mounted || _section != section) {
        return;
      }
      // 搜索只作用于当前分区，换界面后旧关键词没有意义
      final bool clearedQuery = _query.isNotEmpty;
      if (clearedQuery) {
        _debounce?.cancel();
        _searchToken++;
        _searchController.clear();
        _query = '';
        _results = null;
        _searching = false;
        _searchTruncated = false;
        _searchError = null;
      }
      setState(() {
        _displayedSection = section;
        // 记下这次访问，超出上限的老分区连快照一起丢掉（见 [_keptSectionLimit]）
        _touchSection(section);
        // 离开一个正开着详情的分区时丢掉它的快照：下一帧它就不在树里，
        // 切换器的过渡状态跟着销毁，切回来直接是列表，不会继续淡出旧详情。
        if (leavingDetail) {
          _forgetSection(previous);
        }
        _selectedArtist = null;
        _selectedAlbumKey = null;
        _selectedPlaylistId = null;
        // 退回来源分区时，把那个分区自己的详情层级还回去（歌单还开着就还是
        // 歌单）。这一步必须排在上面三行之后：清空是「换分区」的默认动作。
        restore?.call();
        // 已在上面清过搜索词时，让所有分区快照过期，否则切回来会用到带过滤的旧快照
        if (clearedQuery) {
          _stateVersion += 1;
        }
        if (select == null) {
          // 已有快照的分区这一帧先显示旧内容，淡入结束后再补新数据
          _justSwitched = section;
        } else {
          // 一步进详情：这一帧就得构建详情，不能拿目标分区的列表快照顶着
          // （带着它会出现「先闪一下列表再跳走」）。jumpToken 加一，让切换器
          // 直接换页、不做过渡。
          _sectionEpochs[section] = (_sectionEpochs[section] ?? 0) + 1;
          _forgetSection(section);
          _justSwitched = null;
          select();
        }
      });
      _clearSelection();

      // 数据加载会同步进入 FFI（数据库查询 / 输出设备查询），
      // 放在点击那一帧会把水波纹压住，所以挪到这里
      if (section == LibrarySection.playlists) {
        unawaited(_loadPlaylists());
      }
      if (section == LibrarySection.favorites) {
        unawaited(_loadFavorites());
      }
      if (section == LibrarySection.history) {
        unawaited(_loadHistory());
      }
      if (section == LibrarySection.settings) {
        unawaited(_refreshDevices());
        // 热插拔系统不会通知：设置页开着时低频轮询设备列表
        _deviceTimer?.cancel();
        _deviceTimer = Timer.periodic(
          const Duration(seconds: 3),
          (_) => unawaited(_refreshDevices()),
        );
      } else {
        _deviceTimer?.cancel();
        _deviceTimer = null;
      }

      _sectionFade.forward(from: 0);

      _sectionRefreshTimer?.cancel();
      _sectionRefreshTimer = Timer(const Duration(milliseconds: 170), () {
        // 淡入期间显示的是旧快照，这里补一次真数据。数据其实没变时
        // （切来切回、或该分区数据未刷新）不必重建——那一次 setState 会
        // 把整个分区再建一遍，是切换后 ~170ms 又卡一下的来源。
        final bool stale = _sectionVersions[section] != _stateVersion;
        _justSwitched = null;
        if (stale && mounted && _displayedSection == section) {
          setState(() {});
        }
      });
    });
  }

  /// 底部播放岛：宽度封顶并居中。
  ///
  /// 两层 `ValueListenableBuilder` 各管一件事——进度每 500ms 推一次，
  /// 音量只在拖动时变——分开后拖滑块不会连带重算进度那一层。
  Widget _buildPlayerIsland() {
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _playerBarMaxWidth),
        child: ValueListenableBuilder<_PlaybackProgress>(
          valueListenable: _progress,
          builder:
              (
                BuildContext context,
                _PlaybackProgress progress,
                Widget? child,
              ) => ValueListenableBuilder<double>(
                // 音量单独一层：拖滑块只重建播放条，
                // 不推进状态版本、不连累当前分区
                valueListenable: _volumeNotifier,
                builder: (BuildContext context, double volume, Widget? child) =>
                    _buildPlayerBar(progress, volume),
              ),
        ),
      ),
    );
  }

  /// 底部播放岛。
  ///
  /// [volume] 走独立 notifier：拖动音量只重建这一个子树，不碰分区内容。
  Widget _buildPlayerBar(_PlaybackProgress progress, double volume) {
    return PlayerBar(
      key: _playerBarKey,
      spectrum: widget.spectrum,
      track: _currentTrack,
      isPlaying: progress.playing,
      isAvailable: _isAvailable,
      // 有曲目就允许拖：停止态下拖动只是先攒一个「续播点」，按播放时从
      // 那里开始（见 `_deferSeek`）。刚启动时引擎还是 stopped，进度条不该
      // 因此变灰、拖不动
      canSeek: _currentTrack != null,
      position: progress.position,
      duration: progress.duration,
      volume: volume,
      onPlayPause: () => unawaited(_togglePlayback()),
      onPrevious: () => unawaited(_previous()),
      onNext: () => unawaited(_next()),
      onSeekStart: _onSeekStart,
      onSeekChanged: _onSeekChanged,
      onSeekEnd: (double seconds) => unawaited(_onSeekEnd(seconds)),
      onVolumeChanged: _setVolume,
      onToggleMute: _toggleMute,
      volumePanelPeek: _volumePeek,
      onShowQueue: () => unawaited(_showQueue()),
      repeat: _queue.repeat,
      shuffle: _queue.shuffle,
      onCyclePlayMode: _cyclePlayMode,
      onOpenNowPlaying: () => unawaited(_openNowPlaying()),
      onOpenArtist: _openArtistFromPlayerBar,
      // 多艺术家弹窗每行要头像：和正在播放页那条路用同一个取图函数
      artistCoverOf: _artistCoverOf,
      // 长按播放键定位：只在当前分区有可定位列表、且确实有曲目在播时接上
      // 无条件接上：定位函数内部会判断当前分区有没有可定位列表
      onLocateCurrent: _locateCurrentTrack,
    );
  }

  /// 分区宿主：所有访问过的分区都留在树里（`Offstage` 隐藏，不参与布局与绘制），
  /// 切回来直接复用快照。旧分区不会被销毁，滚动位置与图片缓存也就跟着保住了。
  ///
  /// 只遍历「访问过的分区 + 当前分区」：从没进过的分区不必建，否则启动时
  /// 会用空曲库把艺术家 / 专辑 / 设置先建一份空快照缓存起来，首次进入先闪
  /// 一帧「0 位艺术家」再补真实内容。
  Widget _buildSectionsHost(BuildContext context) {
    final Set<LibrarySection> visited = <LibrarySection>{
      ..._sections.keys,
      _displayedSection,
    };
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 记下静止时的内容区宽度（只在侧栏不动时更新，动画期间保持旧值）。
        // 这里直接赋值、不 setState：本次 build 紧接着就会读到它
        if (!_railAnimating) {
          _sectionRestWidth = constraints.maxWidth;
        }
        return _sectionsStack(context, visited);
      },
    );
  }

  Widget _sectionsStack(BuildContext context, Set<LibrarySection> visited) {
    final Widget sections = Stack(
      fit: StackFit.expand,
      children: <Widget>[
        for (final LibrarySection section in visited)
          Offstage(
            // 集合会随访问变化，必须给 key：否则按位置复用 Element，
            // 分区集合一变就错位拿到别的子树
            key: ValueKey<LibrarySection>(section),
            offstage: section != _displayedSection,
            child: TickerMode(
              enabled: section == _displayedSection,
              child: RepaintBoundary(child: _sectionBody(context, section)),
            ),
          ),
      ],
    );
    // 改元数据时整块内容区换成编辑界面：等价于一个临时分区，但目标曲目来自
    // 右键菜单，不该出现在侧栏。原来的分区用 Offstage 留在树里——返回时
    // 滚动位置、图片缓存、快照都还在，不用重建。
    //
    // 外层 Stack / Offstage 一直挂着（不只是编辑时才套）：结构一变，下面的
    // 分区子树会换位置重新挂载，滚动位置和图片缓存都白留了。打开与关闭都走
    // 淡入淡出 + 一点上浮，和分区详情同一条曲线。
    final bool editing = _metadataTrack != null || _metadataLoading;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Offstage(offstage: editing && !_metadataClosing, child: sections),
        if (editing)
          Positioned.fill(
            child: FadeTransition(
              opacity: _metadataFadeCurve,
              child: SlideTransition(
                position: _metadataSlide,
                child: ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  child: _buildMetadataEditor(context),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 元数据编辑区块（内容区已被替换）
  Widget _buildMetadataEditor(BuildContext context) {
    final Track? track = _metadataTrack;
    final TrackTags? tags = _metadataTags;
    if (track == null || tags == null) {
      return const Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 12),
            Text('正在读取标签…'),
          ],
        ),
      );
    }
    return TrackMetadataPane(
      // 换一首歌要整块重建（输入框的 controller 在 State 里）
      key: ValueKey<String>('metadata-${track.path}'),
      filePath: track.path,
      track: track,
      // 声道数库里不存：编辑页打开时读一次文件头
      onProbeChannels: () => audioChannels(path: track.path),
      coverPath: track.coverPath,
      tags: tags,
      lyricsText: _metadataLyrics,
      lyricsSource: _metadataSource,
      onShiftLyrics: (String text, int deltaMs) =>
          lyrics_api.lyricsShiftRaw(text: text, deltaMs: deltaMs),
      onPreviewLyric: (int positionMs) => _previewLyric(track, positionMs),
      onStopPreviewLyric: () => unawaited(_playback.pause()),
      // 切「.lrc / 音频标签」时按目标重读，内容跟着换
      onReadLyrics: (String target) async {
        final lyrics_api.RawLyrics raw = await lyrics_api.lyricsReadRaw(
          path: track.path,
          target: target,
        );
        return (text: raw.text, source: raw.source);
      },
      onPickCover: _pickMetadataCover,
      onSave: (MetadataDraft draft) => _saveMetadata(track, draft),
      onClose: _closeMetadataEditor,
      // 文件系统那两件事原本在列表右键菜单里，现在收进这个页面：
      // 右键菜单只剩整曲操作，「我的文件在哪」属于「这条记录对应哪个文件」
      onRevealInExplorer: () => unawaited(_revealInExplorer(track)),
      onCopyPath: () => unawaited(_copyPath(track)),
    );
  }

  /// 歌词编辑窗里的试听：把这首歌定位到 [positionMs] 放起来。
  ///
  /// 正在放的就是这首时只定位，不重置队列；否则用当前队列播到这一首，
  /// 队列里没有它就退化成单曲——试听不该把整张专辑的队列清掉。
  Future<void> _previewLyric(Track track, int positionMs) async {
    if (!_playback.isAvailable) {
      _showEngineNotice();
      return;
    }
    final Track? current = _queue.current;
    if (current == null || current.path != track.path) {
      await _playFrom(_queue.tracks, track);
    }
    await _serial(() async {
      await _playback.seek(positionMs / 1000);
      if (!_isPlaying) {
        await _playback.resume();
        _updatePlayer(() => _isPlaying = true);
        _publishProgress();
      }
    });
  }

  /// 分区内容。隐藏的分区外面套一层固定宽度。
  ///
  /// `Offstage` 只是不画，**layout 照做**（它要保住子树的状态）。侧栏展开 /
  /// 收起时宽度动画每帧都在改约束，于是访问过的每个分区都跟着重新布局一遍——
  /// 实测单帧 20~30ms，其中三成花在这些看不见的分区上。给它们一个不随动画
  /// 变化的宽度，约束稳定下来，就不会每帧重排了；切回来时宽度变一次，正常。
  Widget _sectionBody(BuildContext context, LibrarySection section) {
    final Widget built = _cachedSection(context, section);
    // **两种状态都要这层 SizedBox**，不能只给藏着的分区包。
    //
    // 以前显示中的分区直接返回、藏着的才包一层，于是它俩在树里是「两种
    // widget」：切走 / 切回时 `canUpdate` 判 false，整棵分区的 Element 被拆掉
    // 重建——滚动位置、图片订阅、布局全丢，实测一帧 150~200ms，就是切页时
    // 卡的那一下。始终包着，Element 就一直在原位，切回去只是换个约束。
    return SizedBox(
      width: section == _displayedSection
          // 显示中的跟着内容区走（侧栏展开 / 收起时每帧变），
          // 只有它看得见，该重排的就它一个
          ? double.infinity
          : _sectionRestWidth ?? double.infinity,
      child: built,
    );
  }

  /// 取（必要时构建）某个分区的快照。
  ///
  /// - 快照与当前状态版本一致：原样返回，Element 直接跳过子树重建
  /// - 刚切换过来且已有快照：先返回旧快照（切换帧零重建），淡入结束后再补
  /// - 隐藏分区：不重建，等切回来
  ///
  /// 上面三条都必须先看 [_selectionSignature]：签名不同说明这份快照是
  /// 「另一个页面」（列表 ↔ 某条详情），拿它顶着会先闪一下旧页面。
  Widget _cachedSection(BuildContext context, LibrarySection section) {
    final Widget? cached = _sections[section];
    if (cached != null) {
      final bool sameView =
          _sectionSelections[section] == _selectionSignature(section);
      if (sameView && _sectionVersions[section] == _stateVersion) {
        return cached;
      }
      if (sameView && section == _justSwitched) {
        return cached;
      }
      if (sameView && section != _displayedSection) {
        return cached;
      }
    }
    final Widget built = _buildSectionFor(context, section);
    _sections[section] = built;
    _sectionVersions[section] = _stateVersion;
    _sectionSelections[section] = _selectionSignature(section);
    return built;
  }

  /// 分区快照里「显示的是哪个页面」的签名。空串 = 该分区的列表。
  String _selectionSignature(LibrarySection section) {
    return switch (section) {
      LibrarySection.playlists => _selectedPlaylistId?.toString() ?? '',
      LibrarySection.artists => _selectedArtist ?? '',
      LibrarySection.albums => _selectedAlbumKey ?? '',
      // 音乐库分区里，统计、某一档音质、某个目录都是子界面
      LibrarySection.library =>
        _libraryStatsOpen
            ? 'stats'
            : _qualityDetail != null
            ? 'quality-${_qualityDetail!.name}'
            : _folderDetail != null
            ? 'folder-$_folderDetail'
            : '',
      LibrarySection.music ||
      LibrarySection.favorites ||
      LibrarySection.history ||
      LibrarySection.settings => '',
    };
  }

  /// 记录一次分区访问，并按上限淘汰更早的分区快照。
  ///
  /// 淘汰只丢「快照」不丢数据：`_tracks` 与各种缓存还在，切回来重建列表
  /// （`PageStorageKey` 会把滚动位置接上）。丢掉快照后那棵子树从树里摘掉，
  /// 列表项里的封面引用才会释放——这是唯一能让内存真正回落的地方。
  void _touchSection(LibrarySection section) {
    _sectionRecency
      ..remove(section)
      ..insert(0, section);
    while (_sectionRecency.length > _keptSectionLimit) {
      final LibrarySection stale = _sectionRecency.removeLast();
      if (stale == _displayedSection) {
        // 当前分区刚插到最前面，正常走不到这里；真走到了就别淘汰它
        _sectionRecency.insert(0, stale);
        break;
      }
      _forgetSection(stale);
      _sectionEpochs.remove(stale);
    }
  }

  /// 丢掉某个分区的快照，下一次 build 重新构建。
  void _forgetSection(LibrarySection section) {
    _sections.remove(section);
    _sectionVersions.remove(section);
    _sectionSelections.remove(section);
  }

  Widget _buildSectionFor(BuildContext context, LibrarySection section) {
    return switch (section) {
      LibrarySection.music => _buildMusicSection(context),
      LibrarySection.playlists => _buildPlaylistsSection(context),
      LibrarySection.history => _buildHistorySection(context),
      LibrarySection.favorites => _buildFavoritesSection(context),
      LibrarySection.artists => _buildArtistsSection(context),
      LibrarySection.albums => _buildAlbumsSection(context),
      LibrarySection.settings => _buildSettingsSection(context),
      LibrarySection.library => _buildLibrarySection(context),
    };
  }
}

/// 标题右侧的排序下拉，外观是描边胶囊。
/// 「自定义」的图标：歌单 / 收藏里表示「按手动拖出来的顺序」
const IconData _manualOrderIcon = Icons.reorder;

/// 排序方式对应的图标（菜单里共用）
IconData _sortIconOf(LibrarySort sort) => switch (sort) {
  LibrarySort.title => Icons.text_fields,
  LibrarySort.artist => Icons.person_outline,
  LibrarySort.album => Icons.album_outlined,
  LibrarySort.duration => Icons.schedule,
  LibrarySort.added => Icons.fiber_new_outlined,
};

/// 两段式排序控件：
///
/// 左段点开选方式（标题 / 艺术家 / …），右段一个箭头翻升降序。
/// 原来是一个整体下拉、按钮上写着「排序：标题」，又长又只有一个动作。
class _SortButton extends StatelessWidget {
  const _SortButton({
    required this.mode,
    required this.ascending,
    required this.onSelected,
    required this.onToggleDirection,
    this.allowManual = false,
    this.keySuffix,
  });

  /// 当前排序方式；`null` = 原序（只有 [allowOriginal] 时才会出现）
  final LibrarySort? mode;

  /// true = 升序
  final bool ascending;
  final ValueChanged<LibrarySort?> onSelected;
  final VoidCallback onToggleDirection;

  /// 菜单里是否提供「自定义」：歌单 / 收藏用（那两处的顺序是用户自己拖的），
  /// 歌曲页与专辑 / 艺术家详情没有这一项
  final bool allowManual;

  /// 测试定位用的 key 后缀。
  ///
  /// 分区都是 Offstage 常驻的，几处排序控件会同时挂在树上，不带后缀就撞 key。
  /// 歌曲页沿用 `library-sort`，其余各自带后缀。
  final String? keySuffix;

  String get _key =>
      keySuffix == null ? 'library-sort' : 'library-sort-$keySuffix';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    // 菜单里的每一项：左边是排序图标，当前那一项标主色 + 右端一枚勾
    Widget entry(
      IconData icon,
      String label,
      bool selected,
      LibrarySort? sort,
    ) {
      return MenuItemButton(
        // 菜单弹在 Overlay 里，同一个词在侧栏、列头也可能出现，
        // 测试要点菜单得靠这个 key，不要用 find.text(...).last
        key: ValueKey<String>(
          '$_key-item-${sort == null ? 'manual' : sort.name}',
        ),
        leadingIcon: Icon(
          icon,
          size: 18,
          color: selected ? scheme.primary : scheme.onSurfaceVariant,
        ),
        trailingIcon: selected
            ? Icon(Icons.check, size: 18, color: scheme.primary)
            : null,
        onPressed: () => onSelected(sort),
        child: Text(
          label,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: selected ? scheme.primary : null,
          ),
        ),
      );
    }

    return Container(
      key: ValueKey<String>(_key),
      height: _headerControlHeight,
      // 两段的墨迹都要贴着胶囊圆角裁掉
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(Radii.pill),
        border: Border.all(color: scheme.outline),
      ),
      // InkWell 的墨迹画在**最近一层 Material** 上：不在这里垫一个透明的，
      // 高亮就会一路画到 Scaffold 的 Material 上，跨出胶囊、范围完全不对
      child: Material(
        type: MaterialType.transparency,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            MenuAnchor(
              // 从胶囊左下角往下开：菜单本身比胶囊宽，居中开的话会压到
              // 右边那枚升降序箭头上
              style: const MenuStyle(
                alignment: AlignmentDirectional.bottomStart,
              ),
              alignmentOffset: const Offset(0, Spacing.xxs),
              menuChildren: <Widget>[
                // 菜单项长得都一样，先标一句这是「排序方式」
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.xxs,
                    Spacing.md,
                    Spacing.xxs,
                  ),
                  child: Text(
                    '排序方式',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                // 「自定义」排第一位：拖完想回到手动顺序时最好找
                if (allowManual)
                  entry(_manualOrderIcon, '自定义', mode == null, null),
                for (final LibrarySort item in LibrarySort.values)
                  entry(_sortIconOf(item), item.label, item == mode, item),
              ],
              // 撑满胶囊高度：InkWell 的高亮跟着 child 走，child 只有文字
              // 那么高的话，悬停高亮就是贴着文字的一条，铺不满左段
              builder:
                  (
                    BuildContext context,
                    MenuController controller,
                    Widget? child,
                  ) => SizedBox(
                    height: _headerControlHeight,
                    // 没放前导图标：文字块从这里就开始，左段不至于头重脚轻
                    child: InkWell(
                      onTap: () => controller.isOpen
                          ? controller.close()
                          : controller.open(),
                      child: Padding(
                        padding: const EdgeInsets.only(
                          left: Spacing.md,
                          right: Spacing.xs,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            // 按钮上只显示「标题」这类顺序名，不写「排序：」
                            Text(
                              mode?.label ?? '自定义',
                              key: ValueKey<String>('$_key-label'),
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: scheme.primary,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.arrow_drop_down,
                              size: 20,
                              color: scheme.primary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
            ),
            Container(width: 1, height: 20, color: scheme.outlineVariant),
            // 原序没有方向可言：箭头压暗且不可点，免得点了没反应
            Tooltip(
              message: mode == null ? '自定义' : (ascending ? '升序' : '降序'),
              child: InkWell(
                onTap: mode == null ? null : onToggleDirection,
                child: SizedBox(
                  width: 40,
                  height: _headerControlHeight,
                  child: Center(
                    child: Icon(
                      ascending ? Icons.arrow_upward : Icons.arrow_downward,
                      size: 18,
                      color: mode == null
                          ? scheme.onSurfaceVariant.withValues(alpha: 0.32)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DetailBar extends StatelessWidget {
  const _DetailBar({required this.label, required this.onBack});

  final String label;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Row(
      children: <Widget>[
        IconButton(
          onPressed: onBack,
          tooltip: '返回',
          icon: const Icon(Icons.arrow_back),
        ),
        const SizedBox(width: Spacing.xxs),
        Text(
          label,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 播放条需要的进度快照；配合 [ValueNotifier] 只刷新播放条。
@immutable
class _PlaybackProgress {
  const _PlaybackProgress({
    this.position = 0,
    this.duration = 0,
    this.playing = false,
  });

  final double position;
  final double duration;
  final bool playing;
}

/// 拖拽文件到窗口时的高亮提示；不拦截鼠标事件。
class _DropOverlay extends StatelessWidget {
  const _DropOverlay();

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return IgnorePointer(
      child: ColoredBox(
        color: scheme.scrim.withValues(alpha: 0.32),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: 40,
              vertical: Spacing.xl,
            ),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(Radii.xl),
              border: Border.all(color: scheme.primary, width: 2),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.library_music_outlined,
                  size: 48,
                  color: scheme.primary,
                ),
                const SizedBox(height: Spacing.sm),
                Text('松开即可导入音乐', style: theme.textTheme.titleMedium),
                const SizedBox(height: Spacing.xxs),
                Text(
                  '文件夹会整个扫描，单个音频文件按所在目录导入',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 串行执行链：同一时刻只跑一个任务，前一个失败不影响后一个。
///
/// 会话写盘、播放命令、收藏写库都需要「按顺序来」：交错会写出撕裂快照、
/// 让队列被多推一次，或者让数据库终态与界面相反。失败只记日志——各调用点
/// 自己负责给用户提示，这里再抛就成了未处理异常并毒化整条链。
class _SerialChain {
  Future<void> _tail = Future<void>.value();

  Future<void> run(Future<void> Function() action, {required String label}) {
    final Completer<void> done = Completer<void>();
    _tail = _tail.then((_) async {
      try {
        await action();
      } catch (error, stack) {
        debugPrint('$label失败：$error\n$stack');
      }
      if (!done.isCompleted) {
        done.complete();
      }
    });
    return done.future;
  }
}

/// 列表头部控件统一高度。
///
/// M3 按钮默认带 8px 透明点击热区（盒 48、可见填充 40），而排序那颗胶囊是
/// 实打实的 40 —— 行高被撑到 48、胶囊居中后顶边差 4px，看着就一高一矮。
/// 这里把所有头部控件都收成 40：盒子、填充、胶囊完全对齐。
const double _headerControlHeight = 40;

/// 头部按钮统一样式（跟着 [_headerControlHeight] 走）。
///
/// `visualDensity` 必须显式写成 standard：主题用的是
/// `VisualDensity.adaptivePlatformDensity`，桌面平台取 `compact`（-2/-2），会把
/// `minimumSize` 的高度再削 8（40 → 32）；而排序那颗胶囊是手写的
/// `Container(height: 40)`，不受密度影响 —— 于是在 Windows 上一高一矮。
/// 单元测试默认跑在 android 平台（standard），所以只看测试是发现不了的。
ButtonStyle _headerButtonStyle() {
  return const ButtonStyle(
    visualDensity: VisualDensity.standard,
    minimumSize: WidgetStatePropertyAll<Size>(Size(0, _headerControlHeight)),
    padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: Spacing.md),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
}

/// 顶栏左侧的品牌：应用图标 + 名称。
///
/// 挪出侧栏之后不再受侧栏展开 / 收起影响，任何宽度下都完整显示；
/// 拖动窗口 / 双击最大化由它所在的整条拖动区接管。
class _TopBarBrand extends StatelessWidget {
  const _TopBarBrand({required this.onDragStart, required this.onDoubleTap});

  /// 只在品牌这一小块接管拖动与双击：顶栏其余空白由底色那层拖动区负责，
  /// 搜索区自己处理点击，不能被拖动手势抢走
  final VoidCallback onDragStart;
  final VoidCallback onDoubleTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    // 品牌标记：深色用与 exe / 托盘同源的位图，浅色换成透明底 + 琥珀色描边
    // 的矢量版——那块深色底板在浅色顶栏里太扎眼
    const Widget mark = SizedBox(
      key: ValueKey<String>('app-brand-mark'),
      width: 28,
      height: 28,
      child: LampBrandMark(size: 28),
    );

    return Semantics(
      container: true,
      label: 'Lamp Player',
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (_) => onDragStart(),
          onDoubleTap: onDoubleTap,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              mark,
              const SizedBox(width: Spacing.xs),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 140),
                child: Text(
                  'Lamp Player',
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
