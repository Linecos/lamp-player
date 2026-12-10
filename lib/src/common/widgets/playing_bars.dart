import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 正在播放的跳动小柱（四根竖条，居中对齐、上下一起长）。
///
/// 这一格原来是静态的 `Icons.graphic_eq`：列表里哪一行在放歌只能靠字色分辨。
/// 换成会呼吸的柱子之后一眼就认得出，而且只有当前那一行在动。
///
/// 只用 [CustomPaint] + 一个 controller：每帧只标脏重绘，不触发布局，
/// 滚动时挂几个也不心疼。暂停时停在当前帧，不再循环重绘。
class PlayingBars extends StatefulWidget {
  const PlayingBars({
    super.key,
    this.size = 18,
    this.color,
    this.active = true,
    this.playingListenable,
  });

  /// 高度；宽度按柱子比例算（约 0.8 倍）
  final double size;
  final Color? color;

  /// 暂停时传 false：柱子停在当前帧不再重绘（画面与播放时一样，只是静止）
  final bool active;

  /// 播放态来源。
  ///
  /// 列表分区按 `_stateVersion` 缓存，暂停 / 继续并不触发重建，光靠 [active]
  /// 传布尔值会一直停在首次构建的取值上；列表面板因此改传这个 notifier，
  /// 柱子自己监听、自己停，不必为了四根小柱子重建整页列表。
  final ValueListenable<bool>? playingListenable;

  @override
  State<PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<PlayingBars>
    with SingleTickerProviderStateMixin {
  /// 测试环境里不跑动画。
  ///
  /// 这是一个循环的 Ticker：只要它在跳，就永远有待处理的帧，`pumpAndSettle`
  /// 会一直等到超时。列表页几乎每个交互用例都会走到它，只能在这里挡掉。
  /// `flutter test` 会设 `FLUTTER_TEST` 这个环境变量。
  static final bool _animate = !Platform.environment.containsKey(
    'FLUTTER_TEST',
  );

  /// 真正该跳的时候：测试外 + 没暂停
  bool get _running =>
      _animate && widget.active && (widget.playingListenable?.value ?? true);

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    widget.playingListenable?.addListener(_sync);
    _sync();
  }

  @override
  void didUpdateWidget(covariant PlayingBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playingListenable != oldWidget.playingListenable) {
      oldWidget.playingListenable?.removeListener(_sync);
      widget.playingListenable?.addListener(_sync);
    }
    _sync();
  }

  /// 该动就动，不该动就停在当前帧（不回 0，保持播放中的样子）
  void _sync() {
    if (!mounted) {
      return;
    }
    if (_running) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    widget.playingListenable?.removeListener(_sync);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color color = widget.color ?? Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (BuildContext context, Widget? child) => CustomPaint(
          painter: _PlayingBarsPainter(t: _controller.value, color: color),
        ),
      ),
    );
  }
}

class _PlayingBarsPainter extends CustomPainter {
  _PlayingBarsPainter({required this.t, required this.color});

  /// 0~1 的循环进度
  final double t;
  final Color color;

  static const int _bars = 4;
  static const double _gap = 2;

  @override
  void paint(Canvas canvas, Size size) {
    final double barWidth = (size.width - _gap * (_bars - 1)) / _bars;
    if (barWidth <= 0) {
      return;
    }
    final Paint paint = Paint()..color = color;
    final double centerY = size.height / 2;
    for (int i = 0; i < _bars; i += 1) {
      // 四根各错开四分之一个周期：看起来是「跳」，不是整块一起呼吸
      final double phase = t * 2 * math.pi + i * 2 * math.pi / _bars;
      final double level = 0.28 + 0.72 * (0.5 + 0.5 * math.sin(phase));
      final double height = size.height * level;
      // 从中间往上下两头长：比底部对齐更像「波形」，也和图标本身的样子一致
      final Rect rect = Rect.fromCenter(
        center: Offset(i * (barWidth + _gap) + barWidth / 2, centerY),
        width: barWidth,
        height: height,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(barWidth / 2)),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_PlayingBarsPainter oldDelegate) =>
      oldDelegate.t != t || oldDelegate.color != color;
}
