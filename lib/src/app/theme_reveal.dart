import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 深浅色切换时，从**鼠标最后点击的位置**向四周扩散的圆形揭示。
///
/// 圆内是已经切好的新主题，圆外仍是切换前那一帧 —— 也就是 Android 13
/// 换主题那种「从一个点铺开」的观感。
///
/// ## 为什么不是 `MaterialApp` 自带的 ThemeData 过渡
///
/// 曲库页把每个分区的 widget 树整棵缓存成快照（见 `library_page` 的
/// `_cachedSection`），而快照里的颜色是**建快照那一刻**定死的，所以配色一变
/// 就得让快照过期、整页重建。ThemeData 过渡等于每一帧换一次配色，
/// 也就是每一帧重建整个可见分区：2000 首曲库上实测中位 24ms/帧、
/// 累计 1.4s，比瞬时切换贵五倍还多。`app.dart` 因此一直关着主题动画。
///
/// ## 这里的做法与开销
///
/// 主题仍然**一帧切完**（一次重建，和以前一样），额外把切换前那一帧抓成一张
/// 图，按「屏幕减去一个圆」的形状画出来；圆随时间变大，旧的画面就被「挤掉」。
///
/// - 抓图：一次 [RenderRepaintBoundary.toImageSync]，一次性成本；抓不到就退回
///   瞬时切换，不影响功能
/// - 过渡：每帧只画一次 `drawPath`（矩形 + 圆形两条轮廓、偶奇填充，圆即挖空），
///   填充用 [ui.ImageShader] 直接采样那张图 —— 不建 `OpacityLayer`、不走
///   `saveLayer`，也不重建任何 widget（`CustomPainter` 挂在动画上自己重画）
/// - 内存：一张按设备像素比抓的图，1440×900@1.25 约 8MB；揭示走完（或再切
///   一次）立刻 `dispose`，不常驻
///
/// ## 只管明暗切换
///
/// 只在 `Brightness` 变化时抓图。强调色变化、以及「强调色跟随封面」每换一首
/// 歌都换一次主题 —— 那条路径必须保持瞬时切换，否则每次切歌都要抓一张图。
///
/// 例外是 [requestFade]：换歌换色那一下由调用方显式申请，只做一次**淡出**，
/// 不扩散也不抓图以外的额外开销（见 [ThemeFadePainter]）。
class ThemeReveal extends StatefulWidget {
  const ThemeReveal({super.key, required this.child});

  /// 应用内容（整个窗口，含自绘窗口按钮）
  final Widget child;

  /// 扩散时长。圆形铺满全屏比单纯淡出更需要时间才显得「平顺」，
  /// 但再长用户就要等它了。
  static const Duration duration = Duration(milliseconds: 400);

  /// 换色淡出的时长。
  ///
  /// 比扩散短：换色只是相邻两个色相之间的位移，铺得太慢会像界面在「呼吸」；
  /// 200ms 上下刚好把「啪一下跳过去」抹平。
  static const Duration fadeDuration = Duration(milliseconds: 220);

  /// 抓图精度上限。超过 1.5 之后肉眼分不出，内存却按平方涨。
  static const double maxCapturePixelRatio = 1.5;

  /// 遮盖层的 key，测试与目检用
  static const ValueKey<String> overlayKey = ValueKey<String>('theme-reveal');

  /// 换色淡出层的 key，测试用
  static const ValueKey<String> fadeKey = ValueKey<String>('theme-fade');

  /// 申请下一次配色变化时做淡出。
  ///
  /// 只在「强调色跟随封面」换歌那一下用：那一刻新配色是整树重建一下到位，
  /// 先前是硬切 —— 换歌动画走完之后屏幕上所有主色同时跳一格，看着很割裂。
  ///
  /// 调用方是 [ThemeController.updateCoverSeed]（在 `notifyListeners` 之前），
  /// 所以下一次 `didChangeDependencies` 抓到的仍是旧配色的那一帧。
  static void requestFade() {
    _fadePending = true;
  }

  static bool _fadePending = false;

  /// 是否正有一圈在扩。
  ///
  /// [ThemeController.setMode] 拿它挡掉揭示期间的第二下：主题本身是一帧切完的，
  /// 半路再切一次只能把这一圈收掉、屏幕直接跳到最终主题 —— 连点两下就是
  /// 「闪一下白」，比没有动画还难看。400ms 走完再放开。
  static bool get isRevealing => _revealing;

  static bool _revealing = false;

  @override
  State<ThemeReveal> createState() => _ThemeRevealState();
}

