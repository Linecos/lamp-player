import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/features/player/poster_wall_geometry.dart';
import 'package:lamp_player/src/features/player/poster_wall_layout.dart';

void _expectCoversBlock(List<PosterUnitRect> rects, {String? reason}) {
  final List<int> cells = List<int>.filled(96, 0);
  for (final PosterUnitRect r in rects) {
    expect(r.x, greaterThanOrEqualTo(0), reason: reason);
    expect(r.y, greaterThanOrEqualTo(0), reason: reason);
    expect(r.right, lessThanOrEqualTo(12), reason: reason);
    expect(r.bottom, lessThanOrEqualTo(8), reason: reason);
    for (int y = r.y; y < r.bottom; y += 1) {
      for (int x = r.x; x < r.right; x += 1) {
        cells[y * 12 + x] += 1;
      }
    }
  }
  expect(cells.every((int v) => v == 1), isTrue, reason: reason);
}

void main() {
  test('四个模板都正好铺满 12×8', () {
    expect(PosterWallLayout.templates, hasLength(4));
    for (int i = 0; i < PosterWallLayout.templates.length; i += 1) {
      expect(
        PosterWallLayout.templates[i],
        hasLength(12),
        reason: '模板 $i 应该有 12 个位',
      );
      _expectCoversBlock(PosterWallLayout.templates[i], reason: '模板 $i 没有正好铺满');
    }
  });

  test('192 种放大重排都铺满、且放大位是 6×6', () {
    expect(kPosterWallReflowPacked, hasLength(192));
    for (int t = 0; t < 4; t += 1) {
      for (int m = 0; m < 4; m += 1) {
        for (int s = 0; s < 12; s += 1) {
          final List<PosterUnitRect> rects = PosterWallLayout.reflowedRects(
            t,
            m,
            s,
          );
          _expectCoversBlock(rects, reason: '$t.$m.$s 没有铺满');
          final PosterUnitRect grown = rects[s];
          expect(grown.w, 6, reason: '$t.$m.$s 放大位不是 6 格宽');
          expect(grown.h, 6, reason: '$t.$m.$s 放大位不是 6 格高');
          expect(grown.x.isEven, isTrue);
          expect(grown.y.isEven, isTrue);
        }
      }
    }
  });

  test('同一首歌在重复单元里循环，负块坐标也成立', () {
    final PosterWallScene scene = PosterWallScene(
      metrics: const PosterWallMetrics(pitch: 100, gap: 5),
      songCount: 13,
    );
    expect(scene.songAt(0, 0, 0), 0);
    expect(scene.songAt(0, 0, 11), 11);
    expect(scene.songAt(1, 0, 0), 12);
    expect(scene.songAt(1, 0, 1), 0);
    expect(scene.songAt(-1, 0, 0), scene.songAt(scene.cols - 1, 0, 0));
    expect(scene.songAt(0, -1, 0), scene.songAt(0, scene.rows - 1, 0));
  });

  test('可见格子只取视口附近，放大的那张是 6×6', () {
    const PosterWallMetrics metrics = PosterWallMetrics(pitch: 100, gap: 5);
    final PosterWallScene scene = PosterWallScene(
      metrics: metrics,
      songCount: 24,
    );
    final List<PosterWallTile> tiles = scene.visibleTiles(
      Offset.zero,
      const Size(900, 700),
    );
    expect(tiles, isNotEmpty);
    expect(tiles.every((PosterWallTile t) => t.rect.width > 0), isTrue);

    final PosterWallSlot slot = PosterWallSlot(0, 0, 0);
    final PosterWallScene grown = scene.withGrown(slot);
    final PosterWallTile tile = grown.tileAt(slot);
    expect(tile.grown, isTrue);
    expect(tile.rect.width, closeTo(6 * 100 - 5, 0.01));
    expect(tile.rect.height, closeTo(6 * 100 - 5, 0.01));
  });

  test('定位会找到离屏幕最近的一份并把它居中', () {
    const PosterWallViewport viewport = PosterWallViewport(
      size: Size(900, 700),
    );
    final PosterWallScene scene = PosterWallScene(
      metrics: PosterWallMetrics.forSize(viewport.size),
      songCount: 118,
    );
    final Offset camera = Offset(-scene.metrics.blockWidth * 2, 0);
    final PosterWallSlot? copy = scene.nearestCopy(
      37,
      camera,
      viewport.cardCenter,
    );
    expect(copy, isNotNull);
    final Offset target = scene.centerTarget(copy!, viewport);
    final Rect rect = scene.rectAt(copy);
    expect(rect.center.dx - target.dx, closeTo(viewport.cardCenter.dx, 0.01));
    expect(rect.center.dy - target.dy, closeTo(viewport.cardCenter.dy, 0.01));
  });

  test('视角只停在四档，滚轮一档一档跳', () {
    expect(PosterWallMetrics.snapZoom(0.6), 0.5);
    expect(PosterWallMetrics.snapZoom(0.9), 1);
    expect(PosterWallMetrics.snapZoom(1.2), 1.25);
    expect(PosterWallMetrics.stepZoom(1, 1), 1.25);
    expect(PosterWallMetrics.stepZoom(1, -1), 0.75);
    expect(PosterWallMetrics.stepZoom(0.5, -1), 0.5);
    expect(PosterWallMetrics.stepZoom(1.25, 1), 1.25);
  });

  test('镜头弹簧能到目标，甩动会衰减停下', () {
    final PosterWallCamera camera = PosterWallCamera();
    camera.animateTo(const Offset(120, -80));
    for (int i = 0; i < 120; i += 1) {
      camera.step(1 / 60);
    }
    expect(camera.position.dx, closeTo(120, 0.6));
    expect(camera.position.dy, closeTo(-80, 0.6));
    expect(camera.isMoving, isFalse);

    camera.fling(const Offset(900, 0));
    for (int i = 0; i < 180; i += 1) {
      camera.step(1 / 60);
    }
    expect(camera.isMoving, isFalse);
    expect(camera.position.dx, greaterThan(120));
  });

  test('入场波从屏幕左上角起，越靠右下越晚', () {
    const Offset camera = Offset.zero;
    const double pitch = 40;

    final double topLeft = PosterWallEntrance.delayFor(
      const Rect.fromLTWH(0, 0, 40, 40),
      camera,
      pitch,
    );
    final double middle = PosterWallEntrance.delayFor(
      const Rect.fromLTWH(200, 120, 40, 40),
      camera,
      pitch,
    );
    final double bottomRight = PosterWallEntrance.delayFor(
      const Rect.fromLTWH(1600, 900, 40, 40),
      camera,
      pitch,
    );

    expect(topLeft, 0);
    expect(middle, closeTo(8 * PosterWallEntrance.stepDelay, 1e-9));
    expect(bottomRight, greaterThan(middle));
    expect(bottomRight, PosterWallEntrance.maxDelay);

    // 单格动画时长固定：延迟前为 0，落定后为 1，中途已经明显出现。
    expect(PosterWallEntrance.progress(0), 0);
    expect(PosterWallEntrance.progress(0.2), greaterThan(0.4));
    expect(PosterWallEntrance.progress(PosterWallEntrance.landDuration), 1);
    expect(
      PosterWallEntrance.total,
      PosterWallEntrance.maxDelay + PosterWallEntrance.landDuration,
    );
  });
}
