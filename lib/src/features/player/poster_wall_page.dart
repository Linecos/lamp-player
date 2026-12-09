import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/window_controls.dart';
import '../../app/title_bar.dart';
import '../../common/formatters/duration.dart';
import '../../common/hang_log.dart';
import '../../common/memory_log.dart';
import '../../common/widgets/album_cover.dart';
import '../../rust/api/model.dart';
import '../../theme/tokens.dart';
import '../library/library_sort.dart' show trackArtist;
import 'now_playing_page.dart' show NowPlayingData;
import 'playback_queue.dart';
import 'poster_wall_geometry.dart';
import 'poster_wall_layout.dart';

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
    required this.onOpenNowPlaying,
    this.lyricAt,
    this.windowControls,
  });

  final PlaybackQueue queue;
  final ValueListenable<NowPlayingData> data;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final ValueChanged<int> onPlayIndex;
  final VoidCallback onOpenNowPlaying;

  /// 当前播放位置对应的歌词行；没有歌词时返回 null。
  final String? Function(int positionMs)? lyricAt;

  /// 自绘窗口控制；为空时（测试 / 非 Windows）只画页面内容。
  final WindowControls? windowControls;

  @override
  State<PosterWallPage> createState() => _PosterWallPageState();
}

/// 海报墙的转场：只做轻微缩放和一小段淡入，别盖住墙自己的入场波。
class PosterWallPageRoute extends PageRouteBuilder<void> {
  PosterWallPageRoute({required WidgetBuilder builder})
    : super(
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

  /// 墙里实际用过的封面解码档；卸载时逐个 evict，别把 40MB 缓存额度留在墙上。
  final Set<ImageProvider<Object>> _coverProviders = <ImageProvider<Object>>{};

  Duration _lastTick = Duration.zero;
  int _layoutEpoch = 0;
  PosterWallMetrics? _metrics;
  PosterWallViewport? _viewport;
  PosterWallScene? _scene;
  PosterWallSlot? _grown;
  Offset _waveCamera = Offset.zero;

  /// 换卡时大卡从哪张格子长出来；null 表示直接落在目标位置。
  Rect? _growFromRect;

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

  static const String _tintKey = 'poster_wall_tint';
  static const String _lightsOutKey = 'poster_wall_lights_out';
  static const String _showIndexKey = 'poster_wall_show_index';
  static const String _followKey = 'poster_wall_follow';
  static const String _zoomKey = 'poster_wall_zoom';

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
    printMemory('海报墙 关闭');
    for (final ImageProvider<Object> provider in _coverProviders) {
      unawaited(provider.evict());
    }
    _coverProviders.clear();
    _cameraPos.dispose();
    widget.data.removeListener(_onData);
    _entrance.dispose();
    _ticker.dispose();
    super.dispose();
  }