class _ThemeRevealState extends State<ThemeReveal>
    with TickerProviderStateMixin {
  /// 包住整个窗口内容，用来抓切换前那一帧
  final GlobalKey _contentKey = GlobalKey();

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: ThemeReveal.duration,
  )..addStatusListener(_onStatus);

  /// 圆外要画的旧画面；为空表示当前没在做揭示
  ui.Image? _snapshot;

  /// 换色时压在上面、逐渐淡出的旧画面
  ui.Image? _fadeImage;

  late final AnimationController _fadeController = AnimationController(
    vsync: this,
    duration: ThemeReveal.fadeDuration,
  )..addStatusListener(_onFadeStatus);

  /// 抓 [_snapshot] 时用的像素比，绘制时要按它缩回去
  double _snapshotRatio = 1;

  /// 这次扩散的圆心；为空时用窗口中心
  Offset? _origin;

  /// 最后一次按下的位置（逻辑像素，相对窗口左上角）
  Offset? _lastPointerDown;

  /// 上一帧的明暗，用来判断这次是不是真的换了深浅
  Brightness? _brightness;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final Brightness next = Theme.of(context).brightness;
    final Brightness? previous = _brightness;
    _brightness = next;
    // 调用方申请过一次换色淡出：不管这次是不是明暗切换，先把这个标记取走
    final bool fadePending = ThemeReveal._fadePending;
    ThemeReveal._fadePending = false;
    // 首帧没有「上一张」可画；强调色变化明暗没变，也不需要扩散
    if (previous == null) {
      return;
    }
    if (previous == next) {
      if (fadePending) {
        _startFade();
      }
      return;
    }
    // 扩散与淡出不同时来：正在淡出就先收掉，这一帧直接是最终主题
    final ui.Image? fading = _fadeImage;
    if (fading != null) {
      _fadeController.stop();
      setState(() => _fadeImage = null);
      _disposeAfterFrame(fading);
    }
    // 上一段还没走完又切了（系统跟着明暗变化，用户在 400ms 内的连点已被
    // [ThemeReveal.isRevealing] 挡在 setMode 门口）：直接把旧画面收掉，
    // 这一帧就是最终主题。再从头揭一次的话圆会从零半径开始，屏幕会先
    // 「跳回」最初那一帧，比没有动画还难看。
    final ui.Image? running = _snapshot;
    if (running != null) {
      _controller.stop();
      ThemeReveal._revealing = false;
      setState(() => _snapshot = null);
      _disposeAfterFrame(running);
      return;
    }
    final ui.Image? snapshot = _capture();
    if (snapshot == null) {
      // 抓不到就退回瞬时切换，功能不受影响
      return;
    }
    final ui.Image? stale = _snapshot;
    _snapshot = snapshot;
    _origin = _lastPointerDown;
    ThemeReveal._revealing = true;
    _controller.forward(from: 0);
    if (stale != null) {
      _disposeAfterFrame(stale);
    }
  }

  /// 抓当前画面，作为接下来那 220ms 里逐渐淡出的旧配色。
  void _startFade() {
    final ui.Image? image = _capture();
    if (image == null) {
      return;
    }
    final ui.Image? stale = _fadeImage;
    setState(() => _fadeImage = image);
    _fadeController.forward(from: 0);
    if (stale != null) {
      _disposeAfterFrame(stale);
    }
  }

  void _onFadeStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) {
      return;
    }
    final ui.Image? image = _fadeImage;
    if (image == null) {
      return;
    }
    setState(() => _fadeImage = null);
    _disposeAfterFrame(image);
  }

  /// 抓当前画面；渲染对象还没画过或抓图失败时返回 null。
  ///
  /// 调用点在 `didChangeDependencies` 里，这一帧还没开始画，所以拿到的是
  /// **上一帧**（旧主题）的画面 —— 正好是要留在圆外的那张。
  ui.Image? _capture() {
    final RenderObject? render = _contentKey.currentContext?.findRenderObject();
    if (render is! RenderRepaintBoundary || render.debugNeedsPaint) {
      return null;
    }
    final double ratio = math.min(
      MediaQuery.maybeDevicePixelRatioOf(context) ?? 1,
      ThemeReveal.maxCapturePixelRatio,
    );
    try {
      final ui.Image image = render.toImageSync(pixelRatio: ratio);
      _snapshotRatio = ratio;
      return image;
    } catch (_) {
      return null;
    }
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) {
      return;
    }
    ThemeReveal._revealing = false;
    final ui.Image? snapshot = _snapshot;
    if (snapshot == null) {
      return;
    }
    setState(() => _snapshot = null);
    _disposeAfterFrame(snapshot);
  }

  /// 等这一帧画完再释放：上一张图可能还在这一帧的图层里
  void _disposeAfterFrame(ui.Image image) {
    WidgetsBinding.instance.addPostFrameCallback(
      (Duration _) => image.dispose(),
    );
  }

  @override
  void dispose() {
    // 组件被拆掉时这一圈也就没了，别把「正在揭示」留给下一个实例
    ThemeReveal._revealing = false;
    ThemeReveal._fadePending = false;
    _controller.dispose();
    _fadeController.dispose();
    _snapshot?.dispose();
    _snapshot = null;
    _fadeImage?.dispose();
    _fadeImage = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ui.Image? snapshot = _snapshot;
    final ui.Image? fadeImage = _fadeImage;
    return Listener(
      // 只记录位置，不拦截事件（deferToChild），点击照旧落到原来的控件上
      onPointerDown: (PointerDownEvent event) =>
          _lastPointerDown = event.position,
      child: Stack(
        fit: StackFit.expand,
        // 显式指定非方向性对齐，免得依赖上层的 Directionality
        alignment: Alignment.topLeft,
        textDirection: TextDirection.ltr,
        children: <Widget>[
          RepaintBoundary(key: _contentKey, child: widget.child),
          if (fadeImage != null)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  key: ThemeReveal.fadeKey,
                  painter: ThemeFadePainter(
                    image: fadeImage,
                    progress: _fadeController,
                  ),
                ),
              ),
            ),
          if (snapshot != null)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  key: ThemeReveal.overlayKey,
                  painter: ThemeRevealPainter(
                    image: snapshot,
                    origin: _origin,
                    pixelRatio: _snapshotRatio,
                    progress: _controller,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 换色时把旧配色那一帧整窗淡出的绘制器。
///
/// 新配色在同一帧就生效了（和扩散一样：只有视觉上是渐变的），这层旧画面
/// 压在它上面逐渐透明。每帧一次 `drawImageRect` + 一个 alpha，不重建任何
/// widget，也不用 `saveLayer` —— 渐变靠 `dstIn` 色滤把图自身的 alpha 乘下去。
class ThemeFadePainter extends CustomPainter {
  ThemeFadePainter({
    required this.image,
    required Animation<double> progress,
  }) : _progress = progress,
       super(repaint: progress);

  /// 换色前那一帧
  final ui.Image image;

  final Animation<double> _progress;

  /// 淡出进度（0 → 1）
  Animation<double> get progress => _progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) {
      return;
    }
    // 前段快、后段收：色相位移最明显的就是刚换的几十毫秒，拖平了会像「褪色」
    final double t = Curves.easeOutCubic.transform(
      _progress.value.clamp(0.0, 1.0),
    );
    final double alpha = 1 - t;
    if (alpha <= 0) {
      return;
    }
    final Paint paint = Paint()
      ..filterQuality = FilterQuality.low
      ..colorFilter = ColorFilter.mode(
        Color.fromRGBO(0, 0, 0, alpha),
        BlendMode.dstIn,
      );
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      paint,
    );
  }

  @override
  bool shouldRepaint(ThemeFadePainter oldDelegate) =>
      oldDelegate.image != image;
}

