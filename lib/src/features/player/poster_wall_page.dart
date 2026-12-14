import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/immersive_chrome.dart';
import '../../app/window_controls.dart';
import '../../app/title_bar.dart';
import '../../common/formatters/duration.dart';
import '../../common/hang_log.dart';
import '../../common/memory_log.dart';
import '../../common/widgets/album_cover.dart';
import '../../common/widgets/playing_bars.dart';
import '../../rust/api/lyrics.dart' as lyrics_api;
import '../../rust/api/model.dart';
import '../../theme/tokens.dart';
import '../library/library_sort.dart' show trackArtist;
import 'desktop_lyric_cue.dart' show karaokeLineEndMs;
import 'now_playing_page.dart' show NowPlayingData;
import 'playback_queue.dart';
import 'poster_wall_geometry.dart';
import 'poster_wall_layout.dart';
import 'shortcuts.dart';

/// 队列海报墙：把播放队列铺成一面可以四向拖动的墙。
///
/// 点一格放大成 6×6 的大卡；正在播放的那张卡里是封面、歌词行、进度和播放控制。
/// 队列不足时从头循环铺满，所以三首歌也能有一整面墙。
class PosterWallPage extends StatefulWidget {
  const PosterWallPage({
    super.key,
    required this.queue,
    required this.data,
    required this.onTogglePlay,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onPlayIndex,
    this.onPlayNextIndex,
    required this.onOpenNowPlaying,
    this.lyricsOf,
    this.lyricFontFamily,
    this.shortcuts = kDefaultShortcuts,
    this.windowControls,
  });

  final PlaybackQueue queue;
  final ValueListenable<NowPlayingData> data;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final ValueChanged<int> onPlayIndex;

  /// 「下一首播放」：把这一首插到当前曲目后面；为空时不显示这个按钮。
  final ValueChanged<int>? onPlayNextIndex;
  final VoidCallback onOpenNowPlaying;

  /// 当前曲目的歌词（整份时间轴）。
  ///
  /// 走闭包而不是提前塞一份：歌词是异步读出来的，墙的卡片不会为它重建，
  /// 每 250ms 的进度 tick 里现取一次，读到就直接有词。
  final lyrics_api.TrackLyrics? Function()? lyricsOf;

  /// 歌词字体（设置里的「歌词字体」）；为空表示跟随界面字体（主题）。
  ///
  /// 卡片里的歌词不走主题自带的文字层（当前行是 TextPainter 自绘），不显式传
  /// 下去就永远落在默认字体上。
  final String? lyricFontFamily;

  /// 键位表：墙是独立路由，拿不到曲库页那份绑定，得自己再挂一遍
  final List<ShortcutBinding> shortcuts;

  /// 自绘窗口控制；为空时（测试 / 非 Windows）只画页面内容。
  final WindowControls? windowControls;

  @override
  State<PosterWallPage> createState() => _PosterWallPageState();
}

/// 海报墙路由的名字：`popUntil` 靠它认出「栈里已经开着一面墙」，
/// 从播放页再进来时收掉上层回到它，而不是再叠一层。
const String posterWallRouteName = 'poster-wall';

/// 海报墙的转场：只做轻微缩放和一小段淡入，别盖住墙自己的入场波。
class PosterWallPageRoute extends PageRouteBuilder<void> {
  PosterWallPageRoute({required WidgetBuilder builder})
    : super(
        settings: const RouteSettings(name: posterWallRouteName),
        transitionDuration: const Duration(milliseconds: 160),
        reverseTransitionDuration: const Duration(milliseconds: 180),
        pageBuilder: (
          BuildContext context,
          Animation<double> animation,
          Animation<double> secondaryAnimation,
        ) => builder(context),
        transitionsBuilder:
            (
              BuildContext context,
              Animation<double> animation,
              Animation<double> secondaryAnimation,
              Widget child,
            ) {
              final Animation<double> curved = animation.drive(
                CurveTween(curve: Curves.easeOutCubic),
              );
              return FadeTransition(
                opacity: Tween<double>(begin: 0.82, end: 1).animate(curved),
                child: ScaleTransition(
                  scale: Tween<double>(begin: 1.008, end: 1).animate(curved),
                  child: child,
                ),
              );
            },
      );
}

