import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'poster_wall_layout.dart';

/// 入场波：从屏幕左上角起，按「屏幕 x + 屏幕 y」的步数排延迟。

class PosterWallEntrance {
  const PosterWallEntrance._();

  static const double stepDelay = 0.03;
  static const double maxDelay = 0.34;
  static const double landDuration = 0.62;
  static const double riseDistance = 60;
  static const double fromScale = 0.88;

  /// 整道波从起波到全部落定。
  static const double total = maxDelay + landDuration;

  /// 原点在屏幕左上时，这一格要等多久才开始。
  static double delayForSteps(double steps) {
    if (!steps.isFinite) {
      return maxDelay;
    }
    return (math.max(0, steps) * stepDelay).clamp(0.0, maxDelay);
  }

  /// 墙面矩形 [rect]、镜头 [camera]、格距 [pitch] 下的延迟。
  static double delayFor(Rect rect, Offset camera, double pitch) {
    if (pitch <= 0) {
      return 0;
    }
    return delayForSteps(
      ((rect.left - camera.dx) + (rect.top - camera.dy)) / pitch,
    );
  }

  /// 延迟之后第 [t] 秒的进度：0 之前是 0，落定后是 1，中间是弹簧响应（会略过 1）。
  static double progress(double t) {
    if (t <= 0) {
      return 0;
    }
    if (t >= landDuration) {
      return 1;
    }
    // 原型把弹簧压进 0.62s：0.457s 之前走完弹簧，其余时间停在 1 附近。
    final double tau = t / landDuration * _springSettle;
    final double e = math.exp(-_damping * _omega * tau);
    return 1 -
        e *
            (math.cos(_omegaD * tau) +
                _damping * _omega / _omegaD * math.sin(_omegaD * tau));
  }

  static const double _springSettle = 0.457;
  static const double _damping = 0.8;
  static const double _omega = 19.493588689617926; // sqrt(380)
  static const double _omegaD = _omega * 0.6; // omega * sqrt(1 - 0.8^2)
}

/// 每种窗口尺寸下的格距与圆角。
///

/// 早先按窗口短边反推、块高只有屏高的 93%，四周各露出一圈碎片（26 格）。
/// 大卡边长因此是屏高的 3/4；下限 300 保证歌词和控件还排得下，上限 1000
/// 让超高窗口不至于把大卡撑到离谱。
class PosterWallMetrics {
  const PosterWallMetrics({required this.pitch, required this.gap});

  final double pitch;
  final double gap;

  double get blockWidth => PosterWallLayout.blockWidth * pitch;
  double get blockHeight => PosterWallLayout.blockHeight * pitch;

  /// 放大卡槽位边长（6 格）。
  double get grownSize => PosterWallLayout.grownCells * pitch - gap;

  double get radiusSmall => (pitch * 0.09).clamp(8.0, 14.0);
  double get radiusLarge => (pitch * 0.12).clamp(10.0, 18.0);
  double get radiusGrown => (pitch * 0.30).clamp(20.0, 36.0);

  /// 视角倍数只停在这四档
  static const List<double> zoomSteps = <double>[0.5, 0.75, 1, 1.25];
  static const double zoomDefault = 1;
  static const double zoomMin = 0.5;
  static const double zoomMax = 1.25;

  static double snapZoom(double value) {
    if (value.isNaN || value.isInfinite) {
      return zoomDefault;
    }
    double best = zoomSteps.first;
    for (final double step in zoomSteps) {
      if ((step - value).abs() < (best - value).abs()) {
        best = step;
      }
    }
    return best;
  }

  static double stepZoom(double current, int delta) {
    final int index = zoomSteps.indexOf(snapZoom(current));
    return zoomSteps[(index + delta).clamp(0, zoomSteps.length - 1)];
  }

