import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// 长按开始拖动，但比系统默认的 500ms 短一点（340ms）。
///
/// 曲库列表与播放队列都拿它当「长按行首序号就拎起来」的把手：序号那一格
/// 只有二十几像素宽，按住半秒才有反应会让人以为没点上；340ms 既跟手，
/// 又不至于像点击那样误触。
///
/// 直接用 [ReorderableDelayedDragStartListener] 不行——它把
/// `kLongPressTimeout` 写死了，没有 delay 参数，只能自己换掉它用的识别器。
class QuickDragStartListener extends ReorderableDragStartListener {
  const QuickDragStartListener({
    super.key,
    required super.index,
    required super.child,
  });

  /// 按住多久开始拖
  static const Duration delay = Duration(milliseconds: 340);

  @override
  MultiDragGestureRecognizer createRecognizer() =>
      DelayedMultiDragGestureRecognizer(delay: delay);
}