class _PosterWallPageState extends State<PosterWallPage>
    with TickerProviderStateMixin {
  final PosterWallCamera _camera = PosterWallCamera();

  /// 镜头位置单独发信号：平移时只重建墙那一层的 `Transform`，整页不重建。
  final _CameraOffset _cameraPos = _CameraOffset();

  /// 当前可见块范围；跨块时才重建格子。
  ({int bx0, int bx1, int by0, int by1})? _visibleBounds;
  late final Ticker _ticker;
  late final AnimationController _entrance;
  Timer? _openMemTimer;

  /// 窗口尺寸变化的防抖：攒到停手再重铺一次。
  Timer? _layoutTimer;
  Size? _pendingLayout;

  /// 放大卡当前是不是还在视口里：不在就停掉歌词的逐字 ticker。
  bool _grownOnScreen = true;

  /// 墙里实际用过的封面解码档；卸载时逐个 evict，别把 40MB 缓存额度留在墙上。
  final Set<ImageProvider<Object>> _coverProviders = <ImageProvider<Object>>{};

  /// 已建好的格子 widget；换歌只影响「正在播放」那一两张，其余直接复用。
  final Map<String, Widget> _tileWidgets = <String, Widget>{};

  /// 正在缩回去的上一张大卡。
  _OutgoingGrown? _outgoing;
  late final AnimationController _outgoingMove;

  Duration _lastTick = Duration.zero;
  int _layoutEpoch = 0;
  PosterWallMetrics? _metrics;
  PosterWallViewport? _viewport;
  PosterWallScene? _scene;
  PosterWallSlot? _grown;
  Offset _waveCamera = Offset.zero;

  /// 换卡时大卡从哪张格子长出来；null 表示直接落在目标位置。
  Rect? _growFromRect;

  /// 每次点格子换卡 +1：目标位置和上一次重合（同一块里两格共用一个 6×6 槽位）
  /// 时靠它让大卡照样播一段「原地长起来」的动画。
  int _growToken = 0;

  /// 鼠标停在哪一格。用 notifier 单独驱动一层描边：hover 每跨一格就
  /// 重建整页的话，大卡里的歌词和进度也会跟着重排一遍。
  final ValueNotifier<PosterWallSlot?> _hoverNotifier =
      ValueNotifier<PosterWallSlot?>(null);

  /// 键盘光标停在哪一格。
  PosterWallSlot? _cursorSlot;

  /// Tab 进入键盘导航后，方向键才用来走位；否则方向键仍是快进 / 快退。
  bool _keyboardNav = false;

  /// 触摸板双指：记录起手视角与基准缩放，按比例切到最近的档位。
  double _pinchBaseZoom = 1;
  double _pinchBaseScale = 1;
  Offset _pinchPan = Offset.zero;

  int _currentIndex = -1;
  String? _currentPath;
  bool _initialized = false;
  bool _dragging = false;
  bool _pendingFollow = false;
  bool _prefsTouched = false;
  int? _dragPointer;
  Offset? _dragStart;
  VelocityTracker? _velocityTracker;
  bool _suppressTap = false;
  double _zoom = PosterWallMetrics.zoomDefault;

  /// 墙内设置的默认值
  double _tint = 0.52;
  bool _lightsOut = false;
  bool _showIndex = true;
  bool _follow = true;

  /// 大卡歌词下面跟不跟一行翻译（罗马音也算）
  bool _showTranslation = true;

  /// 静止一会儿之后把四角控件（左上标题、右上窗口键、右下两颗、大卡上的标签）
  /// 淡出去，鼠标一动再回来。只有指针活动会刷新倒计时：换歌、进度、歌词这些
  /// 自己动的画面不算「操作」。
  bool _autoHideChrome = true;

  /// 角上控件当前是否露着
  bool _chromeVisible = true;

  Timer? _chromeWatch;

  /// 这一轮已经静止了几拍；指针一动清零
  int _idleTicks = 0;

  static const String _tintKey = 'poster_wall_tint';
  static const String _lightsOutKey = 'poster_wall_lights_out';
  static const String _showIndexKey = 'poster_wall_show_index';
  static const String _followKey = 'poster_wall_follow';
  static const String _zoomKey = 'poster_wall_zoom';
  static const String _autoHideChromeKey = 'poster_wall_auto_hide_chrome';
  static const String _translationKey = 'poster_wall_translation';

  /// 静止 5 秒开始淡出，按 250ms 一拍数：20 拍
  static const Duration _chromeTick = Duration(milliseconds: 250);
  static const int _chromeIdleTicks = 20;

  /// 淡出 / 淡入时长
  static const Duration _chromeFade = Duration(milliseconds: 220);

  @override
  void initState() {
    super.initState();
    widget.data.addListener(_onData);
    unawaited(_restorePrefs());
    // 进了墙、首帧铺完之后再量一次，和入口处的「打开前」对得上增量。
    _openMemTimer = Timer(
      const Duration(seconds: 2),
      () => printMemory('海报墙 打开'),
    );
    _ticker = createTicker(_onTick);
    // 入场只跑一次：每格自己按波延迟取值，页面不再逐帧重建整面墙。
    _entrance = AnimationController(
      vsync: this,
      duration: Duration(
        milliseconds: (PosterWallEntrance.total * 1000).round(),
      ),
    );
    _entrance.forward();
    _outgoingMove =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 460),
        )..addStatusListener((AnimationStatus status) {
          if (status == AnimationStatus.completed && mounted) {
            setState(() => _outgoing = null);
          }
        });
    _restartChromeTimer();
    // 自己画了一份窗口按钮：让全局那层让位，否则墙静止时它自己那两份还叠着
    if (widget.windowControls != null) {
      wallOwnsWindowControls.value = true;
    }
  }

  /// 指针动了一下：露出控件，并把倒计时推回原点。
  ///
  /// 不按事件数造 Timer（每帧都有一串 hover）：只挂一个 250ms 的周期计时，
  /// 指针一动就把「已经静止了几拍」清零。这样真的是「最后一次动之后 5 秒」，
  /// 而不是「第一拍没动之后再过 5 秒」——后者中间动一下就变成 10 秒。
  void _pokeChrome() {
    _idleTicks = 0;
    if (!_autoHideChrome) {
      if (!_chromeVisible) {
        setState(() => _chromeVisible = true);
      }
      return;
    }
    if (!_chromeVisible) {
      setState(() => _chromeVisible = true);
    }
    _chromeWatch ??= Timer.periodic(_chromeTick, _onChromeTick);
  }

  void _onChromeTick(Timer timer) {
    if (!mounted || !_autoHideChrome) {
      timer.cancel();
      _chromeWatch = null;
      return;
    }
    _idleTicks += 1;
    if (_idleTicks < _chromeIdleTicks) {
      return;
    }
    timer.cancel();
    _chromeWatch = null;
    if (_chromeVisible) {
      setState(() => _chromeVisible = false);
    }
  }

  void _restartChromeTimer() {
    _chromeWatch?.cancel();
    _chromeWatch = null;
    _idleTicks = 0;
    if (_autoHideChrome) {
      _chromeWatch = Timer.periodic(_chromeTick, _onChromeTick);
    }
  }

  /// 设置里开关这个功能：关掉立刻露出来，开着重新计时。
  void _setAutoHideChrome(bool value) {
    _autoHideChrome = value;
    if (!value) {
      _chromeVisible = true;
      _chromeWatch?.cancel();
      _chromeWatch = null;
    } else {
      _restartChromeTimer();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if ((MediaQuery.maybeOf(context)?.disableAnimations ?? false) &&
        _entrance.value < 1) {
      _entrance.value = 1;
    }
  }

  @override
  void dispose() {
    _openMemTimer?.cancel();
    _precacheTimer?.cancel();
    _chromeWatch?.cancel();
    if (widget.windowControls != null) {
      wallOwnsWindowControls.value = false;
    }
    printMemory('海报墙 关闭');
    for (final ImageProvider<Object> provider in _coverProviders) {
      unawaited(provider.evict());
    }
    _coverProviders.clear();
    _layoutTimer?.cancel();
    _pendingLayout = null;
    _cameraPos.dispose();
    _hoverNotifier.dispose();
    _outgoingMove.dispose();
    widget.data.removeListener(_onData);
    _entrance.dispose();
    _ticker.dispose();
    super.dispose();
  }

  /// 按「这一格还该不该重建」的键复用 widget。
  ///
  /// 换歌时只有 `isCurrent` 变，其余格子的 widget 实例完全一样，`Stack` 的
  /// `updateChildren` 会直接跳过，不再把整面墙 rebuild 一遍（那一下就是
  /// 切歌刚开始的停顿）。
  List<Widget> _tilesFor(
    PosterWallScene scene,
    PosterWallViewport viewport,
    List<Track> tracks,
    int current,
  ) {
    final bool showIndex = _showIndex && _zoom > PosterWallMetrics.zoomMin;
    final bool minimal = _zoom <= PosterWallMetrics.zoomMin;
    final List<Widget> out = <Widget>[];
    final Set<String> alive = <String>{};
    for (final PosterWallTile tile in scene.visibleTiles(
      _camera.position,
      viewport.size,
    )) {
      if (tile.grown) {
        continue;
      }
      final bool isCurrent = tile.song == current;
      // 只有放大卡所在的那一块会重排；别的块版式没变，widget 可以原样复用。
      final PosterWallSlot? grown = scene.grown;
      final bool inGrownBlock =
          grown != null && grown.bx == tile.slot.bx && grown.by == tile.slot.by;
      final String grownKey = inGrownBlock
          ? '${grown.bx}:${grown.by}:${grown.slot}'
          : 'plain';
      final bool focused = _keyboardNav && _cursorSlot == tile.slot;
      final String cacheKey =
          '${tile.slot.bx}:${tile.slot.by}:${tile.slot.slot}'
          '|${tracks[tile.song].path}'
          '|$isCurrent|$_layoutEpoch|$grownKey'
          '|${focused ? 1 : 0}'
          '|${_tint.toStringAsFixed(2)}|$_lightsOut'
          '|$showIndex|$minimal'
          '|${scene.metrics.pitch.toStringAsFixed(1)}';
      alive.add(cacheKey);
      out.add(
        _tileWidgets.putIfAbsent(
          cacheKey,
          () => _WallTile(
            key: ValueKey<String>(
              'poster-tile-${tile.slot.bx}:'
              '${tile.slot.by}:${tile.slot.slot}',
            ),
            tile: tile,
            wave: _entrance,
            waveCamera: _waveCamera,
            pitch: scene.metrics.pitch,
            track: tracks[tile.song],
            songIndex: tile.song,
            current: isCurrent,
            layoutEpoch: _layoutEpoch,
            tint: _tint,
            lightsOut: _lightsOut,
            showIndex: showIndex,
            minimal: minimal,
            focused: focused,
            radius: tile.cells.shortSide >= 3
                ? scene.metrics.radiusLarge
                : scene.metrics.radiusSmall,
            onCover: _trackCover,
            onTap: () => _growTile(tile),
          ),
        ),
      );
    }
    _tileWidgets.removeWhere((String key, Widget _) => !alive.contains(key));
    return out;
  }

  /// 旧大卡缩回它原本的小格并淡出，和新卡放大同时进行。
  void _startOutgoing(PosterWallScene scene, PosterWallSlot grown) {
    final PosterWallTile tile = scene.tileAt(grown);
    _outgoing = _OutgoingGrown(
      song: tile.song,
      from: tile.rect,
      to: scene.plainRectAt(grown),
      radius: scene.metrics.radiusSmall,
    );
    _outgoingMove.forward(from: 0);
  }

  void _trackCover(ImageProvider<Object> provider) {
    _coverProviders.add(provider);
  }

  /// 已经在放大档预取过的封面（`下标|解码宽度|路径`）。
  final Set<String> _precachedCovers = <String>{};

  Timer? _precacheTimer;

  /// 墙停稳之后，趁没人动的那会儿把「下一首」的封面先解到放大档。
  ///
  /// 绝不能在换卡那一帧去解：三张 640 的封面同时解码，光栅线程会卡出
  /// 十几毫秒的尖峰，正好落在卡刚起步的那几帧上。等动画（460ms）走完
  /// 再动手，那时的解码只落在静止画面上，看不出来。
  void _scheduleCoverPrecache() {
    _precacheTimer?.cancel();
    if (!mounted) {
      return;
    }
    _precacheTimer = Timer(const Duration(milliseconds: 600), _precacheCovers);
  }

  void _precacheCovers() {
    final PosterWallScene? scene = _scene;
    final PosterWallSlot? grown = scene?.grown;
    final List<Track> tracks = widget.queue.tracks;
    final PosterWallViewport? viewport = _viewport;
    if (!mounted || scene == null || grown == null || tracks.isEmpty) {
      return;
    }
    // 镜头 / 卡还在动就再等一会儿：解码和动画抢同一块光栅时间照样会掉帧。
    if (_ticker.isActive) {
      _scheduleCoverPrecache();
      return;
    }
    final double dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    if (_precachedCovers.length > 160) {
      _precachedCovers.clear();
    }

    // 1) 下一首的大卡档：切歌跟随时直接命中，不用冷解一张 640。
    final int next = _currentIndex + 1;
    if (next >= 0 && next < tracks.length) {
      _precacheOne(tracks[next].coverPath, scene.tileAt(grown).rect.width, dpr);
    }

    // 2) 视口外两圈的小格档：拖动幅度大一点、新块刚进画面时就有图可画，
    //    不会先闪一帧占位。小格档位只有 128 上下，几十张也就几百 KB。
    final Size size = viewport?.size ?? Size.zero;
    if (size.isEmpty) {
      return;
    }
    final double pitch = scene.metrics.pitch;
    final List<PosterWallTile> nearby = scene.visibleTiles(
      _camera.position - Offset(pitch * 2, pitch * 2),
      Size(size.width + pitch * 4, size.height + pitch * 4),
    );
    final double side = pitch * 3;
    final Set<int> seen = <int>{};
    for (final PosterWallTile tile in nearby) {
      if (tile.grown || tile.song < 0 || tile.song >= tracks.length) {
        continue;
      }
      if (!seen.add(tile.song)) {
        continue;
      }
      _precacheOne(tracks[tile.song].coverPath, side, dpr);
      if (seen.length >= 40) {
        break;
      }
    }
  }

  void _precacheOne(String? cover, double side, double dpr) {
    if (cover == null || cover.isEmpty) {
      return;
    }
    final String key = '${coverDecodeWidth(side, dpr)}|$cover';
    if (!_precachedCovers.add(key)) {
      return;
    }
    final ImageProvider<Object> provider = _coverProviderFor(cover, side, dpr);
    _coverProviders.add(provider);
    unawaited(
      precacheImage(
        provider,
        context,
        onError: (Object error, StackTrace? stackTrace) {},
      ),
    );
  }

  /// 可见集合变了才 setState；拖动期间绝大多数帧只更新 `_cameraPos`。
  void _syncTiles() {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null) {
      return;
    }
    final ({int bx0, int bx1, int by0, int by1}) next = scene.visibleBounds(
      _camera.position,
      viewport.size,
    );
    if (_visibleBounds == next) {
      return;
    }
    _visibleBounds = next;
    setState(() {});
  }

  void _publishCamera() {
    _cameraPos.set(_camera.position);
    _syncTiles();
    _updateGrownOnScreen();
  }

  bool _computeGrownOnScreen() {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    final PosterWallSlot? grown = scene?.grown;
    if (scene == null || viewport == null || grown == null) {
      return false;
    }
    final Rect screen = scene.tileAt(grown).rect.shift(-_camera.position);
    return screen.overlaps(Offset.zero & viewport.size);
  }

  void _updateGrownOnScreen() {
    final bool next = _computeGrownOnScreen();
    if (next == _grownOnScreen) {
      return;
    }
    setState(() => _grownOnScreen = next);
  }

  /// 镜头动起来时才跑帧循环；停稳就停 Ticker，不让墙静止时还占着 vsync。
  void _ensureTicking() {
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final double raw = (elapsed - _lastTick).inMicroseconds / 1000000;
    _lastTick = elapsed;
    // 卡顿一下回来时别让镜头一步窜很远；刚启动那帧 elapsed 可能还是 0，
    // 给一个 60fps 的步长，否则镜头会原地停一帧再走。
    final double dt = raw <= 0 ? 1 / 60 : raw.clamp(0.0, 0.05);
    final bool moved = _camera.step(dt);
    if (moved) {
      _publishCamera();
    }
    // 第一帧可能 dt=0，step 这帧不动但镜头还有目标；不能因为这一帧
    // 没位移就把 Ticker 停掉，否则刚点下的换卡镜头再也不会走。
    if (!_camera.isMoving) {
      _ticker.stop();
      _lastTick = Duration.zero;
    }
  }

  int _indexOfTrack(Track? track) {
    final String? path = track?.path;
    if (path != null && path.isNotEmpty) {
      // 队列允许同一首出现多次：先认队列当前下标，避免把第二份当成第一份。
      final Track? current = widget.queue.current;
      if (current != null && current.path == path && widget.queue.index >= 0) {
        return widget.queue.index;
      }
      final int index = widget.queue.tracks.indexWhere(
        (Track item) => item.path == path,
      );
      if (index >= 0) {
        return index;
      }
    }
    return widget.queue.index;
  }

  void _onData() {
    final Track? track = widget.data.value.track;
    final String? path = track?.path;
    final int index = _indexOfTrack(track);
    if (path == _currentPath && index == _currentIndex) {
      return;
    }
    _currentPath = path;
    _currentIndex = index;
    if (!mounted) {
      return;
    }
    // 曲目变了就得重建一次：下面 [_followCurrent] 在大卡已经在正确的歌上时
    // 只挪镜头、不重建（见那里的 `_grown == copy`），不先把格子重画一遍的话
    // 大卡会停在旧曲目上——一直等到下一次整页刷新（比如 5 秒后控件淡出）才变。
    setState(() {});
    if (_scene == null) {
      return;
    }
    if (_dragPointer != null) {
      _pendingFollow = _follow;
      return;
    }
    if (_follow) {
      _followCurrent(animate: true);
    }
  }

  void _initCurrent({required bool animate}) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || scene.songCount <= 0) {
      return;
    }
    final int index = _currentIndex >= 0 ? _currentIndex : 0;
    final PosterWallSlot? copy = scene.nearestCopy(
      index,
      Offset.zero,
      viewport.cardCenter,
    );
    if (copy == null) {
      _camera.snapTo(scene.initialCamera(index, viewport));
      _waveCamera = _camera.position;
      return;
    }
    _grown = copy;
    _cursorSlot = copy;
    _growFromRect = null;
    _scene = scene.withGrown(copy);
    final Offset target = _scene!.centerTarget(copy, viewport);
    if (animate) {
      _camera.animateTo(target);
      _ensureTicking();
    } else {
      _camera.snapTo(target);
    }
    // 入场波的延迟按这一刻的屏幕位置算，之后镜头怎么动都不影响。
    _waveCamera = _camera.position;
    _scheduleCoverPrecache();
  }

  /// 跟随当前曲目。
  ///
  /// [toNearest] 为 true 时按「离画面中心最近的那份拷贝」走（定位用）。
  /// 否则大卡本身就是这首歌时（用户刚点了这张卡的播放 / 点格把它放大了）
  /// 就留在原地：换到别的拷贝会从鼠标底下跳走。
  void _followCurrent({required bool animate, bool toNearest = false}) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || scene.songCount <= 0) {
      setState(() {});
      return;
    }
    final int index = _currentIndex >= 0 ? _currentIndex : 0;
    final PosterWallSlot? grown = _grown;
    final PosterWallSlot? copy =
        !toNearest && grown != null && scene.tileAt(grown).song == index
        ? grown
        : scene.nearestCopy(index, _camera.position, viewport.cardCenter);
    if (copy == null) {
      setState(() {});
      return;
    }
    // 目标就是当前这张大卡：只把镜头挪回中心，不重建大卡
    if (_grown == copy) {
      final Offset target = scene.centerTarget(copy, viewport);
      if ((target - _camera.position).distance > 0.5) {
        if (animate) {
          _camera.animateTo(target);
          _ensureTicking();
        } else {
          _camera.snapTo(target);
        }
        _publishCamera();
      }
      return;
    }
    // 和手动点格一致：新位置那张小格从自己的位置长成大卡，
    // 不是让旧大卡平移过去（那样看起来就是原地换了内容）。
    final PosterWallSlot? oldGrown = _grown;
    if (oldGrown != null) {
      _startOutgoing(scene, oldGrown);
    }
    final Rect from = scene.rectAt(copy);
    setState(() {
      _grown = copy;
      _cursorSlot = copy;
      _growFromRect = from;
      _scene = scene.withGrown(copy);
    });
    // 换卡之后才能算目标：大卡占的区域比小格大，按旧场景算会偏半个卡
    final Offset target = _scene!.centerTarget(copy, viewport);
    if (animate) {
      _camera.animateTo(target);
      _ensureTicking();
    } else {
      _camera.snapTo(target);
    }
    _publishCamera();
    _scheduleCoverPrecache();
  }

  /// 布局入口：尺寸或队列变了才重建场景。
  ///
  /// 拖窗口边缘时尺寸每帧都在变，按帧重建等于整墙连续重铺（每次都要重算
  /// 60 多格的版式）。这里攒 80ms 再应用一次，拖动期间先用旧版式顶着。
  void _ensureLayout(Size size) {
    final PosterWallMetrics metrics = PosterWallMetrics.forSize(
      size,
      zoom: _zoom,
    );
    final PosterWallViewport viewport = PosterWallViewport(size: size);
    final bool queueChanged = _scene?.songCount != widget.queue.length;
    if (metrics == _metrics && viewport == _viewport && !queueChanged) {
      _layoutTimer?.cancel();
      _pendingLayout = null;
      return;
    }
    if (!_initialized) {
      _applyLayout(size);
      return;
    }
    // 最大化 / 还原是一次性换掉半个窗口，不是拖边框那种一帧挪几像素。这种情况
    // 还攒 80ms 的话，新窗口里前几帧铺的还是全屏那套格子尺寸和镜头：大卡留在
    // 原来（全屏）的中心，在缩小后的窗口里就落到右下角闪一下，然后才跳回来。
    final PosterWallViewport? oldViewport = _viewport;
    if (oldViewport != null && _isLayoutJump(oldViewport.size, size)) {
      _applyLayout(size);
      return;
    }
    _pendingLayout = size;
    _layoutTimer?.cancel();
    _layoutTimer = Timer(const Duration(milliseconds: 80), () {
      if (!mounted) {
        return;
      }
      final Size? pending = _pendingLayout;
      if (pending == null) {
        return;
      }
      _applyLayout(pending);
      setState(() {});
    });
  }

  /// 这一次的尺寸变化够不够「一下子」（最大化 / 还原）：面积涨到 1.25 倍以上
  /// 或缩到 0.8 倍以下就算。拖边框时每帧只差百分之几，仍然走攒批。
  static bool _isLayoutJump(Size before, Size after) {
    final double area = before.width * before.height;
    if (area <= 0 || after.width <= 0 || after.height <= 0) {
      return true;
    }
    final double ratio = after.width * after.height / area;
    return ratio > 1.25 || ratio < 0.8;
  }

  /// 真正把新尺寸铺开：格距、视口、场景，以及镜头锚点。
  void _applyLayout(Size size) {
    _layoutTimer?.cancel();
    _pendingLayout = null;
    final PosterWallMetrics metrics = PosterWallMetrics.forSize(
      size,
      zoom: _zoom,
    );
    final PosterWallViewport viewport = PosterWallViewport(size: size);
    final PosterWallMetrics? oldMetrics = _metrics;
    final Offset oldCamera = _camera.position;
    final PosterWallViewport? oldViewport = _viewport;
    _metrics = metrics;
    _viewport = viewport;
    _visibleBounds = null;
    _scene = PosterWallScene(
      metrics: metrics,
      songCount: widget.queue.length,
      grown: _grown,
    );
    if (!_initialized) {
      _initialized = true;
      _currentPath = widget.data.value.track?.path;
      _currentIndex = _indexOfTrack(widget.data.value.track);
      _initCurrent(animate: false);
      return;
    }
    // 窗口改尺寸：所有格子直接落到新位置，不各自补一段 460ms 动画。
    _layoutEpoch += 1;
    final Offset oldCenter = oldViewport == null
        ? Offset(size.width / 2, size.height / 2)
        : Offset(oldViewport.size.width / 2, oldViewport.size.height / 2);
    final Offset newCenter = Offset(size.width / 2, size.height / 2);
    if (oldMetrics != null && oldMetrics.pitch != metrics.pitch) {
      // 换视角：保持屏幕中心底下是同一处墙面。
      final Offset world = oldCamera + oldCenter;
      _camera.snapTo(world * (metrics.pitch / oldMetrics.pitch) - newCenter);
      _scheduleCoverPrecache();
    } else if (oldViewport != null && oldCenter != newCenter) {
      // 只改窗口大小（最大化 / 拖边框）：格子尺寸不变，镜头原地不动的话原来
      // 居中的大卡就会被挤到左上角去，所以按视口中心差把整面墙挪回中间。
      //
      // 这里不 `_publishCamera()`：铺版也可能从 build 里同步发生（见
      // [_ensureLayout]），那一刻发通知会撞 markNeedsBuild，而 `build` 开头
      // 本来就 `setSilently`，同一帧就对齐了
      _camera.snapTo(oldCamera + oldCenter - newCenter);
    }
    // 视口变了，大卡可能被挤出 / 拉回画面：直接赋值，调用方会 setState。
    _grownOnScreen = _computeGrownOnScreen();
  }

  /// 屏幕点落在哪一格（世界坐标反查）；落在大卡上返回 null。
  ///
  /// 格子是世界坐标的 `Positioned`，外面套了一层平移；Flutter 的
  /// `RenderStack.hitTest` 会先判断自身尺寸，逆变换回来的世界坐标常常在
  /// 一屏之外，所以命中也走这里，而不是靠格子的 `onTap`。
  PosterWallSlot? _slotAt(Offset local) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || scene.songCount <= 0) {
      return null;
    }
    final PosterWallSlot? grown = scene.grown;
    if (grown != null &&
        scene.tileAt(grown).rect.shift(-_camera.position).contains(local)) {
      return null;
    }
    final Offset world = local + _camera.position;
    final int bx = (world.dx / scene.metrics.blockWidth).floor();
    final int by = (world.dy / scene.metrics.blockHeight).floor();
    final List<PosterUnitRect> rects = scene.rectsOf(bx, by);
    for (int slot = 0; slot < PosterWallLayout.slots; slot += 1) {
      if (scene.worldRect(bx, by, rects[slot]).contains(world)) {
        return PosterWallSlot(bx, by, slot);
      }
    }
    return null;
  }

  void _tapAt(Offset local) {
    final PosterWallSlot? slot = _slotAt(local);
    final PosterWallScene? scene = _scene;
    if (slot == null || scene == null) {
      return;
    }
    final PosterWallTile tile = scene.tileAt(slot);
    if (!tile.grown) {
      _growTile(tile);
    }
  }

  /// 鼠标悬停：只更新一格描边，拖动中不参与（不然拖墙时满屏描边乱跳）。
  void _updateHover(Offset local) {
    if (_dragPointer != null) {
      return;
    }
    // 顶栏那一带不参与：它盖在墙上面，鼠标落到按钮上时不该给底下格子描边。
    _hoverNotifier.value = local.dy < 72 ? null : _slotAt(local);
  }

  void _clearHover() {
    _hoverNotifier.value = null;
  }

  /// 键盘走位：从当前光标（没有就从正在播放那张）往这个方向找最近的格。
  void _moveCursor(int dx, int dy) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || scene.songCount <= 0) {
      return;
    }
    PosterWallSlot? from = _cursorSlot;
    if (from == null) {
      final int index = _currentIndex >= 0 ? _currentIndex : 0;
      from = scene.nearestCopy(index, _camera.position, viewport.cardCenter);
      if (from == null) {
        return;
      }
      // 第一次按键：光标先落在正在播放那张，同一次按键里再走一步，
      // 免得「按了没反应」。
    }
    final Offset origin = scene.rectAt(from).center;
    PosterWallSlot? best;
    double bestScore = double.infinity;
    for (final PosterWallTile tile in scene.visibleTiles(
      _camera.position,
      viewport.size,
    )) {
      if (tile.grown || tile.slot == from) {
        continue;
      }
      final Offset center = tile.rect.center;
      final double ox = center.dx - origin.dx;
      final double oy = center.dy - origin.dy;
      final double along;
      final double across;
      if (dx != 0) {
        if (ox * dx <= 1) {
          continue;
        }
        along = ox.abs();
        across = oy.abs();
      } else {
        if (oy * dy <= 1) {
          continue;
        }
        along = oy.abs();
        across = ox.abs();
      }
      // 太斜的格子跳过：横向走位时不该跳到另一行的邻居。
      if (across > along * 1.6) {
        continue;
      }
      final double score = along + across * 2.2;
      if (score < bestScore) {
        bestScore = score;
        best = tile.slot;
      }
    }
    if (best == null) {
      return;
    }
    setState(() => _cursorSlot = best);
    _revealSlot(best, scene, viewport);
  }

  /// 离屏幕中心最近的可见小格（放大卡不算）。
  PosterWallSlot? _nearestPlainSlot(
    PosterWallScene scene,
    PosterWallViewport viewport,
  ) {
    final Offset center = viewport.cardCenter;
    final Rect view = Rect.fromLTWH(
      0,
      0,
      viewport.size.width,
      viewport.size.height,
    );
    PosterWallSlot? best;
    double bestDistance = double.infinity;
    for (final PosterWallTile tile in scene.visibleTiles(
      _camera.position,
      viewport.size,
    )) {
      if (tile.grown) {
        continue;
      }
      final Rect screen = tile.rect.shift(-_camera.position);
      if (!view.overlaps(screen)) {
        continue;
      }
      final double distance = (screen.center - center).distance;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = tile.slot;
      }
    }
    return best;
  }

  /// 光标走出视口时把镜头跟过去（留 48 的边）。
  void _revealSlot(
    PosterWallSlot slot,
    PosterWallScene scene,
    PosterWallViewport viewport,
  ) {
    final Rect world = scene.rectAt(slot);
    final Rect screen = world.shift(-_camera.position);
    final Rect safe = Rect.fromLTWH(
      0,
      0,
      viewport.size.width,
      viewport.size.height,
    ).deflate(48);
    if (safe.contains(screen.topLeft) && safe.contains(screen.bottomRight)) {
      return;
    }
    _camera.animateTo(world.center - viewport.size.center(Offset.zero));
    _ensureTicking();
  }

  /// 收起大卡（Esc 的第一层），光标停在它原来那一格。
  void _collapseGrown() {
    final PosterWallScene? scene = _scene;
    final PosterWallSlot? grown = scene?.grown;
    if (scene == null || grown == null) {
      return;
    }
    _startOutgoing(scene, grown);
    setState(() {
      _cursorSlot = grown;
      _grown = null;
      _growFromRect = null;
      _scene = scene.withGrown(null);
    });
  }

  /// 墙内的键盘处理。
  ///
  /// 方向键在播放器里本来就是「快进 / 快退」，所以走位单独开一层：
  /// 按 Tab 进入键盘导航（光标亮起），这时方向键选格、Enter 放大、
  /// Esc 退出导航；没进入导航时这些键原样交给快捷键。
  KeyEventResult _onWallKey(KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final LogicalKeyboardKey key = event.logicalKey;

    if (key == LogicalKeyboardKey.tab) {
      _pokeChrome();
      setState(() => _keyboardNav = !_keyboardNav);
      if (_keyboardNav) {
        final PosterWallScene? scene = _scene;
        final PosterWallViewport? viewport = _viewport;
        if (scene != null && viewport != null) {
          // 原光标可能正落在放大卡上（它没有小格描边），换到最近的可见小格。
          final PosterWallSlot? slot = _nearestPlainSlot(scene, viewport);
          if (slot != null) {
            _cursorSlot = slot;
          }
        }
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.escape) {
      if (_keyboardNav) {
        setState(() => _keyboardNav = false);
        return KeyEventResult.handled;
      }
      if (_grown != null) {
        _pokeChrome();
        _collapseGrown();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (!_keyboardNav) {
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final PosterWallSlot? slot = _cursorSlot;
      final PosterWallScene? scene = _scene;
      if (slot != null && scene != null) {
        final PosterWallTile tile = scene.tileAt(slot);
        if (!tile.grown && tile.song >= 0) {
          _pokeChrome();
          _growTile(tile);
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }

    final int dx = key == LogicalKeyboardKey.arrowLeft
        ? -1
        : key == LogicalKeyboardKey.arrowRight
        ? 1
        : 0;
    final int dy = key == LogicalKeyboardKey.arrowUp
        ? -1
        : key == LogicalKeyboardKey.arrowDown
        ? 1
        : 0;
    if (dx == 0 && dy == 0) {
      return KeyEventResult.ignored;
    }
    _pokeChrome();
    _moveCursor(dx, dy);
    return KeyEventResult.handled;
  }

  void _onPanZoomStart(PointerPanZoomStartEvent event) {
    // 双指进来就把单指拖动状态清掉，免得两根手指一起被当成拖墙。
    _dragPointer = null;
    _dragStart = null;
    _velocityTracker = null;
    _dragging = false;
    _ticker.stop();
    _lastTick = Duration.zero;
    _pinchBaseZoom = _zoom;
    _pinchBaseScale = 1;
    _pinchPan = Offset.zero;
  }

  void _onPanZoomUpdate(PointerPanZoomUpdateEvent event) {
    final Offset delta = event.pan - _pinchPan;
    _pinchPan = event.pan;
    if (delta != Offset.zero) {
      _camera.dragTo(_camera.position - delta);
      _publishCamera();
    }
    if (_pinchBaseScale <= 0) {
      return;
    }
    final double ratio = event.scale / _pinchBaseScale;
    // 跨档才切：手指微抖不该在相邻两档之间来回跳。
    if ((ratio - 1).abs() < 0.12) {
      return;
    }
    final double next = PosterWallMetrics.snapZoom(_pinchBaseZoom * ratio);
    if (next == _zoom) {
      return;
    }
    // 触摸板没有单点坐标，按屏幕中心缩放，手感和双指捏合一致。
    _zoomTo(next, _viewport?.cardCenter ?? Offset.zero);
    _pinchBaseZoom = _zoom;
    _pinchBaseScale = event.scale;
  }

  void _onPanZoomEnd(PointerPanZoomEndEvent event) {
    _pinchPan = Offset.zero;
    _pinchBaseScale = 1;
  }

  void _growTile(PosterWallTile tile) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || tile.grown || _suppressTap) {
      return;
    }
    hangMark('海报墙：换卡 ${tile.song + 1}');
    _cursorSlot = tile.slot;
    final PosterWallScene next = scene.withGrown(tile.slot);
    final Offset target = next.centerTarget(tile.slot, viewport);
    if (_grown != null) {
      _startOutgoing(scene, _grown!);
    }
    setState(() {
      _grown = tile.slot;
      _growFromRect = tile.rect;
      _scene = next;
      _growToken += 1;
    });
    _camera.animateTo(target);
    _ensureTicking();
    _scheduleCoverPrecache();
  }

  void _locateCurrent() {
    if (_scene == null || _scene!.songCount <= 0) {
      return;
    }
    if (_currentIndex < 0) {
      _currentIndex = 0;
    }
    // 目标永远是「离画面中心最近的那份拷贝」：循环墙里同一首歌到处都是，
    // 不能按「大卡是不是当前曲目」判断——那样镜头拖远了也只会拉回原来那张，
    // 而不是最近的一张。
    //
    // 最近的那份正好已经是当前大卡时，[_followCurrent] 只挪镜头、不重建，
    // 不会在它背后缩出一层半透明副本（虚影）。
    _followCurrent(animate: true, toNearest: true);
  }

  /// 快进 / 快退；墙只拿到「绝对秒数」的 onSeek，当前位置自己算
  void _seekBy(double seconds) {
    final NowPlayingData now = widget.data.value;
    final double duration = now.duration;
    final double target = (now.position + seconds).clamp(
      0.0,
      duration > 0 ? duration : now.position + seconds,
    );
    widget.onSeek(target);
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_dragPointer != null || (event.buttons & kPrimaryButton) == 0) {
      return;
    }
    if (_keyboardNav) {
      setState(() => _keyboardNav = false);
    }
    _dragPointer = event.pointer;
    _dragStart = event.localPosition;
    _dragging = false;
    _suppressTap = false;
    _velocityTracker = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.localPosition);
    _ticker.stop();
    _lastTick = Duration.zero;
    _camera.beginDrag();
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _dragPointer) {
      return;
    }
    _velocityTracker?.addPosition(event.timeStamp, event.localPosition);
    final Offset start = _dragStart ?? event.localPosition;
    // 鼠标比手指精确：3px 就当作拖动；手指留 8px 的容错。
    final double slop = event.kind == PointerDeviceKind.mouse ? 3 : 8;
    if (!_dragging && (event.localPosition - start).distance > slop) {
      _dragging = true;
      _suppressTap = true;
    }
    if (_dragging) {
      _camera.dragTo(_camera.position - event.delta);
      _publishCamera();
    }
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.pointer != _dragPointer) {
      return;
    }
    if (_dragging) {
      final Velocity velocity =
          _velocityTracker?.getVelocity() ?? Velocity.zero;
      _camera.fling(
        Offset(-velocity.pixelsPerSecond.dx, -velocity.pixelsPerSecond.dy),
      );
      _ensureTicking();
      if (_pendingFollow) {
        _pendingFollow = false;
        _followCurrent(animate: true);
      }
    } else if (!_suppressTap) {
      _tapAt(event.localPosition);
    }
    _dragPointer = null;
    _dragStart = null;
    _velocityTracker = null;
    _dragging = false;
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (event.pointer != _dragPointer) {
      return;
    }
    _dragPointer = null;
    _dragStart = null;
    _velocityTracker = null;
    _dragging = false;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) {
      return;
    }
    if (HardwareKeyboard.instance.isControlPressed) {
      _zoomTo(
        PosterWallMetrics.stepZoom(_zoom, event.scrollDelta.dy < 0 ? 1 : -1),
        event.localPosition,
      );
      return;
    }
    // 滚轮方向不再自己翻：Windows / macOS 已经在输入层按系统的「滚动方向」
    // 处理过 delta，这里再反一次就成了双重反转。
    Offset delta = event.scrollDelta;
    // Shift+滚轮：把纵向滚轮换成横向平移，和常见编辑器一致。
    if (HardwareKeyboard.instance.isShiftPressed) {
      delta = Offset(delta.dy, 0);
    }
    _camera.dragTo(_camera.position + delta);
    _publishCamera();
  }

  void _zoomTo(double next, Offset focal) {
    final PosterWallMetrics? old = _metrics;
    final PosterWallViewport? viewport = _viewport;
    if (old == null || viewport == null) {
      return;
    }
    if (next == _zoom) {
      return;
    }
    final Offset world = _camera.position + focal;
    final PosterWallMetrics nextMetrics = PosterWallMetrics.forSize(
      viewport.size,
      zoom: next,
    );
    setState(() {
      _zoom = next;
      _metrics = nextMetrics;
      // 缩放时格距整体跳变：格子必须直接到新位置，否则它们一边按旧位置
      // 播 460ms 重排、镜头一边已经换算到新位置，画面就会来回闪。
      _layoutEpoch += 1;
      _visibleBounds = null;
      _scene = PosterWallScene(
        metrics: nextMetrics,
        songCount: widget.queue.length,
        grown: _grown,
      );
      _camera.snapTo(world * (nextMetrics.pitch / old.pitch) - focal);
    });
    _publishCamera();
    _prefsTouched = true;
    unawaited(_savePrefs());
  }

  Future<void> _restorePrefs() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (!mounted || _prefsTouched) {
        return;
      }
      final double tint = _validTint(prefs.getDouble(_tintKey)) ?? _tint;
      final bool lightsOut = prefs.getBool(_lightsOutKey) ?? _lightsOut;
      final bool showIndex = prefs.getBool(_showIndexKey) ?? _showIndex;
      final bool follow = prefs.getBool(_followKey) ?? _follow;
      final bool autoHideChrome =
          prefs.getBool(_autoHideChromeKey) ?? _autoHideChrome;
      final bool showTranslation =
          prefs.getBool(_translationKey) ?? _showTranslation;
      final double zoom = PosterWallMetrics.snapZoom(
        prefs.getDouble(_zoomKey) ?? _zoom,
      );
      setState(() {
        _tint = tint;
        _lightsOut = lightsOut;
        _showIndex = showIndex;
        _follow = follow;
        _autoHideChrome = autoHideChrome;
        _showTranslation = showTranslation;
      });
      _restartChromeTimer();
      if (zoom != _zoom) {
        final PosterWallViewport? viewport = _viewport;
        if (viewport != null) {
          _zoomTo(zoom, viewport.cardCenter);
        } else {
          setState(() => _zoom = zoom);
        }
      }
    } catch (_) {
      // 读不到就用默认值，别挡着墙出来
    }
  }

  Future<void> _savePrefs() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_tintKey, _tint);
      await prefs.setBool(_lightsOutKey, _lightsOut);
      await prefs.setBool(_showIndexKey, _showIndex);
      await prefs.setBool(_followKey, _follow);
      await prefs.setBool(_autoHideChromeKey, _autoHideChrome);
      await prefs.setBool(_translationKey, _showTranslation);
      await prefs.setDouble(_zoomKey, _zoom);
    } catch (_) {
      // 写不进就只影响下次打开
    }
  }

  static double? _validTint(double? value) {
    if (value == null) {
      return null;
    }
    for (final double allowed in <double>[0, 0.32, 0.52, 0.70]) {
      if ((allowed - value).abs() < 0.001) {
        return allowed;
      }
    }
    return 0.52;
  }

  Future<void> _openSettings() async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) {
          void change(VoidCallback apply) {
            _prefsTouched = true;
            setState(apply);
            setDialogState(() {});
            unawaited(_savePrefs());
          }

          final ThemeData theme = Theme.of(context);
          final ColorScheme scheme = theme.colorScheme;

          Widget label(String title, String value) {
            return Row(
              children: <Widget>[
                Text(title, style: theme.textTheme.titleSmall),
                const Spacer(),
                Text(
                  value,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            );
          }

          Widget toggle({
            required String title,
            required String subtitle,
            required bool value,
            required ValueChanged<bool> onChanged,
          }) {
            return SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(title),
              subtitle: Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              value: value,
              onChanged: onChanged,
            );
          }

          return Dialog(
            key: const ValueKey<String>('poster-wall-settings-dialog'),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: 380,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.lg,
                  Spacing.md,
                  Spacing.md,
                  Spacing.lg,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    SizedBox(
                      height: 40,
                      child: Row(
                        children: <Widget>[
                          Text('海报墙设置', style: theme.textTheme.titleMedium),
                          const Spacer(),
                          IconButton(
                            key: const ValueKey<String>(
                              'poster-wall-settings-close',
                            ),
                            tooltip: '关闭',
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            icon: const Icon(Icons.close, size: 20),
                            constraints: const BoxConstraints.tightFor(
                              width: 40,
                              height: 40,
                            ),
                            padding: EdgeInsets.zero,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: Spacing.md),
                    label('海报染色', _tintLabel(_tint)),
                    const SizedBox(height: Spacing.xs),
                    SegmentedButton<double>(
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      segments: const <ButtonSegment<double>>[
                        ButtonSegment<double>(value: 0, label: Text('关')),
                        ButtonSegment<double>(value: 0.32, label: Text('弱')),
                        ButtonSegment<double>(value: 0.52, label: Text('中')),
                        ButtonSegment<double>(value: 0.70, label: Text('强')),
                      ],
                      selected: <double>{_tint},
                      onSelectionChanged: (Set<double> value) =>
                          change(() => _tint = value.first),
                    ),
                    const SizedBox(height: Spacing.lg),
                    label('视角', '${_zoomLabel(_zoom)}×'),
                    Slider(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                      ),
                      value: _zoom,
                      min: PosterWallMetrics.zoomMin,
                      max: PosterWallMetrics.zoomMax,
                      divisions: PosterWallMetrics.zoomSteps.length - 1,
                      label: '${_zoomLabel(_zoom)}×',
                      onChanged: (double value) {
                        final double next = PosterWallMetrics.snapZoom(value);
                        if (next == _zoom) {
                          return;
                        }
                        _zoomTo(next, _viewport?.cardCenter ?? Offset.zero);
                        setDialogState(() {});
                      },
                    ),
                    const SizedBox(height: Spacing.sm),
                    toggle(
                      title: '关灯',
                      subtitle: '除了正在播放的那首，其余格子压暗',
                      value: _lightsOut,
                      onChanged: (bool value) =>
                          change(() => _lightsOut = value),
                    ),
                    toggle(
                      title: '显示序号',
                      subtitle: '格子左上角标出队列位置',
                      value: _showIndex,
                      onChanged: (bool value) =>
                          change(() => _showIndex = value),
                    ),
                    toggle(
                      title: '显示歌词翻译',
                      subtitle: '大卡里当前行下面跟一行翻译或罗马音',
                      value: _showTranslation,
                      onChanged: (bool value) =>
                          change(() => _showTranslation = value),
                    ),
                    toggle(
                      title: '切歌时自动跟随',
                      subtitle: '镜头滑到新歌最近的一份并放大',
                      value: _follow,
                      onChanged: (bool value) => change(() => _follow = value),
                    ),
                    toggle(
                      title: '静止后隐藏控件',
                      subtitle: '5 秒没有操作，四角的按钮和标签淡出',
                      value: _autoHideChrome,
                      onChanged: (bool value) =>
                          change(() => _setAutoHideChrome(value)),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  static String _tintLabel(double tint) => switch (tint) {
    0 => '关',
    0.32 => '弱',
    0.52 => '中',
    0.70 => '强',
    _ => '中',
  };

  static String _zoomLabel(double zoom) {
    final int hundredths = (zoom * 100).round();
    if (hundredths % 100 == 0) {
      return '${hundredths ~/ 100}';
    }
    if (hundredths % 10 == 0) {
      return '${hundredths ~/ 100}.${(hundredths % 100) ~/ 10}';
    }
    return '${hundredths ~/ 100}.${(hundredths % 100).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final Size size = MediaQuery.sizeOf(context);
    _ensureLayout(size);
    _cameraPos.setSilently(_camera.position);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    final PosterWallTile? grownTile = scene?.grown == null
        ? null
        : scene!.tileAt(scene.grown!);
    if (scene != null && viewport != null) {
      // 本次 build 铺的就是这一片；之后拖动只在跨块时才需要重铺。
      _visibleBounds = scene.visibleBounds(_camera.position, viewport.size);
    }

    return Scaffold(
      key: const ValueKey<String>('poster-wall-page'),
      backgroundColor: scheme.surfaceContainerLowest,
      body: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          ...shortcutBindings(<ShortcutAction, VoidCallback>{
            ShortcutAction.togglePlay: () => unawaited(widget.onTogglePlay()),
            ShortcutAction.next: () => unawaited(widget.onNext()),
            ShortcutAction.previous: () => unawaited(widget.onPrevious()),
            ShortcutAction.seekForward: () => _seekBy(5),
            ShortcutAction.seekBackward: () => _seekBy(-5),
            ShortcutAction.locateCurrent: _locateCurrent,
            ShortcutAction.mediaTogglePlay: () =>
                unawaited(widget.onTogglePlay()),
            ShortcutAction.mediaNext: () => unawaited(widget.onNext()),
            ShortcutAction.mediaPrevious: () => unawaited(widget.onPrevious()),
          }, bindings: widget.shortcuts),
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.of(context).maybePop(),
        },
        child: Focus(
          autofocus: true,
          onKeyEvent: (FocusNode node, KeyEvent event) => _onWallKey(event),
          // 这里刻意不再挂 `ValueListenableBuilder(data)`：进度每 250ms 推一次，
          // 挂上等于整面墙连同大卡一起重建（一次十几毫秒，切歌时正好叠上换卡）。
          // 换歌只看下标，`_onData` 已经 setState；卡片自己的进度由
          // `_GrownPosterCard` 内部的监听负责。
          child: Builder(
            builder: (BuildContext context) {
              final NowPlayingData data = widget.data.value;
              final List<Track> tracks = widget.queue.tracks;
              final bool empty = tracks.isEmpty;
              final int current = _currentIndex >= 0
                  ? _currentIndex
                  : dataIndex(data);
              final int total = tracks.length;
              final String subtitle = empty
                  ? '队列还是空的'
                  : current >= 0 && current < total
                  ? '$total 首 · 正在播放第 ${current + 1} 首'
                  : '$total 首';

              return MouseRegion(
                onHover: (PointerHoverEvent event) =>
                    _updateHover(event.localPosition),
                onExit: (PointerExitEvent _) => _clearHover(),
                child: Listener(
                  // 只用来「知道有人动过鼠标」：translucent 不拦事件，下面的拖动、
                  // 点击照旧落到墙上
                  behavior: HitTestBehavior.translucent,
                  onPointerHover: (PointerHoverEvent _) => _pokeChrome(),
                  onPointerDown: (PointerDownEvent _) => _pokeChrome(),
                  onPointerMove: (PointerMoveEvent _) => _pokeChrome(),
                  onPointerSignal: (PointerSignalEvent _) => _pokeChrome(),
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      Positioned.fill(
                        key: const ValueKey<String>('poster-wall-backdrop'),
                        child: _WallBackdrop(scheme: scheme),
                      ),
                      Listener(
                        key: const ValueKey<String>('poster-wall-gesture'),
                        onPointerSignal: _onPointerSignal,
                        onPointerPanZoomStart: _onPanZoomStart,
                        onPointerPanZoomUpdate: _onPanZoomUpdate,
                        onPointerPanZoomEnd: _onPanZoomEnd,
                        onPointerDown: _onPointerDown,
                        onPointerMove: _onPointerMove,
                        onPointerUp: _onPointerUp,
                        onPointerCancel: _onPointerCancel,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: Stack(
                            clipBehavior: Clip.none,
                            // 每个孩子都要带 key：外层这些层是条件出现的，靠下标匹配
                            // 会让「旧大卡退场层撤掉」那一刻把新大卡的元素顶掉重挂，
                            // 于是刚长完的大卡又从小格重新长一遍。
                            children: <Widget>[
                              if (scene != null && viewport != null && !empty)
                                Positioned.fill(
                                  key: const ValueKey<String>(
                                    'poster-wall-field',
                                  ),
                                  child: AnimatedBuilder(
                                    animation: _cameraPos,
                                    builder:
                                        (BuildContext context, Widget? child) =>
                                            Transform.translate(
                                              offset: -_cameraPos.value,
                                              child: child,
                                            ),
                                    // 整墙一个边界：拖动时只换矩阵，格子既不重建也不重绘。
                                    child: RepaintBoundary(
                                      child: Stack(
                                        clipBehavior: Clip.none,
                                        children: <Widget>[
                                          ..._tilesFor(
                                            scene,
                                            viewport,
                                            tracks,
                                            current,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              if (empty)
                                Center(
                                  key: const ValueKey<String>(
                                    'poster-wall-empty',
                                  ),
                                  child: Text(
                                    '队列还是空的，先从曲库播放一首',
                                    style: Theme.of(context).textTheme.bodyLarge
                                        ?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                        ),
                                  ),
                                ),
                              if (!empty)
                                const IgnorePointer(
                                  key: ValueKey<String>('poster-wall-vignette'),
                                  // 压暗和暗角合成一张静态图：两个全屏图层
                                  // 每帧各合成一次，墙动的时候纯属浪费。
                                  child: RepaintBoundary(
                                    child: CustomPaint(
                                      painter: _WallScrimPainter(),
                                      child: SizedBox.expand(),
                                    ),
                                  ),
                                ),
                              if (!empty)
                                Positioned.fill(
                                  key: const ValueKey<String>(
                                    'poster-wall-hover-ring',
                                  ),
                                  child: IgnorePointer(
                                    child: AnimatedBuilder(
                                      animation: Listenable.merge(<Listenable>[
                                        _hoverNotifier,
                                        _cameraPos,
                                      ]),
                                      builder: (BuildContext context, Widget? child) {
                                        final PosterWallSlot? slot =
                                            _hoverNotifier.value;
                                        final PosterWallScene? current = _scene;
                                        // 键盘导航时焦点框由格子自己画，两圈不叠。
                                        if (slot == null ||
                                            current == null ||
                                            _keyboardNav) {
                                          return const SizedBox.shrink();
                                        }
                                        final PosterWallTile tile = current
                                            .tileAt(slot);
                                        if (tile.grown) {
                                          return const SizedBox.shrink();
                                        }
                                        final Rect rect = tile.rect.shift(
                                          -_cameraPos.value,
                                        );
                                        return Stack(
                                          clipBehavior: Clip.none,
                                          children: <Widget>[
                                            Positioned(
                                              left: rect.left,
                                              top: rect.top,
                                              width: rect.width,
                                              height: rect.height,
                                              child: DecoratedBox(
                                                key: const ValueKey<String>(
                                                  'poster-tile-hover-ring',
                                                ),
                                                decoration: BoxDecoration(
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                        tile.cells.shortSide >=
                                                                3
                                                            ? current
                                                                  .metrics
                                                                  .radiusLarge
                                                            : current
                                                                  .metrics
                                                                  .radiusSmall,
                                                      ),
                                                  border: Border.all(
                                                    color: scheme.primary
                                                        .withValues(alpha: 0.6),
                                                    width: 1.5,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                ),
                              if (_outgoing != null && !empty)
                                AnimatedBuilder(
                                  key: const ValueKey<String>(
                                    'poster-outgoing-card',
                                  ),
                                  animation: Listenable.merge(<Listenable>[
                                    _cameraPos,
                                    _outgoingMove,
                                  ]),
                                  // 旧卡整张只建一次（带自己的重绘边界）：缩回去的
                                  // 每帧只是换一次矩阵和透明度，不再重建封面。
                                  child: RepaintBoundary(
                                    child: SizedBox(
                                      width: _outgoing!.from.width,
                                      height: _outgoing!.from.height,
                                      child: _SmallPoster(
                                        track: tracks[_outgoing!.song],
                                        index: _outgoing!.song,
                                        current: false,
                                        width: _outgoing!.from.width,
                                        height: _outgoing!.from.height,
                                        radius: _outgoing!.radius,
                                        tint: _tint,
                                        showIndex: false,
                                        onCover: _trackCover,
                                      ),
                                    ),
                                  ),
                                  builder:
                                      (BuildContext context, Widget? child) {
                                        final _OutgoingGrown out = _outgoing!;
                                        // 退场要立刻动身。用 easeInCubic 时前 20% 几乎是平的：
                                        // 镜头不动（自动切歌多半是邻格）的那一下，整张旧大卡会
                                        // 原地「钉」住一百多毫秒，看着就是开头的顿。
                                        final double p = Curves.easeOutCubic
                                            .transform(_outgoingMove.value);
                                        final Rect rect =
                                            Rect.lerp(out.from, out.to, p) ??
                                            out.to;
                                        return Positioned(
                                          left: rect.left - _cameraPos.value.dx,
                                          top: rect.top - _cameraPos.value.dy,
                                          width: rect.width,
                                          height: rect.height,
                                          child: IgnorePointer(
                                            child: Opacity(
                                              opacity: (1 - p * 1.1).clamp(
                                                0.0,
                                                1.0,
                                              ),
                                              child: ClipRRect(
                                                borderRadius:
                                                    BorderRadius.circular(
                                                      out.radius,
                                                    ),
                                                child: FittedBox(
                                                  fit: BoxFit.fill,
                                                  child: child,
                                                ),
                                              ),
                                            ),
                                          ),
                                        );
                                      },
                                ),
                              if (grownTile != null && scene != null)
                                AnimatedBuilder(
                                  key: const ValueKey<String>(
                                    'poster-grown-layer',
                                  ),
                                  animation: _cameraPos,
                                  builder:
                                      (BuildContext context, Widget? child) =>
                                          _GrownCardLayer(
                                            key: const ValueKey<String>(
                                              'poster-grown-card',
                                            ),
                                            tile: grownTile,
                                            fromRect:
                                                _growFromRect ?? grownTile.rect,
                                            camera: _cameraPos.value,
                                            wave: _entrance,
                                            waveCamera: _waveCamera,
                                            pitch: scene.metrics.pitch,
                                            layoutEpoch: _layoutEpoch,
                                            growToken: _growToken,
                                            radius: scene.metrics.radiusGrown,
                                            content: child!,
                                          ),
                                  // 内容只建一次；镜头动时只重算大卡的屏幕位置。
                                  child: _GrownPosterCard(
                                    data: widget.data,
                                    track: tracks[grownTile.song],
                                    index: grownTile.song,
                                    total: total,
                                    isCurrent: grownTile.song == current,
                                    lyricsOf: widget.lyricsOf,
                                    lyricFontFamily: widget.lyricFontFamily,
                                    showTranslation: _showTranslation,
                                    lyricsActive: _grownOnScreen,
                                    onTogglePlay: widget.onTogglePlay,
                                    onPrevious: widget.onPrevious,
                                    onNext: widget.onNext,
                                    onSeek: widget.onSeek,
                                    onPlayIndex: widget.onPlayIndex,
                                    onPlayNextIndex: widget.onPlayNextIndex,
                                    onOpenNowPlaying: widget.onOpenNowPlaying,
                                    onCover: _trackCover,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      _WallHeader(
                        subtitle: subtitle,
                        onClose: () => Navigator.of(context).maybePop(),
                        visible: _chromeVisible,
                      ),
                      Positioned(
                        right: Spacing.lg,
                        bottom: Spacing.lg,
                        child: _WallChromeFade(
                          visible: _chromeVisible,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              IconButton.filledTonal(
                                key: const ValueKey<String>(
                                  'poster-wall-locate',
                                ),
                                tooltip: '定位正在播放',
                                onPressed: current >= 0 ? _locateCurrent : null,
                                icon: const Icon(Icons.my_location),
                              ),
                              const SizedBox(width: Spacing.sm),
                              IconButton.filled(
                                key: const ValueKey<String>(
                                  'poster-wall-settings',
                                ),
                                tooltip: '海报墙设置',
                                style: IconButton.styleFrom(
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(
                                      Radii.md,
                                    ),
                                  ),
                                ),
                                onPressed: _openSettings,
                                icon: const Icon(Icons.tune),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Positioned(
                        left: 300,
                        right: widget.windowControls == null
                            ? 0
                            : LampTitleBar.controlsWidth,
                        top: 0,
                        height: LampTitleBar.height,
                        child: GestureDetector(
                          key: const ValueKey<String>(
                            'poster-wall-window-drag',
                          ),
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (_) => unawaited(_startWindowDrag()),
                          onDoubleTap: () => unawaited(_toggleWindowMaximize()),
                          child: const SizedBox.expand(),
                        ),
                      ),
                      if (widget.windowControls != null)
                        Positioned(
                          top: 0,
                          right: 0,
                          child: _WallChromeFade(
                            visible: _chromeVisible,
                            child: WindowButtons(
                              controls: widget.windowControls!,
                              foreground: Colors.white,
                              castShadow: true,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  int dataIndex(NowPlayingData data) => _indexOfTrack(data.track);

  Future<void> _startWindowDrag() async {
    try {
      await widget.windowControls?.startDragging();
    } catch (error) {
      debugPrint('拖动窗口失败：$error');
    }
  }

  Future<void> _toggleWindowMaximize() async {
    try {
      await widget.windowControls?.toggleMaximize();
    } catch (error) {
      debugPrint('切换窗口最大化失败：$error');
    }
  }
}

/// 角上那几簇控件共用的一层：淡出时同时让出点击。
///
/// 不重建、不挪位置：`AnimatedOpacity` 在 0 时不画，`IgnorePointer` 让隐藏后
/// 的那块区域重新落回墙（右键菜单、拖墙都还能用）。
class _WallChromeFade extends StatelessWidget {
  const _WallChromeFade({required this.visible, required this.child});

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: _PosterWallPageState._chromeFade,
        curve: Curves.easeOut,
        child: child,
      ),
    );
  }
}

class _WallHeader extends StatelessWidget {
  const _WallHeader({
    required this.subtitle,
    required this.onClose,
    this.visible = true,
  });

  final String subtitle;
  final VoidCallback onClose;

  /// 静止一会儿后连同标题一起淡出
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Positioned(
      left: Spacing.md,
      top: Spacing.md,
      child: _WallChromeFade(
        visible: visible,
        child: Material(
          key: const ValueKey<String>('poster-wall-header'),
          // 实底，不做半透明：墙上封面的颜色太杂，透过去会读不清。
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(Radii.pill),
          elevation: 3,
          shadowColor: Colors.black45,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, Spacing.md, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                IconButton(
                  key: const ValueKey<String>('poster-wall-close'),
                  tooltip: '关闭海报墙',
                  onPressed: onClose,
                  icon: const Icon(Icons.arrow_back, size: 20),
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  padding: EdgeInsets.zero,
                ),
                const SizedBox(width: Spacing.xxs),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '播放队列',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 放大卡单独一层：铺在全局暗化和暗角之上，保证它是画面里最亮的一张。
class _GrownCardLayer extends StatefulWidget {
  const _GrownCardLayer({
    super.key,
    required this.tile,
    required this.fromRect,
    required this.camera,
    required this.wave,
    required this.waveCamera,
    required this.pitch,
    required this.layoutEpoch,
    required this.growToken,
    required this.radius,
    required this.content,
  });

  final PosterWallTile tile;
  final Rect fromRect;
  final Offset camera;

  /// 大卡也走同一道入场波：按它在屏幕上的位置排延迟。
  final Animation<double> wave;
  final Offset waveCamera;
  final double pitch;
  final int layoutEpoch;

  /// 每次点格子换卡 +1：目标位置没变时也照样播一段「原地长起来」。
  final int growToken;
  final double radius;
  final Widget content;

  @override
  State<_GrownCardLayer> createState() => _GrownCardLayerState();
}

class _GrownCardLayerState extends State<_GrownCardLayer>
    with SingleTickerProviderStateMixin {
  // 放大过程要看得见：原来那条带过冲的曲线 60ms 就到位了，切歌时像「原地变大」。
  static const Curve _grow = Cubic(0.20, 0.72, 0.25, 1);

  late final AnimationController _move;
  late Rect _from;
  late Rect _to;
  late final double _waveDelay;

  Rect get _rect => Rect.lerp(_from, _to, _grow.transform(_move.value)) ?? _to;

  @override
  void initState() {
    super.initState();
    _from = widget.fromRect;
    _to = widget.tile.rect;
    _waveDelay = PosterWallEntrance.delayFor(
      widget.tile.rect,
      widget.waveCamera,
      widget.pitch,
    );
    _move = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 460),
      value: _from == _to ? 1 : 0,
    );
    if (_from != _to) {
      _move.forward();
    }
  }

  @override
  void didUpdateWidget(_GrownCardLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layoutEpoch != widget.layoutEpoch) {
      _move.stop();
      _from = _to = widget.tile.rect;
      _move.value = 1;
    } else if (oldWidget.growToken != widget.growToken) {
      // 点了新的一格：位置可能和上一张重合，也要播一遍长大
      _from = widget.fromRect;
      _to = widget.tile.rect;
      _move.forward(from: 0);
    } else if (oldWidget.tile.rect != widget.tile.rect ||
        oldWidget.fromRect != widget.fromRect) {
      _from = widget.fromRect;
      _to = widget.tile.rect;
      if (_from == _to) {
        _move.stop();
        _move.value = 1;
      } else {
        _move.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // 大卡跟着自己的框长大：框就是这个尺寸本身，第一帧只有小格那么大，
    // 光栅化的量按面积一起涨，开头不会出现「一帧画掉一整张大卡」的尖峰
    // （把尺寸钉在终点、只改缩放矩阵，最先画的恰恰是最大的一张）。
    // 卡里的内容按长大之后的尺寸排一次版，过程中只按比例缩放摆放，
    // 文字不逐帧重新折行、封面也不换解码档。
    final Size target = _to.size;
    return AnimatedBuilder(
      animation: _move,
      builder: (BuildContext context, Widget? child) {
        final Rect rect = _rect;
        // 原位换卡（新槽位和上一张重合）时没有矩形可插值，用一点缩放交代
        // 「换成了这张」；正常长大时矩形本身已经在变，不再叠缩放。
        final double pop = _from == _to
            ? 0.94 + 0.06 * _grow.transform(_move.value)
            : 1;
        return Positioned(
          left: rect.left - widget.camera.dx,
          top: rect.top - widget.camera.dy,
          width: rect.width,
          height: rect.height,
          child: pop == 1 ? child! : Transform.scale(scale: pop, child: child),
        );
      },
      // 一帧只换一个矩形；卡本体是同一个元素，外面套自己的重绘边界。
      child: RepaintBoundary(
        key: const ValueKey<String>('poster-grown-box'),
        child: AnimatedBuilder(
          animation: widget.wave,
          builder: (BuildContext context, Widget? child) {
            final double p = PosterWallEntrance.progress(
              widget.wave.value * PosterWallEntrance.total - _waveDelay,
            );
            if (p >= 1) {
              return child!;
            }
            if (p <= 0) {
              return const SizedBox.shrink();
            }
            return Opacity(
              opacity: p.clamp(0.0, 1.0),
              child: Transform.translate(
                offset: Offset(
                  0,
                  -PosterWallEntrance.riseDistance * (1 - p.clamp(0.0, 1.0)),
                ),
                child: Transform.scale(
                  scale:
                      PosterWallEntrance.fromScale +
                      (1 - PosterWallEntrance.fromScale) * p,
                  child: child,
                ),
              ),
            );
          },
          child: Transform.scale(
            scale: 1.03,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(widget.radius),
                boxShadow: const <BoxShadow>[
                  BoxShadow(
                    color: Color(0xB3000000),
                    blurRadius: 32,
                    offset: Offset(0, 14),
                  ),
                ],
              ),
              // 边必须画在封面之上：DecoratedBox 的 border 会被铺满的 child 盖掉。
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(widget.radius),
                border: Border.all(color: scheme.primary, width: 2),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(widget.radius),
                child: FittedBox(
                  fit: BoxFit.fill,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: target.width,
                    height: target.height,
                    child: widget.content,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WallTile extends StatefulWidget {
  const _WallTile({
    super.key,
    required this.tile,
    required this.wave,
    required this.waveCamera,
    required this.pitch,
    required this.track,
    required this.songIndex,
    required this.current,
    required this.layoutEpoch,
    required this.tint,
    required this.lightsOut,
    required this.showIndex,
    required this.radius,
    required this.onTap,
    this.minimal = false,
    this.focused = false,
    this.onCover,
  });

  final PosterWallTile tile;

  /// 入场波进度 0–1；[waveCamera] 是起波时的镜头，延迟按那一刻的屏幕位置算。
  final Animation<double> wave;
  final Offset waveCamera;
  final double pitch;
  final Track track;
  final int songIndex;
  final bool current;

  /// 缩放 / 改窗口尺寸时加一：所有格子直接落到新位置，不各自补动画。
  final int layoutEpoch;
  final double tint;
  final bool lightsOut;
  final bool showIndex;

  /// 最远视角：只留封面，不画标题、歌手和序号。
  final bool minimal;
  final bool focused;
  final double radius;
  final VoidCallback onTap;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  State<_WallTile> createState() => _WallTileState();
}

class _WallTileState extends State<_WallTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _move;
  late Rect _from;
  late Rect _to;
  late final double _waveDelay;

  /// 重排的回弹曲线：只过冲一点点，格子不会互相压住。
  static const Curve _reflow = Cubic(0.16, 1.15, 0.30, 1);

  Rect get _rect =>
      Rect.lerp(_from, _to, _reflow.transform(_move.value)) ?? _to;

  @override
  void initState() {
    super.initState();
    _from = widget.tile.rect;
    _to = widget.tile.rect;
    _waveDelay = PosterWallEntrance.delayFor(
      widget.tile.rect,
      widget.waveCamera,
      widget.pitch,
    );
    _move = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 460),
      value: 1,
    );
  }

  @override
  void didUpdateWidget(_WallTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layoutEpoch != widget.layoutEpoch) {
      _move.stop();
      _move.value = 1;
      _from = _to = widget.tile.rect;
    } else if (oldWidget.tile.rect != widget.tile.rect) {
      _from = _rect;
      _to = widget.tile.rect;
      _move.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 内容按重排终点（[_to]）排一次版，重排过程中只按比例缩放摆放：
    // 每帧按新尺寸重新排字会把 11 格的文字都重排一遍，换歌那一帧的
    // 构建时间就是从这儿来的（`FittedBox` 只换摆放矩阵，不再量一次）。
    final Size target = _to.size;
    final Widget content = AnimatedBuilder(
      animation: widget.wave,
      // 封面只构建一次，入场每帧只重建外面这层透明 / 位移 / 缩放。
      child: _SmallPoster(
        track: widget.track,
        index: widget.songIndex,
        current: widget.current,
        width: target.width,
        height: target.height,
        radius: widget.radius,
        tint: widget.tint,
        showIndex: widget.showIndex,
        minimal: widget.minimal,
        focused: widget.focused,
        // 墙上的小格一律按「最大那档格子」解一次封面：换视图 / 重排时
        // 格子大小会在 2×2 和 3×3 之间跳，跟着尺寸取档等于每次都重解一张。
        coverSide: widget.pitch * 3,
        onCover: widget.onCover,
      ),
      builder: (BuildContext context, Widget? child) {
        final double p = PosterWallEntrance.progress(
          widget.wave.value * PosterWallEntrance.total - _waveDelay,
        );
        if (p >= 1) {
          return child!;
        }
        if (p <= 0) {
          return const SizedBox.shrink();
        }
        return Opacity(
          opacity: p.clamp(0.0, 1.0),
          child: Transform.translate(
            offset: Offset(
              0,
              -PosterWallEntrance.riseDistance * (1 - p.clamp(0.0, 1.0)),
            ),
            child: Transform.scale(
              scale:
                  PosterWallEntrance.fromScale +
                  (1 - PosterWallEntrance.fromScale) * p,
              child: child,
            ),
          ),
        );
      },
    );
    // 关灯直接把封面本身压暗：叠半透明黑时，圆角/边缘的抗锯齿会把下面的
    // 亮封面混出来，看着就是一圈漏光。
    final Widget tinted = widget.lightsOut
        ? ColorFiltered(
            colorFilter: const ColorFilter.matrix(<double>[
              0.18, 0, 0, 0, 0, //
              0, 0.18, 0, 0, 0, //
              0, 0, 0.18, 0, 0, //
              0, 0, 0, 1, 0, //
            ]),
            child: content,
          )
        : content;
    final Widget body = Semantics(
      label: _tileLabel(widget.track, widget.songIndex, widget.current),
      button: true,
      onTap: widget.onTap,
      // 每格一个重绘边界：重排时十一格的框都在变，没有边界的话整面墙
      // （一整屏大小）每帧都要重画一遍。
      child: RepaintBoundary(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: FittedBox(
            fit: BoxFit.fill,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: target.width,
              height: target.height,
              child: tinted,
            ),
          ),
        ),
      ),
    );
    // 重排每帧只换一个矩形，不 setState：格子元素和它整棵子树都不重建，
    // 十一格的重排从「十一棵子树重搭」变成「十一次摆放」。
    return AnimatedBuilder(
      animation: _move,
      builder: (BuildContext context, Widget? child) {
        final Rect rect = _rect;
        return Positioned(
          left: rect.left,
          top: rect.top,
          width: rect.width,
          height: rect.height,
          child: child!,
        );
      },
      child: body,
    );
  }

  static String _tileLabel(Track track, int index, bool current) {
    final StringBuffer out = StringBuffer('第 ${index + 1} 首，${track.title}');
    final String artist = trackArtist(track);
    if (artist.isNotEmpty) {
      out.write('，$artist');
    }
    if (current) {
      out.write('，正在播放');
    }
    return out.toString();
  }
}

class _SmallPoster extends StatelessWidget {
  const _SmallPoster({
    required this.track,
    required this.index,
    required this.current,
    required this.width,
    required this.height,
    required this.radius,
    required this.tint,
    required this.showIndex,
    this.minimal = false,
    this.focused = false,
    this.coverSide,
    this.onCover,
  });

  final Track track;
  final int index;
  final bool current;
  final double width;
  final double height;
  final double radius;
  final double tint;
  final bool showIndex;
  final bool minimal;

  /// 键盘光标停在这格上：比正在播放那圈错开一档。
  final bool focused;

  /// 封面按这个逻辑边长取解码档；为空时按实际显示的边长（大卡用）。
  final double? coverSide;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool compact = math.min(width, height) < 96;
    // 最远视角只留封面：标题、歌手在缩略图上本来也读不清。
    final bool showText = !minimal && !compact && width > 120 && height > 86;
    final String artist = trackArtist(track);
    final double titleSize = (width * 0.085).clamp(11.0, 20.0);

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _CoverFill(
          path: track.coverPath,
          label: track.title,
          decodeSide: coverSide,
          onProvider: onCover,
        ),
        if (tint > 0) ColoredBox(color: scheme.surface.withValues(alpha: tint)),
        if (showText)
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[Colors.transparent, Color(0xE6000000)],
                stops: <double>[0.48, 1],
              ),
            ),
          ),
        if (showText)
          Positioned(
            left: Spacing.sm,
            right: Spacing.sm,
            bottom: Spacing.xs,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  track.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: titleSize,
                    height: 1.15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (artist.isNotEmpty)
                  Text(
                    artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.72),
                      fontSize: (titleSize * 0.62).clamp(9.0, 12.0),
                      height: 1.3,
                    ),
                  ),
              ],
            ),
          ),
        if (showIndex && !compact)
          Positioned(
            left: Spacing.xs,
            top: Spacing.xs,
            child: Container(
              key: const ValueKey<String>('poster-index'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: current
                    ? scheme.primary
                    : Colors.black.withValues(alpha: 0.62),
                borderRadius: BorderRadius.circular(Radii.sm),
              ),
              child: Text(
                '${index + 1}'.padLeft(2, '0'),
                style: TextStyle(
                  color: current ? scheme.onPrimary : Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        // 正在播放的小格：主色框更粗，选中大卡细一档。
        if (current)
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(radius),
                border: Border.all(color: scheme.primary, width: 3),
              ),
            ),
          )
        // 键盘光标：比悬停明显，但让开正在播放那圈粗框。
        else if (focused)
          IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey<String>('poster-tile-focus-ring'),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(radius),
                border: Border.all(color: scheme.primary, width: 2.5),
              ),
            ),
          ),
      ],
    );
  }
}

class _CoverFill extends StatelessWidget {
  const _CoverFill({
    required this.path,
    required this.label,
    this.onProvider,
    this.decodeSide,
    this.animateOnChange = false,
  });

  final String? path;
  final String label;

  /// 固定按这个逻辑边长取解码档（墙上的小格用）；为空时按实际显示边长。
  final double? decodeSide;

  /// 这张图实际用的解码档；墙在卸载时按它精确回收。
  final ValueChanged<ImageProvider<Object>>? onProvider;

  /// 换歌时旧封面先留着，等新图解码好再淡入（只有大卡用）。
  final bool animateOnChange;

  /// 「没有封面 / 还没解出来」时垫在底下的色块：按标题算一个色相。
  ///
  /// 关键作用是拖动时新进入视口的格子先看到同色调的一块，再接真封面；
  /// 否则会先闪一帧默认的深色音符底，整面墙都在「加载」。
  Widget _placeholder(BuildContext context, double side) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final int seed = label.hashCode;
    final HSLColor base = HSLColor.fromAHSL(
      1,
      (seed.abs() % 360).toDouble(),
      0.42,
      0.32,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[base.toColor(), base.withLightness(0.16).toColor()],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.music_note,
          size: (side * 0.28).clamp(16.0, 52.0),
          color: scheme.onPrimary.withValues(alpha: 0.42),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String? cover = path;
    if (cover == null || cover.isEmpty) {
      return _placeholder(context, 96);
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 按实际显示边长取解码档：小格不再统一抬到 160，省掉三成位图。
        final double side = math.max(
          decodeSide ??
              math.max(
                math.max(constraints.maxWidth, constraints.maxHeight),
                32,
              ),
          32,
        );
        // 这一档要是已经解好了（邻居预取命中），就直接换图、不做淡入：
        // 换歌那会儿大卡正在放大，再叠 340ms 的两层交叉淡化只是白烧合成。
        final bool fade =
            animateOnChange &&
            !imageAlreadyCached(
              _coverProviderFor(
                cover,
                side,
                MediaQuery.devicePixelRatioOf(context),
              ),
            );
        return FittedBox(
          fit: BoxFit.cover,
          clipBehavior: Clip.hardEdge,
          child: AlbumCover(
            path: cover,
            size: side,
            radius: 0,
            evictOnDispose: false,
            animateOnChange: fade,
            onProvider: onProvider,
            fallback: _placeholder(context, side),
            fadeInOnLoad: !animateOnChange,
          ),
        );
      },
    );
  }
}

/// 与 [AlbumCover] 内部算出来的那份 provider 逐字段一致，预取才能命中同一份缓存。
ImageProvider<Object> _coverProviderFor(String path, double side, double dpr) =>
    ResizeImage.resizeIfNeeded(
      coverDecodeWidth(side, dpr),
      null,
      FileImage(File(path)),
    );

class _GrownPosterCard extends StatelessWidget {
  const _GrownPosterCard({
    required this.data,
    required this.track,
    required this.index,
    required this.total,
    required this.isCurrent,
    required this.lyricsOf,
    required this.onTogglePlay,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onPlayIndex,
    this.onPlayNextIndex,
    required this.onOpenNowPlaying,
    this.lyricFontFamily,
    this.showTranslation = true,
    this.lyricsActive = true,
    this.onCover,
  });

  final ValueListenable<NowPlayingData> data;
  final Track track;
  final int index;
  final int total;
  final bool isCurrent;
  final lyrics_api.TrackLyrics? Function()? lyricsOf;
  final String? lyricFontFamily;
  final bool showTranslation;

  /// 放大卡还在视口里：不在就停掉逐字 ticker。
  final bool lyricsActive;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final ValueChanged<int> onPlayIndex;
  final ValueChanged<int>? onPlayNextIndex;
  final VoidCallback onOpenNowPlaying;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    // 进度每 250ms 推一次：整张卡都跟着重建的话，光这一下在 debug 里就要
    // 十几毫秒，播放中每秒掉四帧。换歌才变的部分（封面 / 标题 / 按钮）留在
    // 外面，「跟着进度走」的几块各自挂监听（见 [_CurrentCard]）。
    if (!isCurrent) {
      return _QueueCard(
        track: track,
        index: index,
        total: total,
        onCover: onCover,
        onPlay: () => onPlayIndex(index),
        onPlayNext: onPlayNextIndex == null
            ? null
            : () => onPlayNextIndex!(index),
      );
    }
    return _CurrentCard(
      data: data,
      track: track,
      index: index,
      onCover: onCover,
      lyricsOf: lyricsOf,
      lyricFontFamily: lyricFontFamily,
      showTranslation: showTranslation,
      lyricsActive: lyricsActive,
      onTogglePlay: onTogglePlay,
      onPrevious: onPrevious,
      onNext: onNext,
      onSeek: onSeek,
      onOpenNowPlaying: onOpenNowPlaying,
    );
  }
}

/// 大卡里的滚动歌词：一条固定行高的轨道，当前行停在视口中间，上下几行跟着
/// 走位、按距离缩放。
///
/// 没有复用 `LyricsView`：那边带弹簧滚动、模糊、译文、边界渐隐，是按整页
/// 播放详情设计的；塞进 300–460 的卡片里既贵也排不开。这里只要「换行时滑
/// 一下」，所以用一条 `AnimationController` 把连续行号从旧值推到新值，同一
/// 个滚动量决定位置和字号，行与行之间不会跳。边界不做渐隐，滚出槽口直接裁掉。
class _WallLyrics extends StatefulWidget {
  const _WallLyrics({
    required this.lines,
    required this.positionMs,
    required this.playing,
    required this.rows,
    required this.fontSize,
    this.fontFamily,
    this.showTranslation = true,
    this.active = true,
  });

  final List<lyrics_api.LyricLine> lines;
  final int positionMs;
  final bool playing;

  /// 一屏排几句：小卡只排「本句 + 下一句」，正常卡排四句
  final int rows;
  final double fontSize;

  /// 设置里的「歌词字体」；为空时跟随界面字体
  final String? fontFamily;

  /// 设置里的「显示歌词翻译」；关掉时排版也不给译文留高度。
  final bool showTranslation;

  /// 放大卡还在视口里：false 时把逐字 ticker 停掉（30 帧的活不白烧）。
  final bool active;

  @override
  State<_WallLyrics> createState() => _WallLyricsState();
}

class _WallLyricsState extends State<_WallLyrics>
    with TickerProviderStateMixin {
  static const Duration _roll = Duration(milliseconds: 280);

  static const int _fillIntervalMs = 33;

  static const double _bodyLineHeight = 1.18;
  static const double _contextScale = 0.72;
  static const double _lineGapEm = 0.42;
  static const double _translationLineHeight = 1.25;
  static const double _translationScale = 0.68;

  /// 当前行的中心落在歌词槽的 46% 高处
  static const double _anchor = 0.46;

  /// 字号下限：再矮的槽也不缩到看不清
  static const double _minSize = 14;

  late final AnimationController _rollAnim;
  late final Ticker _fillTicker;

  /// 逐字填色读的「现在唱到哪」，由 ticker 在 30 帧上推着走，不再等 250ms 的进度
  final ValueNotifier<double> _fillMs = ValueNotifier<double>(0);
  Duration _fillElapsed = Duration.zero;
  Duration _fillAnchorElapsed = Duration.zero;
  int _fillAnchorMs = 0;
  int _fillReportedMs = 0;

  /// 正在画的连续行号；行与行之间的 0.7 就是「滚到一半」
  double _scroll = 0;
  double _from = 0;
  double _to = 0;
  int _active = 0;

  /// 去掉空行后的时间轴：LRC 里常有用空文本占位的间奏，留着就成一排空洞
  List<lyrics_api.LyricLine> _lines = const <lyrics_api.LyricLine>[];

  /// 整首里有没有译文（罗马音也算）
  bool _hasTranslation = false;

  @override
  void initState() {
    super.initState();
    _rollAnim = AnimationController(vsync: this, duration: _roll);
    _fillTicker = createTicker(_onFillTick);
    _lines = _filter(widget.lines);
    _hasTranslation = widget.showTranslation && _anyTranslation(_lines);
    _active = _indexAt(widget.positionMs);
    _scroll = _from = _to = _active.toDouble();
    _syncFill();
  }

  @override
  void dispose() {
    _fillTicker.dispose();
    _rollAnim.dispose();
    _fillMs.dispose();
    super.dispose();
  }

  List<lyrics_api.LyricLine> _filter(List<lyrics_api.LyricLine> lines) =>
      <lyrics_api.LyricLine>[
        for (final lyrics_api.LyricLine line in lines)
          if (line.text.trim().isNotEmpty) line,
      ];

  static bool _anyTranslation(List<lyrics_api.LyricLine> lines) {
    for (final lyrics_api.LyricLine line in lines) {
      if (_translationOf(line).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// 同一时间戳的译文 / 罗马音用 `\n` 拼在一起；卡片里只放第一段（和桌面歌词
  /// 一样：罗马音排在前就先看罗马音，跟文件本身的组织顺序一致）
  static String _translationOf(lyrics_api.LyricLine line) {
    for (final String part in line.translation.split('\n')) {
      final String trimmed = part.trim();
      if (trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return '';
  }

  /// 当前唱到第几行；还没到第一行时停在第一行
  int _indexAt(int ms) {
    final List<lyrics_api.LyricLine> lines = _lines;
    if (lines.isEmpty) {
      return 0;
    }
    int found = 0;
    for (int i = 0; i < lines.length; i++) {
      if (lines[i].timeMs > ms) {
        break;
      }
      found = i;
    }
    return found;
  }

  /// 把逐字填色的时间轴对齐到刚收到的进度，然后按播放状态起停 ticker
  void _syncFill() {
    _fillAnchorMs = widget.positionMs;
    _fillAnchorElapsed = _fillElapsed;
    _fillReportedMs = widget.positionMs;
    _fillMs.value = widget.positionMs.toDouble();
    if (widget.playing && widget.active) {
      if (!_fillTicker.isTicking) {
        _fillTicker.start();
      }
    } else if (_fillTicker.isTicking) {
      _fillTicker.stop();
    }
  }

  void _onFillTick(Duration elapsed) {
    _fillElapsed = elapsed;
    final double next =
        _fillAnchorMs +
        (elapsed - _fillAnchorElapsed).inMilliseconds.toDouble();
    if (next - _fillReportedMs < _fillIntervalMs) {
      return;
    }
    _fillReportedMs = next.toInt();
    _fillMs.value = next;
  }

  @override
  void didUpdateWidget(_WallLyrics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positionMs != widget.positionMs ||
        oldWidget.playing != widget.playing ||
        oldWidget.active != widget.active) {
      _syncFill();
    }
    // 换歌是整份时间轴换掉：换一套行、直接落位，别从上一首的行号滑过来
    if (!identical(oldWidget.lines, widget.lines) ||
        oldWidget.showTranslation != widget.showTranslation) {
      _rollAnim.stop();
      _lines = _filter(widget.lines);
      _hasTranslation = widget.showTranslation && _anyTranslation(_lines);
      _active = _indexAt(widget.positionMs);
      _scroll = _from = _to = _active.toDouble();
      return;
    }
    final int next = _indexAt(widget.positionMs);
    if (next == _active) {
      return;
    }
    _active = next;
    // 拖进度条跳得远就免了这段动画，不然要滚一屏
    final double gap = (next.toDouble() - _scroll).abs();
    _from = _scroll;
    _to = next.toDouble();
    if (gap > 4) {
      _rollAnim.stop();
      _scroll = _to;
    } else {
      _rollAnim.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double h = constraints.maxHeight;
        final int rows = widget.rows.clamp(1, 8);
        final double perBody =
            _bodyLineHeight * (1 + (rows - 1) * _contextScale) +
            _lineGapEm * rows +
            (_hasTranslation
                ? _translationLineHeight * _translationScale + 0.25
                : 0);
        final double base = math
            .min(
              widget.fontSize,
              math.max(_minSize, (h / perBody * 2).floorToDouble() / 2),
            )
            .clamp(math.min(_minSize, widget.fontSize), widget.fontSize);
        return ClipRect(
          child: AnimatedBuilder(
            animation: _rollAnim,
            builder: (BuildContext context, Widget? child) {
              _scroll =
                  _from +
                  (_to - _from) *
                      Curves.easeOutCubic.transform(_rollAnim.value);
              return _paint(h, base);
            },
          ),
        );
      },
    );
  }

  static final RegExp _cjk = RegExp(
    r'[\u3400-\u4dbf\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]',
  );

  /// 离当前行 [d] 行时的不透明度：当前 1，前后 0.62，再远 0.22 直至没有
  static double _lineAlpha(double d) {
    if (d <= 1) {
      return 1 - 0.38 * d;
    }
    if (d <= 2) {
      return 0.62 - 0.4 * (d - 1);
    }
    if (d <= 3) {
      return 0.22 * (3 - d);
    }
    return 0;
  }

  /// 槽口两端的渐隐（顶上 0–16%、底下 80–100%）：行在滚出框之前先淡掉，
  /// 不会到边上被切出半句
  static double _edgeFade(double center, double height) {
    if (height <= 0) {
      return 1;
    }
    final double y = center / height;
    if (y < 0.16) {
      return (y / 0.16).clamp(0.0, 1.0);
    }
    if (y > 0.8) {
      return ((1 - y) / 0.2).clamp(0.0, 1.0);
    }
    return 1;
  }

  TextStyle _style(double fontSize, FontWeight weight, Color color) =>
      TextStyle(
        color: color,
        fontSize: fontSize,
        height: _bodyLineHeight,
        fontWeight: weight,
        fontFamily: widget.fontFamily,
      );

  Widget _paint(double h, double base) {
    final List<lyrics_api.LyricLine> lines = _lines;
    final double bodyH = base * _bodyLineHeight;
    final double transH = base * _translationScale * _translationLineHeight;
    final double gap = base * _lineGapEm;
    // 原文到译文的间距按字号走（写死 4px 在 15 号字下显得比行距还宽，
    // 译文看着离上一句远、离下一句近）
    final double transGap = base * 0.12;
    final double anchorY = h * (widget.rows <= 2 ? 0.34 : _anchor);
    // 窗口按 rows 定：小卡上方不留（只排本句和下一句），四句的卡上方留一句
    final bool wide = widget.rows >= 4;
    final int first = (_scroll - (wide ? 1 : 0)).floor();
    final int last = (_scroll + (wide ? 2 : 1)).ceil();
    // 每行的顶边 / 高度都跟着「离当前行多远」连续变：滚动途中高度也在变，
    // 所以先把这一窗行排出来再定整体偏移，字才不会在换行时抖一下
    final List<double> tops = <double>[];
    final List<double> heights = <double>[];
    final List<double> reveal = <double>[];
    final List<double> scaleOf = <double>[];
    double y = 0;
    for (int i = first; i <= last; i++) {
      final double distance = (i - _scroll).abs();
      final double scale = distance <= 1
          ? 1 - (1 - _contextScale) * distance
          : _contextScale;
      final bool inside = i >= 0 && i < lines.length;
      final double transReveal = inside && _hasTranslation
          ? (1 - distance).clamp(0.0, 1.0)
          : 0;
      // 译文块的高度也要算进这一行：不然下一行会压到译文上，
      // 视觉上就成了「译文离下面那句更近」
      final double content = inside
          ? bodyH * scale +
                (transReveal > 0 ? transReveal * (transGap + transH) : 0)
          : 0;
      tops.add(y);
      heights.add(content);
      reveal.add(transReveal);
      scaleOf.add(scale);
      y += content + gap;
    }

    // 当前行在哪儿：前后两行中心按滚动的小数部分插值，再把这个点放到锚高处
    final double pos = _scroll.clamp(
      0.0,
      math.max(0.0, lines.length - 1).toDouble(),
    );
    final int k0 = math.min(pos.floor(), last) - first;
    final int k1 = math.min(k0 + 1, last - first);
    final double c0 = tops[k0] + heights[k0] / 2;
    final double c1 = tops[k1] + heights[k1] / 2;
    final double anchorCenter = c0 + (c1 - c0) * (pos - pos.floor());
    final double offset = anchorY - anchorCenter;

    final List<Widget> rows = <Widget>[];
    for (int k = 0; k <= last - first; k++) {
      final int i = first + k;
      if (i < 0 || i >= lines.length) {
        continue;
      }
      final lyrics_api.LyricLine line = lines[i];
      final bool active = i == _active;
      final double size = base * scaleOf[k];
      final Widget main = active
          ? _WallKaraoke(
              text: line.text.trim(),
              words: line.words,
              lineEndMs: karaokeLineEndMs(line),
              position: _fillMs,
              sung: _style(size, FontWeight.w700, Colors.white),
              unsung: _style(
                size,
                FontWeight.w700,
                Colors.white.withValues(alpha: 0.55),
              ),
            )
          : Text(
              line.text.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _style(size, FontWeight.w600, Colors.white),
            );
      final String trans = _hasTranslation ? _translationOf(line) : '';
      final bool cjk = _cjk.hasMatch(trans);
      final double distance = (i - _scroll).abs();
      final double alpha =
          _lineAlpha(distance) *
          _edgeFade(offset + tops[k] + heights[k] / 2, h);
      if (alpha <= 0.02) {
        continue;
      }
      rows.add(
        Positioned(
          top: offset + tops[k],
          left: 0,
          right: 0,
          height: heights[k] + gap,
          child: Opacity(
            opacity: alpha,
            child: _FilmBlur(
              distance: distance,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: bodyH * scaleOf[k],
                    child: Align(alignment: Alignment.centerLeft, child: main),
                  ),
                  if (trans.isNotEmpty && reveal[k] > 0.02)
                    Positioned(
                      top: bodyH * scaleOf[k] + transGap,
                      left: 0,
                      right: 0,
                      child: Opacity(
                        // 淡得比高度收得快一点：下一行顶上来时译文已经淡没了
                        opacity: reveal[k] * reveal[k],
                        child: Text(
                          trans,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.66),
                            fontSize:
                                base * _translationScale * (cjk ? 1.0 : 0.94),
                            height: _translationLineHeight,
                            fontWeight: FontWeight.w500,
                            fontFamily: widget.fontFamily,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Stack(children: rows);
  }
}

/// 当前行的逐字填色：底下画一遍暗字，上面再画一遍亮字，亮字只露「已经唱到」
/// 的那一段。
///
/// 跟播放详情页 `_KaraokeText` 一个思路，但只处理单行（卡片里歌词不折行）：
/// 逐字矩形直接从同一份排版里量，宽窄用比例切，字形不会被重排。
class _WallKaraoke extends StatefulWidget {
  const _WallKaraoke({
    required this.text,
    required this.words,
    required this.lineEndMs,
    required this.position,
    required this.sung,
    required this.unsung,
  });

  final String text;
  final List<lyrics_api.LyricWord> words;
  final int lineEndMs;

  /// 毫秒，由上层 30 帧推着走
  final ValueListenable<double> position;
  final TextStyle sung;
  final TextStyle unsung;

  @override
  State<_WallKaraoke> createState() => _WallKaraokeState();
}

class _WallKaraokeState extends State<_WallKaraoke> {
  TextPainter? _base;
  TextPainter? _sung;
  List<Rect> _rects = const <Rect>[];
  List<int> _times = const <int>[];

  double _width = -1;
  String? _text;
  TextStyle? _sungStyle;
  TextStyle? _unsungStyle;

  @override
  void didUpdateWidget(_WallKaraoke oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.sung != widget.sung) {
      _width = -1;
    }
  }

  @override
  void dispose() {
    _base?.dispose();
    _sung?.dispose();
    super.dispose();
  }

  /// 排版并量出每个字的矩形；只在文本 / 样式 / 宽度变了才重排。
  ///
  /// 样式必须先把 `DefaultTextStyle` 合进来：自绘的 `TextPainter` 不走文字的
  /// 继承链，没合的话界面字体 / 歌词字体在这里全丢掉，当前行会掉回默认字体。
  void _layout(double width, TextStyle sung, TextStyle unsung) {
    if (_width == width &&
        _base != null &&
        _text == widget.text &&
        _sungStyle == sung &&
        _unsungStyle == unsung) {
      return;
    }
    _width = width;
    _text = widget.text;
    _sungStyle = sung;
    _unsungStyle = unsung;
    _base?.dispose();
    _sung?.dispose();
    final TextPainter base = _painter(unsung, width);
    _base = base;
    _sung = _painter(sung, width);
    final List<Rect> rects = <Rect>[];
    int cursor = 0;
    for (final lyrics_api.LyricWord word in widget.words) {
      final String text = word.text;
      if (text.isEmpty) {
        rects.add(Rect.zero);
        continue;
      }
      final int start = widget.text.indexOf(text, cursor);
      if (start < 0) {
        rects.add(Rect.zero);
        continue;
      }
      final int end = start + text.length;
      final List<TextBox> boxes = base.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      );
      rects.add(boxes.isEmpty ? Rect.zero : boxes.first.toRect());
      cursor = end;
    }
    _rects = rects;
    _times = <int>[
      for (final lyrics_api.LyricWord word in widget.words) word.timeMs.toInt(),
    ];
  }

  TextPainter _painter(TextStyle style, double width) => TextPainter(
    text: TextSpan(text: widget.text, style: style),
    textDirection: TextDirection.ltr,
    maxLines: 1,
    ellipsis: '…',
  )..layout(maxWidth: width);

  @override
  Widget build(BuildContext context) {
    // 界面字体在 DefaultTextStyle 上，自绘这边得自己合一次
    final TextStyle inherited = DefaultTextStyle.of(context).style;
    final TextStyle sungStyle = inherited.merge(widget.sung);
    final TextStyle unsungStyle = inherited.merge(widget.unsung);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        _layout(constraints.maxWidth, sungStyle, unsungStyle);
        final TextPainter sung = _sung!;
        return Semantics(
          label: widget.text,
          child: ValueListenableBuilder<double>(
            valueListenable: widget.position,
            builder: (BuildContext context, double ms, Widget? child) =>
                SizedBox(
                  width: sung.width,
                  height: sung.height,
                  child: CustomPaint(
                    painter: _WallKaraokePainter(
                      base: _base!,
                      sung: sung,
                      rects: _rects,
                      times: _times,
                      lineEndMs: widget.lineEndMs,
                      positionMs: ms,
                    ),
                  ),
                ),
          ),
        );
      },
    );
  }
}

class _WallKaraokePainter extends CustomPainter {
  const _WallKaraokePainter({
    required this.base,
    required this.sung,
    required this.rects,
    required this.times,
    required this.lineEndMs,
    required this.positionMs,
  });

  final TextPainter base;
  final TextPainter sung;
  final List<Rect> rects;
  final List<int> times;
  final int lineEndMs;
  final double positionMs;

  @override
  void paint(Canvas canvas, Size size) {
    base.paint(canvas, Offset.zero);
    final Path path = Path();
    bool any = false;
    for (int i = 0; i < rects.length && i < times.length; i++) {
      final Rect rect = rects[i];
      if (rect.isEmpty) {
        continue;
      }
      final int begin = times[i];
      final int end = i + 1 < times.length ? times[i + 1] : lineEndMs;
      final double ratio = end <= begin
          ? 1.0
          : ((positionMs - begin) / (end - begin)).clamp(0.0, 1.0);
      if (ratio <= 0) {
        break;
      }
      if (ratio >= 1) {
        path.addRect(rect);
        any = true;
        continue;
      }
      // 正在唱的这个字：按比例切一刀，填色是真的从左边长出来，不是整字跳
      path.addRect(
        Rect.fromLTWH(rect.left, rect.top, rect.width * ratio, rect.height),
      );
      any = true;
      break;
    }
    if (!any) {
      return;
    }
    canvas.save();
    canvas.clipPath(path);
    sung.paint(canvas, Offset.zero);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_WallKaraokePainter oldDelegate) =>
      oldDelegate.positionMs != positionMs ||
      oldDelegate.base != base ||
      oldDelegate.sung != sung ||
      oldDelegate.rects != rects;
}

class _CurrentCard extends StatelessWidget {
  const _CurrentCard({
    required this.data,
    required this.track,
    required this.index,
    this.onCover,
    required this.lyricsOf,
    this.lyricFontFamily,
    this.showTranslation = true,
    this.lyricsActive = true,
    required this.onTogglePlay,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onOpenNowPlaying,
  });

  final ValueListenable<NowPlayingData> data;
  final Track track;

  /// 这首在队列里的下标（标签上的序号就是它 +1）
  final int index;
  final ValueChanged<ImageProvider<Object>>? onCover;
  final lyrics_api.TrackLyrics? Function()? lyricsOf;
  final String? lyricFontFamily;
  final bool showTranslation;
  final bool lyricsActive;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final VoidCallback onOpenNowPlaying;

  /// 只把「读进度」的那一小块挂上监听，别让整张卡每 250ms 重建一遍
  Widget _live(Widget Function(NowPlayingData now) builder) =>
      ValueListenableBuilder<NowPlayingData>(
        valueListenable: data,
        builder: (BuildContext context, NowPlayingData now, Widget? child) =>
            builder(now),
      );

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String artist = trackArtist(track);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 按卡片自己的尺寸排，不按窗口高度：视角拉到 0.5× 时卡片只有
        // 300 上下，窗口再高也不能按大卡的字号硬塞。
        final double card = math.min(
          constraints.maxWidth,
          constraints.maxHeight,
        );
        final bool veryCompact = card < 340;
        final bool compact = card < 460;
        final double padding = _cardPadding(card);
        final double titleSize = veryCompact
            ? 18
            : compact
            ? 22
            : 30;
        final double lyricSize = veryCompact
            ? 15
            : compact
            ? 18
            : 22;
        // 小卡只排两句（本句 + 下一句），正常卡排四句
        final int lyricRows = veryCompact ? 2 : 4;
        final double controls = veryCompact
            ? 40
            : compact
            ? 48
            : 56;
        // 歌词槽常驻：空的时候排成空盒子，不让行数随进度变来变去（每 250ms
        // 抖一次版比不显示更难受）。卡小也不收——小卡里这块空地本来就是空着

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _CoverFill(
              path: track.coverPath,
              label: track.title,
              animateOnChange: true,
              onProvider: onCover,
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[
                    Color(0x26000000),
                    Color(0x99000000),
                    Color(0xF2000000),
                  ],
                  stops: <double>[0, 0.52, 1],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(padding),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    // 顶端对齐：标签的上边距要跟左边距一样（居中对齐时它会
                    // 因为右边那颗 40 的图标按钮往下让出十来像素）
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      _live(
                        (NowPlayingData now) => _CardBadge(
                          key: const ValueKey<String>('poster-current-badge'),
                          text: index >= 0 ? '正在播放 · ${index + 1}' : '正在播放',
                          background: theme.colorScheme.primaryContainer,
                          foreground: theme.colorScheme.onPrimaryContainer,
                          leading: PlayingBars(
                            size: 12,
                            color: theme.colorScheme.onPrimaryContainer,
                            active: now.isPlaying,
                          ),
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        key: const ValueKey<String>('poster-open-player'),
                        tooltip: '打开播放页',
                        onPressed: onOpenNowPlaying,
                        icon: Icon(
                          Icons.open_in_full,
                          size: veryCompact ? 16 : 20,
                        ),
                        color: Colors.white,
                        constraints: BoxConstraints.tightFor(
                          width: veryCompact ? 32 : 40,
                          height: veryCompact ? 32 : 40,
                        ),
                        padding: EdgeInsets.zero,
                      ),
                    ],
                  ),
                  // 歌曲信息贴着「正在播放」标签往下排，把高度让给歌词
                  SizedBox(height: Spacing.xxs),
                  Text(
                    track.title,
                    maxLines: veryCompact ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: titleSize,
                      height: 1.12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  if (artist.isNotEmpty) ...<Widget>[
                    SizedBox(height: veryCompact ? 2 : Spacing.xxs),
                    Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.72),
                        fontSize: veryCompact ? 10 : (compact ? 12 : 14),
                      ),
                    ),
                  ],
                  Expanded(
                    child: _live((NowPlayingData now) {
                      final List<lyrics_api.LyricLine> lines =
                          lyricsOf?.call()?.lines ??
                          const <lyrics_api.LyricLine>[];
                      // 没有时间轴（内嵌歌词常见）就没得滚，宁可不显示
                      if (lines.isEmpty) {
                        return const SizedBox.shrink();
                      }
                      return _WallLyrics(
                        lines: lines,
                        positionMs: (now.position * 1000).round(),
                        playing: now.isPlaying,
                        rows: lyricRows,
                        fontSize: lyricSize,
                        fontFamily: lyricFontFamily,
                        showTranslation: showTranslation,
                        active: lyricsActive,
                      );
                    }),
                  ),
                  SizedBox(height: compact ? Spacing.sm : Spacing.md),
                  _live(
                    (NowPlayingData now) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _SeekBar(
                          position: now.position,
                          duration: now.duration,
                          onSeek: onSeek,
                        ),
                        SizedBox(height: veryCompact ? 2 : Spacing.xxs),
                        Row(
                          children: <Widget>[
                            Text(
                              formatDuration(now.position),
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.66),
                                fontSize: veryCompact ? 9 : 10,
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const Spacer(),
                            Text(
                              formatDuration(now.duration),
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.66),
                                fontSize: veryCompact ? 9 : 10,
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: veryCompact ? Spacing.xxs : Spacing.xs),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      IconButton(
                        tooltip: '上一首',
                        onPressed: () => unawaited(onPrevious()),
                        icon: Icon(
                          Icons.skip_previous_rounded,
                          size: veryCompact ? 22 : 28,
                        ),
                        color: Colors.white,
                        constraints: BoxConstraints.tightFor(
                          width: veryCompact ? 36 : 48,
                          height: veryCompact ? 36 : 48,
                        ),
                        padding: EdgeInsets.zero,
                      ),
                      SizedBox(width: veryCompact ? Spacing.xs : Spacing.sm),
                      SizedBox(
                        width: controls,
                        height: controls,
                        child: _live(
                          (NowPlayingData now) => IconButton.filled(
                            key: const ValueKey<String>('poster-play-pause'),
                            tooltip: now.isPlaying ? '暂停' : '播放',
                            onPressed: () => unawaited(onTogglePlay()),
                            iconSize: veryCompact ? 22 : 30,
                            icon: Icon(
                              now.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(width: veryCompact ? Spacing.xs : Spacing.sm),
                      IconButton(
                        tooltip: '下一首',
                        onPressed: () => unawaited(onNext()),
                        icon: Icon(
                          Icons.skip_next_rounded,
                          size: veryCompact ? 22 : 28,
                        ),
                        color: Colors.white,
                        constraints: BoxConstraints.tightFor(
                          width: veryCompact ? 36 : 48,
                          height: veryCompact ? 36 : 48,
                        ),
                        padding: EdgeInsets.zero,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _QueueCard extends StatelessWidget {
  const _QueueCard({
    required this.track,
    required this.index,
    required this.total,
    required this.onPlay,
    this.onPlayNext,
    this.onCover,
  });

  final Track track;
  final int index;
  final int total;
  final VoidCallback onPlay;

  /// 「下一首播放」；为空时只留一个「播放」按钮。
  final VoidCallback? onPlayNext;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String artist = trackArtist(track);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 0.5× 视角时放大卡只有 300 上下，两个胶囊得收字号和内边距才排得开。
        // 按钮 44 高、14 号粗体；窄卡靠 4:6 分宽让开，
        // 不再单独缩字号。
        const double labelSize = 14;
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _CoverFill(
              path: track.coverPath,
              label: track.title,
              animateOnChange: true,
              onProvider: onCover,
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[Color(0x33000000), Color(0xF2000000)],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(
                _cardPadding(
                  math.min(constraints.maxWidth, constraints.maxHeight),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _CardBadge(
                    key: const ValueKey<String>('poster-index-badge'),
                    text: '${index + 1}'.padLeft(2, '0'),
                    background: scheme.surface.withValues(alpha: 0.62),
                    foreground: scheme.onSurface,
                  ),
                  const Spacer(),
                  Text(
                    track.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 28,
                      height: 1.12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  if (artist.isNotEmpty) ...<Widget>[
                    const SizedBox(height: Spacing.xxs),
                    Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.72),
                        fontSize: 14,
                      ),
                    ),
                  ],
                  const SizedBox(height: Spacing.lg),
                  Row(
                    children: <Widget>[
                      Expanded(
                        // 「播放」两个字，「下一首播放」五个字：按 4:6 分，
                        // 窄卡时右边才不会被省略号截掉。
                        flex: 4,
                        child: FilledButton.icon(
                          key: const ValueKey<String>('poster-play-this'),
                          onPressed: onPlay,
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            minimumSize: const Size(0, 44),
                            textStyle: const TextStyle(
                              fontSize: labelSize,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          icon: const Icon(Icons.play_arrow_rounded, size: 20),
                          label: const Text('播放'),
                        ),
                      ),
                      if (onPlayNext != null) ...<Widget>[
                        const SizedBox(width: Spacing.sm),
                        Expanded(
                          flex: 6,
                          child: FilledButton.tonal(
                            key: const ValueKey<String>('poster-play-next'),
                            onPressed: onPlayNext,
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                              ),
                              minimumSize: const Size(0, 44),
                              textStyle: const TextStyle(
                                fontSize: labelSize,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            child: const Text(
                              '下一首播放',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SeekBar extends StatelessWidget {
  const _SeekBar({
    required this.position,
    required this.duration,
    required this.onSeek,
  });

  final double position;
  final double duration;
  final ValueChanged<double> onSeek;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final double value = duration > 0
        ? (position / duration).clamp(0.0, 1.0)
        : 0.0;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        void seekAt(double dx) {
          if (duration <= 0 || width <= 0) {
            return;
          }
          onSeek(duration * (dx / width).clamp(0.0, 1.0));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (TapDownDetails details) =>
              seekAt(details.localPosition.dx),
          child: SizedBox(
            height: 24,
            child: Center(
              child: Stack(
                alignment: Alignment.centerLeft,
                children: <Widget>[
                  Container(
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.24),
                      borderRadius: BorderRadius.circular(Radii.pill),
                    ),
                  ),
                  FractionallySizedBox(
                    widthFactor: value,
                    child: Container(
                      height: 4,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        borderRadius: BorderRadius.circular(Radii.pill),
                      ),
                    ),
                  ),
                  Positioned(
                    left: math.max(0, width * value - 5),
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        shape: BoxShape.circle,
                        boxShadow: const <BoxShadow>[
                          BoxShadow(color: Colors.black38, blurRadius: 3),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 上一张大卡缩回去的目标：旧 6×6 矩形 → 它原本的小格矩形。
class _OutgoingGrown {
  const _OutgoingGrown({
    required this.song,
    required this.from,
    required this.to,
    required this.radius,
  });

  final int song;
  final Rect from;
  final Rect to;
  final double radius;
}

/// 卡片内边距：正在播放卡和队列卡共用同一套，左上角的标签才会落在同一位置。
double _cardPadding(double card) {
  if (card < 340) {
    return Spacing.sm;
  }
  if (card < 460) {
    return Spacing.md;
  }
  return Spacing.lg;
}

/// 卡片左上角的小标签：正在播放写「正在播放·N」，别的卡写序号。
///
/// 两种卡的尺寸差很多（6×6 对 3×3），标签要是跟着各自的字号走，并排一看
/// 大小就不一样。这里把内边距、字号、圆角、数字宽度都定死。
class _CardBadge extends StatelessWidget {
  const _CardBadge({
    super.key,
    required this.text,
    required this.background,
    required this.foreground,
    this.leading,
  });

  final String text;
  final Color background;
  final Color foreground;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Container(
      constraints: const BoxConstraints(minHeight: 24),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (leading != null) ...<Widget>[leading!, const SizedBox(width: 7)],
          Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(
              color: foreground,
              fontSize: 11.5,
              height: 14 / 11.5,
              letterSpacing: 0.46,
              fontWeight: FontWeight.w700,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// 墙面压暗 + 边缘暗角：一次画完，再包一层 `RepaintBoundary` 缓存住。
class _WallScrimPainter extends CustomPainter {
  const _WallScrimPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = const Color(0x52000000));
    final Paint vignette = Paint()
      ..shader = const RadialGradient(
        center: Alignment.center,
        radius: 0.95,
        colors: <Color>[Colors.transparent, Color(0x8C000000)],
        stops: <double>[0.42, 1],
      ).createShader(rect);
    canvas.drawRect(rect, vignette);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 墙面底色：主题色的两团椭圆光晕（右下 secondaryContainer、左上 primary）。
/// 上面还要压一层暗化和暗角，所以这里给得比最终想看到的略重一点。
class _WallBackdrop extends StatelessWidget {
  const _WallBackdrop({required this.scheme});

  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0.92, 0.96),
              radius: 0.92,
              colors: <Color>[
                scheme.secondaryContainer.withValues(alpha: 0.78),
                scheme.secondaryContainer.withValues(alpha: 0),
              ],
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(-0.84, -0.88),
              radius: 0.9,
              colors: <Color>[
                scheme.primary.withValues(alpha: 0.3),
                scheme.primary.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 歌词的景深：按离当前行的距离给一点模糊，0 表示不糊（当前行始终清晰）。
double _lyricBlur(double distance) {
  final double d = distance.abs();
  if (d < 0.5) {
    return 0;
  }
  if (d <= 1) {
    return 0.7 * d;
  }
  if (d <= 2) {
    return 0.7 + 0.5 * (d - 1);
  }
  return 1.2;
}

/// 只在需要时套一层离屏模糊；sigma 很小时直接透传，省一次合成。
class _FilmBlur extends StatelessWidget {
  const _FilmBlur({required this.distance, required this.child});

  final double distance;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final double sigma = _lyricBlur(distance);
    if (sigma <= 0.05) {
      return child;
    }
    return ImageFiltered(
      imageFilter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      child: child,
    );
  }
}

/// 镜头位置；[setSilently] 给 build 路径用（值已经改了，本次 build 会读到），
/// [set] 给拖动 / 甩动 / 缩放用（通知墙那一层重建 `Transform`）。
class _CameraOffset extends ChangeNotifier {
  Offset _value = Offset.zero;

  Offset get value => _value;

  void set(Offset next) {
    if (next == _value) {
      return;
    }
    _value = next;
    notifyListeners();
  }

  void setSilently(Offset next) {
    _value = next;
  }
}