  static PosterWallMetrics forSize(Size size, {double zoom = 1}) {
    // 大卡 = 6 格，块高 = 8 格，所以大卡边长取屏高的 3/4 时块高正好一屏。
    // 窗口矮到浮层让出的可用区装不下 3/4 屏时（低于约 720 高），以可用区为准，
    // 别让大卡压到顶栏和底部控件上。
    // 6 格实际显示 5.95 个格距（扣一道缝），反推格距要除 5.95。
    final double usable =
        size.height -
        PosterWallViewport.defaultInsetTop -
        PosterWallViewport.defaultInsetBottom;
    final double grown = math
        .min(size.height * 0.75, usable)
        .clamp(300.0, 1000.0);
    final double pitch = grown / 5.95 * zoom.clamp(zoomMin, zoomMax);
    return PosterWallMetrics(pitch: pitch, gap: pitch * 0.055);
  }

  @override
  bool operator ==(Object other) =>
      other is PosterWallMetrics && other.pitch == pitch && other.gap == gap;

  @override
  int get hashCode => Object.hash(pitch, gap);
}

/// 海报墙的视口：中间留给大卡的可用区。
class PosterWallViewport {
  const PosterWallViewport({
    required this.size,
    this.insetTop = defaultInsetTop,
    this.insetBottom = defaultInsetBottom,
  });

  /// 顶栏与底部控件让出的高度（[PosterWallMetrics.forSize] 也按它算可用区）。
  static const double defaultInsetTop = 76;
  static const double defaultInsetBottom = 88;

  final Size size;
  final double insetTop;
  final double insetBottom;

  Rect get cardArea => Rect.fromLTWH(
    0,
    insetTop,
    size.width,
    math.max(0, size.height - insetTop - insetBottom),
  );

  Offset get cardCenter => cardArea.center;

  @override
  bool operator ==(Object other) =>
      other is PosterWallViewport &&
      other.size == size &&
      other.insetTop == insetTop &&
      other.insetBottom == insetBottom;

  @override
  int get hashCode => Object.hash(size, insetTop, insetBottom);
}

/// 墙上一格：坐在第几首、块内格子、墙面矩形、是不是放大的那张。
class PosterWallTile {
  const PosterWallTile({
    required this.slot,
    required this.song,
    required this.cells,
    required this.rect,
    required this.grown,
  });

  final PosterWallSlot slot;
  final int song;
  final PosterUnitRect cells;
  final Rect rect;
  final bool grown;
}

/// 一面可以来回拖动的墙：队列循环铺满，当前放大的那一块按重排表摆其余 11 格。
class PosterWallScene {
  PosterWallScene({required this.metrics, required this.songCount, this.grown});

  final PosterWallMetrics metrics;
  final int songCount;
  final PosterWallSlot? grown;

  late final int _blocks = songCount <= 0
      ? 1
      : math.max(1, (songCount / PosterWallLayout.slots).ceil());
  late final int cols = songCount <= 0
      ? 1
      : math.max(1, math.sqrt(_blocks * 2.2 / 1.5).ceil());
  late final int rows = songCount <= 0
      ? 1
      : math.max(1, (_blocks / cols).ceil());

  PosterWallScene withGrown(PosterWallSlot? next) =>
      PosterWallScene(metrics: metrics, songCount: songCount, grown: next);

  /// 第 (bx, by) 块第 [slot] 位坐第几首；空队列返回 null。
  int? songAt(int bx, int by, int slot) {
    if (songCount <= 0) {
      return null;
    }
    final int block = (by % rows) * cols + (bx % cols);
    return (block * PosterWallLayout.slots + slot) % songCount;
  }

  List<PosterUnitRect> rectsOf(int bx, int by) =>
      PosterWallLayout.blockRects(bx, by, grown);

  /// 块内格子换成墙面坐标，宽高已经扣掉缝。
  Rect worldRect(int bx, int by, PosterUnitRect r) {
    final double p = metrics.pitch;
    return Rect.fromLTWH(
      (bx * PosterWallLayout.blockWidth + r.x) * p,
      (by * PosterWallLayout.blockHeight + r.y) * p,
      r.w * p - metrics.gap,
      r.h * p - metrics.gap,
    );
  }

  Rect rectAt(PosterWallSlot p) =>
      worldRect(p.bx, p.by, rectsOf(p.bx, p.by)[p.slot]);