/// 圆外画旧画面、圆内留空的绘制器。
///
/// 挂在 [AnimationController] 上自己重画，过渡期间**不重建任何 widget**。
class ThemeRevealPainter extends CustomPainter {
  ThemeRevealPainter({
    required this.image,
    required this.origin,
    required this.pixelRatio,
    required Animation<double> progress,
  }) : _progress = progress,
       super(repaint: progress);

  /// 切换前那一帧
  final ui.Image image;

  /// 扩散圆心；为空时用窗口中心
  final Offset? origin;

  /// [image] 的抓图精度
  final double pixelRatio;

  final Animation<double> _progress;

  /// 揭示进度（0 → 1）
  Animation<double> get progress => _progress;

  /// 圆心到最远角的距离：圆涨到这个半径就铺满了
  static double radiusToCover(Offset center, Size size) {
    final double dx = math.max(center.dx, size.width - center.dx);
    final double dy = math.max(center.dy, size.height - center.dy);
    return math.sqrt(dx * dx + dy * dy);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) {
      return;
    }
    final Offset center = _clampToWindow(
      origin ?? size.center(Offset.zero),
      size,
    );
    final double cover = radiusToCover(center, size);
    final double radius = cover * _progress.value;
    // 圆已经盖满：整屏都是新主题，什么都不用画
    if (radius >= cover) {
      return;
    }
    // 矩形 + 圆形两条轮廓，偶奇填充让圆变成洞 —— 比 Path.combine 便宜
    final Path ring = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addOval(Rect.fromCircle(center: center, radius: radius));
    final Paint paint = Paint()
      ..shader = ui.ImageShader(
        image,
        TileMode.clamp,
        TileMode.clamp,
        // 图是按像素比抓的，画的时候缩回逻辑像素
        Matrix4.diagonal3Values(1 / pixelRatio, 1 / pixelRatio, 1).storage,
        filterQuality: FilterQuality.low,
      );
    canvas.drawPath(ring, paint);
  }

  static Offset _clampToWindow(Offset point, Size size) =>
      Offset(point.dx.clamp(0.0, size.width), point.dy.clamp(0.0, size.height));

  @override
  bool shouldRepaint(ThemeRevealPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.origin != origin ||
      oldDelegate.pixelRatio != pixelRatio;
}