  void _trackCover(ImageProvider<Object> provider) {
    _coverProviders.add(provider);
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
    // 卡顿一下回来时别让镜头一步窜很远。
    final double dt = raw.clamp(0.0, 0.05);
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
    if (_scene == null) {
      return;
    }
    if (_dragPointer != null) {
      _pendingFollow = _follow;
      return;
    }
    if (_follow) {
      _followCurrent(animate: true);
    } else {
      setState(() {});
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
  }

  void _followCurrent({required bool animate}) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || scene.songCount <= 0) {
      setState(() {});
      return;
    }
    final int index = _currentIndex >= 0 ? _currentIndex : 0;
    final PosterWallSlot? copy = scene.nearestCopy(
      index,
      _camera.position,
      viewport.cardCenter,
    );
    if (copy == null) {
      setState(() {});
      return;
    }
    setState(() {
      _grown = copy;
      _growFromRect = null;
      _scene = scene.withGrown(copy);
    });
    final Offset target = _scene!.centerTarget(copy, viewport);
    if (animate) {
      _camera.animateTo(target);
      _ensureTicking();
    } else {
      _camera.snapTo(target);
    }
    _publishCamera();
  }

  void _ensureLayout(Size size) {
    final PosterWallMetrics metrics = PosterWallMetrics.forSize(
      size,
      zoom: _zoom,
    );
    final PosterWallViewport viewport = PosterWallViewport(size: size);
    final bool queueChanged = _scene?.songCount != widget.queue.length;
    if (metrics == _metrics && viewport == _viewport && !queueChanged) {
      return;
    }
    final PosterWallMetrics? oldMetrics = _metrics;
    final Offset oldCamera = _camera.position;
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
    if (oldMetrics != null && oldMetrics.pitch != metrics.pitch) {
      // 换视角：保持屏幕中心底下是同一处墙面。
      final Offset center = Offset(size.width / 2, size.height / 2);
      final Offset world = oldCamera + center;
      _camera.snapTo(world * (metrics.pitch / oldMetrics.pitch) - center);
    }
  }

  /// 点击时按屏幕点反查格子。
  ///
  /// 格子现在是世界坐标的 `Positioned`，外面套了一层平移；Flutter 的
  /// `RenderStack.hitTest` 会先判断自身尺寸，逆变换回来的世界坐标常常在
  /// 一屏之外，直接把 `onTap` 交给格子会点不动。
  void _tapAt(Offset local) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null) {
      return;
    }
    final PosterWallSlot? grown = scene.grown;
    if (grown != null) {
      final Rect grownRect = scene.tileAt(grown).rect.shift(-_camera.position);
      if (grownRect.contains(local)) {
        return;
      }
    }
    final Offset world = local + _camera.position;
    for (final PosterWallTile tile in scene.visibleTiles(
      _camera.position,
      viewport.size,
    )) {
      if (!tile.grown && tile.rect.contains(world)) {
        _growTile(tile);
        return;
      }
    }
  }

  void _growTile(PosterWallTile tile) {
    final PosterWallScene? scene = _scene;
    final PosterWallViewport? viewport = _viewport;
    if (scene == null || viewport == null || tile.grown || _suppressTap) {
      return;
    }
    hangMark('海报墙：换卡 ${tile.song + 1}');
    final PosterWallScene next = scene.withGrown(tile.slot);
    final Rect from = tile.rect;
    setState(() {
      _grown = tile.slot;
      _growFromRect = from;
      _scene = next;
    });
    _camera.animateTo(next.centerTarget(tile.slot, viewport));
    _ensureTicking();
  }

  void _locateCurrent() {
    if (_scene == null || _scene!.songCount <= 0) {
      return;
    }
    if (_currentIndex < 0) {
      _currentIndex = 0;
    }
    _followCurrent(animate: true);
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_dragPointer != null || (event.buttons & kPrimaryButton) == 0) {
      return;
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
    _camera.dragTo(_camera.position + event.scrollDelta);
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
      final double zoom = PosterWallMetrics.snapZoom(
        prefs.getDouble(_zoomKey) ?? _zoom,
      );
      setState(() {
        _tint = tint;
        _lightsOut = lightsOut;
        _showIndex = showIndex;
        _follow = follow;
      });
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
                      title: '切歌时自动跟随',
                      subtitle: '镜头滑到新歌最近的一份并放大',
                      value: _follow,
                      onChanged: (bool value) => change(() => _follow = value),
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
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.of(context).maybePop(),
        },
        child: Focus(
          autofocus: true,
          child: ValueListenableBuilder<NowPlayingData>(
            valueListenable: widget.data,
            builder: (BuildContext context, NowPlayingData data, Widget? child) {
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

              return Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Listener(
                    key: const ValueKey<String>('poster-wall-gesture'),
                    onPointerSignal: _onPointerSignal,
                    onPointerDown: _onPointerDown,
                    onPointerMove: _onPointerMove,
                    onPointerUp: _onPointerUp,
                    onPointerCancel: _onPointerCancel,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.grab,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: <Widget>[
                          if (scene != null && viewport != null && !empty)
                            Positioned.fill(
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
                                      ...scene
                                          .visibleTiles(
                                            _camera.position,
                                            viewport.size,
                                          )
                                          .where(
                                            (PosterWallTile tile) =>
                                                !tile.grown,
                                          )
                                          .map(
                                            (PosterWallTile tile) => _WallTile(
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
                                              current: tile.song == current,
                                              layoutEpoch: _layoutEpoch,
                                              tint: _tint,
                                              lightsOut: _lightsOut,
                                              showIndex:
                                                  _showIndex &&
                                                  _zoom >
                                                      PosterWallMetrics.zoomMin,
                                              radius: tile.cells.shortSide >= 3
                                                  ? scene.metrics.radiusLarge
                                                  : scene.metrics.radiusSmall,
                                              onCover: _trackCover,
                                              onTap: () => _growTile(tile),
                                            ),
                                          ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          if (empty)
                            Center(
                              child: Text(
                                '队列还是空的，先从曲库播放一首',
                                style: Theme.of(context).textTheme.bodyLarge
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ),
                          if (!empty)
                            const IgnorePointer(
                              child: ColoredBox(color: Color(0x52000000)),
                            ),
                          if (!empty)
                            IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: RadialGradient(
                                    center: Alignment.center,
                                    radius: 0.95,
                                    colors: <Color>[
                                      Colors.transparent,
                                      Color(0x8C000000),
                                    ],
                                    stops: <double>[0.42, 1],
                                  ),
                                ),
                                child: const SizedBox.expand(),
                              ),
                            ),
                          if (grownTile != null && scene != null)
                            AnimatedBuilder(
                              animation: _cameraPos,
                              builder: (BuildContext context, Widget? child) =>
                                  _GrownCardLayer(
                                    key: const ValueKey<String>(
                                      'poster-grown-card',
                                    ),
                                    tile: grownTile,
                                    fromRect: _growFromRect ?? grownTile.rect,
                                    camera: _cameraPos.value,
                                    wave: _entrance,
                                    waveCamera: _waveCamera,
                                    pitch: scene.metrics.pitch,
                                    layoutEpoch: _layoutEpoch,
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
                                lyricAt: widget.lyricAt,
                                onTogglePlay: widget.onTogglePlay,
                                onPrevious: widget.onPrevious,
                                onNext: widget.onNext,
                                onSeek: widget.onSeek,
                                onPlayIndex: widget.onPlayIndex,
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
                  ),
                  Positioned(
                    right: Spacing.lg,
                    bottom: Spacing.lg,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        IconButton.filledTonal(
                          key: const ValueKey<String>('poster-wall-locate'),
                          tooltip: '定位正在播放',
                          onPressed: current >= 0 ? _locateCurrent : null,
                          icon: const Icon(Icons.my_location),
                        ),
                        const SizedBox(width: Spacing.sm),
                        IconButton.filled(
                          key: const ValueKey<String>('poster-wall-settings'),
                          tooltip: '海报墙设置',
                          style: IconButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(Radii.md),
                            ),
                          ),
                          onPressed: _openSettings,
                          icon: const Icon(Icons.tune),
                        ),
                      ],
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
                      key: const ValueKey<String>('poster-wall-window-drag'),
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
                      child: WindowButtons(
                        controls: widget.windowControls!,
                        foreground: Colors.white,
                        castShadow: true,
                      ),
                    ),
                ],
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

class _WallHeader extends StatelessWidget {
  const _WallHeader({required this.subtitle, required this.onClose});

  final String subtitle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Positioned(
      left: Spacing.md,
      top: Spacing.xs,
      child: Material(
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
  final double radius;
  final Widget content;

  @override
  State<_GrownCardLayer> createState() => _GrownCardLayerState();
}

class _GrownCardLayerState extends State<_GrownCardLayer>
    with SingleTickerProviderStateMixin {
  static const Curve _spring = Cubic(0.16, 1.15, 0.30, 1);

  late final AnimationController _move;
  late Rect _from;
  late Rect _to;
  late final double _waveDelay;

  Rect get _rect =>
      Rect.lerp(_from, _to, _spring.transform(_move.value)) ?? _to;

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
    )..addListener(_onMoveTick);
    if (_from != _to) {
      _move.forward();
    }
  }

  /// 大卡自己每帧更新位置；只靠父级 rebuild 时，镜头一停就会卡在半路。
  void _onMoveTick() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(_GrownCardLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layoutEpoch != widget.layoutEpoch) {
      _move.stop();
      _from = _to = widget.tile.rect;
      _move.value = 1;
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
    final Rect rect = _rect;
    return Positioned(
      left: rect.left - widget.camera.dx,
      top: rect.top - widget.camera.dy,
      width: rect.width,
      height: rect.height,
      child: RepaintBoundary(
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
                  child: SizedBox(
                    width: widget.tile.rect.width,
                    height: widget.tile.rect.height,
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
    )..addListener(_onMoveTick);
  }

  /// 重排时每帧更新自己的位置：以前靠父级 rebuild 顺带刷新，
  /// 镜头先停住时格子会卡在半路。
  void _onMoveTick() {
    if (mounted) {
      setState(() {});
    }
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
    final Rect rect = _rect;
    Widget content = AnimatedBuilder(
      animation: widget.wave,
      // 封面只构建一次，入场每帧只重建外面这层透明 / 位移 / 缩放。
      child: _SmallPoster(
        track: widget.track,
        index: widget.songIndex,
        current: widget.current,
        width: rect.width,
        height: rect.height,
        radius: widget.radius,
        tint: widget.tint,
        showIndex: widget.showIndex,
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
    if (widget.lightsOut) {
      content = Stack(
        fit: StackFit.expand,
        children: <Widget>[
          content,
          const ColoredBox(color: Color(0xD1000000)),
        ],
      );
    }
    return Positioned(
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
      // 命中也走页面级：格子是「世界坐标」的 Positioned，内层 Stack 的尺寸
      // 只有一屏，点屏幕中间时逆变换后的世界坐标很容易落在它外面。
      child: Semantics(
        label: _tileLabel(widget.track, widget.songIndex, widget.current),
        button: true,
        onTap: widget.onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: content,
        ),
      ),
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
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool compact = math.min(width, height) < 96;
    final bool showText = !compact && width > 120 && height > 86;
    final String artist = trackArtist(track);
    final double titleSize = (width * 0.085).clamp(11.0, 20.0);

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _CoverFill(
          path: track.coverPath,
          label: track.title,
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
          ),
      ],
    );
  }
}

class _CoverFill extends StatelessWidget {
  const _CoverFill({required this.path, required this.label, this.onProvider});

  final String? path;
  final String label;

  /// 这张图实际用的解码档；墙在卸载时按它精确回收。
  final ValueChanged<ImageProvider<Object>>? onProvider;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final String? cover = path;
    if (cover == null || cover.isEmpty) {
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
            size: 52,
            color: scheme.onPrimary.withValues(alpha: 0.42),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 按实际显示边长取解码档：小格不再统一抬到 160，省掉三成位图。
        final double side = math.max(
          math.max(constraints.maxWidth, constraints.maxHeight),
          32,
        );
        return FittedBox(
          fit: BoxFit.cover,
          clipBehavior: Clip.hardEdge,
          child: AlbumCover(
            path: cover,
            size: side,
            radius: 0,
            evictOnDispose: false,
            onProvider: onProvider,
          ),
        );
      },
    );
  }
}

class _GrownPosterCard extends StatelessWidget {
  const _GrownPosterCard({
    required this.data,
    required this.track,
    required this.index,
    required this.total,
    required this.isCurrent,
    required this.lyricAt,
    required this.onTogglePlay,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onPlayIndex,
    required this.onOpenNowPlaying,
    this.onCover,
  });

  final ValueListenable<NowPlayingData> data;
  final Track track;
  final int index;
  final int total;
  final bool isCurrent;
  final String? Function(int positionMs)? lyricAt;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final ValueChanged<int> onPlayIndex;
  final VoidCallback onOpenNowPlaying;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<NowPlayingData>(
      valueListenable: data,
      builder: (BuildContext context, NowPlayingData now, Widget? child) {
        if (isCurrent) {
          return _CurrentCard(
            now: now,
            track: track,
            onCover: onCover,
            lyricAt: lyricAt,
            onTogglePlay: onTogglePlay,
            onPrevious: onPrevious,
            onNext: onNext,
            onSeek: onSeek,
            onOpenNowPlaying: onOpenNowPlaying,
          );
        }
        return _QueueCard(
          track: track,
          index: index,
          total: total,
          onCover: onCover,
          onPlay: () => onPlayIndex(index),
        );
      },
    );
  }
}

class _CurrentCard extends StatelessWidget {
  const _CurrentCard({
    required this.now,
    required this.track,
    this.onCover,
    required this.lyricAt,
    required this.onTogglePlay,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onOpenNowPlaying,
  });

  final NowPlayingData now;
  final Track track;
  final ValueChanged<ImageProvider<Object>>? onCover;
  final String? Function(int positionMs)? lyricAt;
  final Future<void> Function() onTogglePlay;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onNext;
  final ValueChanged<double> onSeek;
  final VoidCallback onOpenNowPlaying;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String? lyric = lyricAt?.call((now.position * 1000).round());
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
        final double padding = veryCompact
            ? Spacing.sm
            : compact
            ? Spacing.md
            : Spacing.lg;
        final double titleSize = veryCompact
            ? 18
            : compact
            ? 22
            : 30;
        final double lyricSize = veryCompact
            ? 13
            : compact
            ? 15
            : 18;
        final double controls = veryCompact
            ? 40
            : compact
            ? 48
            : 56;
        final bool showLyric =
            lyric != null && lyric.trim().isNotEmpty && !veryCompact;

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _CoverFill(
              path: track.coverPath,
              label: track.title,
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
                    children: <Widget>[
                      Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: veryCompact ? 8 : Spacing.sm,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary,
                          borderRadius: BorderRadius.circular(Radii.pill),
                        ),
                        child: Text(
                          '正在播放',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onPrimary,
                            fontSize: veryCompact ? 9 : null,
                            fontWeight: FontWeight.w700,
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
                  SizedBox(height: compact ? Spacing.sm : Spacing.md),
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
                  if (showLyric)
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          lyric,
                          maxLines: compact ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.86),
                            fontSize: lyricSize,
                            height: 1.35,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  SizedBox(height: compact ? Spacing.sm : Spacing.md),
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
                        child: IconButton.filled(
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
    this.onCover,
  });

  final Track track;
  final int index;
  final int total;
  final VoidCallback onPlay;
  final ValueChanged<ImageProvider<Object>>? onCover;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String artist = trackArtist(track);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _CoverFill(
          path: track.coverPath,
          label: track.title,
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
          padding: const EdgeInsets.all(Spacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(Radii.pill),
                ),
                child: Text(
                  '${index + 1}'.padLeft(2, '0'),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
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
              FilledButton.icon(
                key: const ValueKey<String>('poster-play-this'),
                onPressed: onPlay,
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('播放这首'),
              ),
            ],
          ),
        ),
      ],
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