  /// 没有放大卡时这个位子的小格矩形；旧大卡缩回时用。
  Rect plainRectAt(PosterWallSlot p) {
    final List<PosterUnitRect> rects = PosterWallLayout.blockRects(
      p.bx,
      p.by,
      null,
    );
    return worldRect(p.bx, p.by, rects[p.slot]);
  }

  PosterWallTile tileAt(PosterWallSlot p) {
    final PosterUnitRect cells = rectsOf(p.bx, p.by)[p.slot];
    return PosterWallTile(
      slot: p,
      song: songAt(p.bx, p.by, p.slot) ?? -1,
      cells: cells,
      rect: worldRect(p.bx, p.by, cells),
      grown: p == grown,
    );
  }

  /// 视口加两格溢出后覆盖的块范围；只需它就能判断「可见集合有没有变」。
  ({int bx0, int bx1, int by0, int by1}) visibleBounds(
    Offset camera,
    Size viewport,
  ) {
    final double overscan = metrics.pitch * 2;
    return (
      bx0: ((camera.dx - overscan) / metrics.blockWidth).floor(),
      bx1: ((camera.dx + viewport.width + overscan) / metrics.blockWidth)
          .floor(),
      by0: ((camera.dy - overscan) / metrics.blockHeight).floor(),
      by1: ((camera.dy + viewport.height + overscan) / metrics.blockHeight)
          .floor(),
    );
  }

  /// 镜头 [camera] 下要画的格子：屏幕四周各多留两个格距。
  List<PosterWallTile> visibleTiles(Offset camera, Size viewport) {
    if (songCount <= 0) {
      return const <PosterWallTile>[];
    }
    final double overscan = metrics.pitch * 2;
    final int bx0 = ((camera.dx - overscan) / metrics.blockWidth).floor();
    final int bx1 =
        ((camera.dx + viewport.width + overscan) / metrics.blockWidth).floor();
    final int by0 = ((camera.dy - overscan) / metrics.blockHeight).floor();
    final int by1 =
        ((camera.dy + viewport.height + overscan) / metrics.blockHeight)
            .floor();
    final List<PosterWallTile> out = <PosterWallTile>[];
    for (int by = by0; by <= by1; by += 1) {
      for (int bx = bx0; bx <= bx1; bx += 1) {
        final List<PosterUnitRect> rects = rectsOf(bx, by);
        for (int slot = 0; slot < PosterWallLayout.slots; slot += 1) {
          final int? song = songAt(bx, by, slot);
          if (song == null) {
            continue;
          }
          final Rect rect = worldRect(bx, by, rects[slot]);
          if (rect.right < camera.dx - overscan ||
              rect.left > camera.dx + viewport.width + overscan ||
              rect.bottom < camera.dy - overscan ||
              rect.top > camera.dy + viewport.height + overscan) {
            continue;
          }
          out.add(
            PosterWallTile(
              slot: PosterWallSlot(bx, by, slot),
              song: song,
              cells: rects[slot],
              rect: rect,
              grown: grown == PosterWallSlot(bx, by, slot),
            ),
          );
        }
      }
    }
    return out;
  }

  /// 第 [song] 首离 [screen] 最近的一份。
  ///
  /// 普通墙按重复单元精确找：同一首每隔 [cols] 块 / [rows] 块出现一次，
  /// 块里的版式随块坐标换模板，所以对单元里每个坐这首歌的位取最近的那份。
  PosterWallSlot? nearestCopy(int song, Offset camera, Offset screen) {
    if (songCount <= 0 || song < 0 || song >= songCount) {
      return null;
    }
    final double wx = camera.dx + screen.dx;
    final double wy = camera.dy + screen.dy;
    final double unitW = cols * metrics.blockWidth;
    final double unitH = rows * metrics.blockHeight;
    final int unitSlots = cols * rows * PosterWallLayout.slots;
    PosterWallSlot? best;
    double bestDistance = double.infinity;
    for (int index = song; index < unitSlots; index += songCount) {
      final int block = index ~/ PosterWallLayout.slots;
      final int slot = index % PosterWallLayout.slots;
      final int c = block % cols;
      final int r = block ~/ cols;
      final int m0 = ((wx - c * metrics.blockWidth) / unitW).floor();
      final int k0 = ((wy - r * metrics.blockHeight) / unitH).floor();
      for (int dk = -1; dk <= 1; dk += 1) {
        for (int dm = -1; dm <= 1; dm += 1) {
          final int bx = c + (m0 + dm) * cols;
          final int by = r + (k0 + dk) * rows;
          final Rect rect = rectAt(PosterWallSlot(bx, by, slot));
          final double distance =
              (rect.center - Offset(wx, wy)).distanceSquared;
          if (distance < bestDistance) {
            bestDistance = distance;
            best = PosterWallSlot(bx, by, slot);
          }
        }
      }
    }
    return best;
  }

  /// 把 [p] 居中到可用区时镜头该去的位置。
  Offset centerTarget(PosterWallSlot p, PosterWallViewport viewport) {
    final Rect rect = rectAt(p);
    final Rect area = viewport.cardArea;
    return Offset(
      rect.center.dx - area.center.dx,
      rect.center.dy - area.center.dy,
    );
  }

  /// 首次打开时的镜头：正在播放的那首居中；队列为空时对准第一块。
  Offset initialCamera(int currentIndex, PosterWallViewport viewport) {
    if (songCount <= 0) {
      return const Offset(0, 0);
    }
    final PosterWallSlot? copy = nearestCopy(
      currentIndex.clamp(0, songCount - 1),
      Offset.zero,
      viewport.cardCenter,
    );
    if (copy != null) {
      return centerTarget(copy, viewport);
    }
    return Offset(-metrics.pitch * 2, -metrics.pitch * 2);
  }
}

/// 墙面镜头：拖动、甩动惯性、弹簧居中。
///
/// 不依赖 Flutter 的动画系统，页面每帧把 [step] 的结果画出来。
class PosterWallCamera {
  Offset _position = Offset.zero;
  Offset _target = Offset.zero;
  Offset _velocity = Offset.zero;
  bool _hasTarget = false;

  Offset get position => _position;
  Offset? get target => _hasTarget ? _target : null;
  bool get isMoving =>
      _hasTarget || _velocity.distanceSquared > _stopSpeed * _stopSpeed;

  static const double _stopSpeed = 8;
  static const double _springOmega = 14;

  /// 单帧最大位移：切歌跨块时目标可能在一千多像素外，指数收敛第一帧会窜出
  /// 两成；限住这一步，起步仍然立刻可见，又不会「跳」一下。
  static const double _maxStep = 160;

  void snapTo(Offset next) {
    _position = next;
    _target = next;
    _hasTarget = false;
    _velocity = Offset.zero;
  }

  void animateTo(Offset next) {
    _target = next;
    _hasTarget = true;
    _velocity = Offset.zero;
  }

  void beginDrag() {
    _hasTarget = false;
    _velocity = Offset.zero;
  }

  void dragTo(Offset next) {
    _position = next;
  }

  void fling(Offset velocity) {
    _hasTarget = false;
    _velocity = velocity;
  }

  /// 推进 [dt] 秒；返回这一帧是否移动过。
  bool step(double dt) {
    if (dt <= 0) {
      return false;
    }
    if (_hasTarget) {
      // 指数收敛：起步就有位移（临界阻尼的前两帧几乎不动，看着就是「顿一下」），
      // 但单帧限幅，远距离不会第一帧窜出去。
      final Offset delta = _target - _position;
      if (delta.distance < 0.5) {
        _position = _target;
        _velocity = Offset.zero;
        _hasTarget = false;
        return true;
      }
      final double keep = math.exp(-_springOmega * dt);
      Offset step = delta * (1 - keep);
      if (step.distance > _maxStep) {
        step = step * (_maxStep / step.distance);
      }
      _position += step;
      return true;
    }
    if (_velocity.distanceSquared > _stopSpeed * _stopSpeed) {
      _position += _velocity * dt;
      _velocity *= math.exp(-4.2 * dt);
      return true;
    }
    return false;
  }
}
