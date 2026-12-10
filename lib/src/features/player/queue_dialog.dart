import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../common/formatters/duration.dart';
import '../../common/widgets/playing_bars.dart';
import '../../common/widgets/quick_drag.dart';
import '../../common/scroll/smooth_scroll.dart';
import '../../common/widgets/album_cover.dart';
import '../../rust/api/model.dart';
import '../library/library_sort.dart';
import 'playback_queue.dart';
import '../../theme/tokens.dart';

/// 播放队列面板：查看即将播放的曲目，直接跳播。打开时自动定位到当前曲目。
///
/// 面板直接读写传入的 [queue]：移除 / 清空立即生效，[onChanged] 让页面
/// 同步播放状态（移除当前曲目时切到下一首，清空时停下）。
Future<void> showPlaybackQueueDialog(
  BuildContext context, {
  required PlaybackQueue queue,
  required Future<void> Function() onChanged,
  VoidCallback? onOpenPosterWall,
  ValueListenable<bool>? playingListenable,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext context) => _PlaybackQueueDialog(
      queue: queue,
      onChanged: onChanged,
      onOpenPosterWall: onOpenPosterWall,
      playingListenable: playingListenable,
    ),
  );
}

class _PlaybackQueueDialog extends StatefulWidget {
  const _PlaybackQueueDialog({
    required this.queue,
    required this.onChanged,
    this.onOpenPosterWall,
    this.playingListenable,
  });

  final PlaybackQueue queue;
  final Future<void> Function() onChanged;
  final VoidCallback? onOpenPosterWall;

  /// 播放态：面板开着时按空格暂停，柱子也得跟着停住。
  final ValueListenable<bool>? playingListenable;

  @override
  State<_PlaybackQueueDialog> createState() => _PlaybackQueueDialogState();
}

class _PlaybackQueueDialogState extends State<_PlaybackQueueDialog> {
  /// 行高：列表用 itemExtent 固定，滚动定位才能直接算出位置。
  ///
  /// 之前只按 72 估算、实际 ListTile 被主题的 compact 密度压到 64，
  /// 长队列里越算越偏，当前曲目会滚到可视区外面。
  static const double _itemExtent = 72;

  /// 列表上下各留的 padding
  static const double _listPadding = 4;

  final SmoothScrollController _scroll = SmoothScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrent());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// 打开面板时定位到当前曲目；队列很长时不用手动找。
  void _scrollToCurrent({bool animate = false}) {
    if (!_scroll.hasClients) {
      return;
    }
    final int index = widget.queue.index;
    if (index < 0) {
      return;
    }
    final ScrollPosition position = _scroll.position;
    final double rowTop = _listPadding + index * _itemExtent;
    // 当前曲目放到可视区中间，首尾会被夹到列表两端
    final double target =
        (rowTop - (position.viewportDimension - _itemExtent) / 2).clamp(
          0.0,
          position.maxScrollExtent,
        );
    if (animate) {
      unawaited(
        _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        ),
      );
    } else {
      _scroll.jumpTo(target);
    }
  }

  /// 拖拽用的稳定 key：路径 + 同名第几次（队列允许同一首出现多次）
  String _slotKey(List<Track> tracks, int index) {
    final String path = tracks[index].path;
    int ordinal = 0;
    for (int i = 0; i < index; i += 1) {
      if (tracks[i].path == path) {
        ordinal += 1;
      }
    }
    return '$path#$ordinal';
  }

  Future<void> _removeAt(int index) async {
    final bool wasCurrent = widget.queue.removeAt(index);
    setState(() {});
    await widget.onChanged();
    if (!mounted) {
      return;
    }
    if (wasCurrent) {
      _scrollToCurrent(animate: true);
    }
  }

  Future<void> _clear() async {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清空播放队列？'),
        content: const Text('队列里的曲目不会被删除，只是不再排队。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    widget.queue.clear();
    setState(() {});
    await widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<Track> tracks = widget.queue.tracks;
    final int currentIndex = widget.queue.index;

    return AlertDialog(
      key: const ValueKey<String>('queue-dialog'),
      // 子节点不允许画到 28px 圆角外面（主题里也统一设了，这里显式写明意图）
      clipBehavior: Clip.antiAlias,
      titlePadding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.md,
        Spacing.sm,
        Spacing.xs,
      ),
      contentPadding: const EdgeInsets.only(bottom: Spacing.xs),
      title: Row(
        children: <Widget>[
          const Icon(Icons.queue_music, size: 22),
          const SizedBox(width: Spacing.sm),
          const Expanded(child: Text('播放队列')),
          if (widget.onOpenPosterWall != null)
            IconButton(
              key: const ValueKey<String>('queue-open-poster-wall'),
              tooltip: '海报墙',
              onPressed: tracks.isEmpty
                  ? null
                  : () {
                      Navigator.of(context).pop();
                      widget.onOpenPosterWall!();
                    },
              icon: const Icon(Icons.grid_view_rounded, size: 20),
            ),
          IconButton(
            tooltip: '清空队列',
            onPressed: tracks.isEmpty ? null : () => unawaited(_clear()),
            icon: const Icon(Icons.delete_sweep_outlined, size: 20),
          ),
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 420,
        // ListTile 的悬停 / 水波纹都画在最近的 Material 上。这里给列表一层
        // 自己的透明 Material，墨迹只会落在列表区域内，不会跑到标题或圆角外。
        child: Material(
          type: MaterialType.transparency,
          child: tracks.isEmpty
              ? Center(
                  child: Text(
                    '队列还是空的，先从曲库播放一首',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              : Scrollbar(
                  controller: _scroll,
                  child: ReorderableListView.builder(
                    scrollController: _scroll,
                    // 行高固定，_scrollToCurrent 才能算出准确位置
                    itemExtent: _itemExtent,
                    // 左右各留 8：选中色块才不会顶到弹窗两侧、被 28 圆角切掉
                    padding: const EdgeInsets.fromLTRB(
                      8,
                      _listPadding,
                      8,
                      _listPadding,
                    ),
                    itemCount: tracks.length,
                    buildDefaultDragHandles: false,
                    // newIndex 已扣掉被取走的那一行，直接交给队列
                    onReorderItem: (int from, int to) {
                      setState(() => widget.queue.move(from, to));
                      unawaited(widget.onChanged());
                    },
                    proxyDecorator:
                        (
                          Widget child,
                          int index,
                          Animation<double> animation,
                        ) => Material(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(Radii.md),
                          child: child,
                        ),
                    itemBuilder: (BuildContext context, int index) {
                      final Track track = tracks[index];
                      final bool current = index == currentIndex;
                      // 选中底色用 DecoratedBox 自己画，不用 selectedTileColor：
                      // 后者是画在 Material 上的墨迹，位置依赖 Material 坐标系，
                      // 曾出现高亮跑到弹窗左上角、露出直角方块的问题。
                      return KeyedSubtree(
                        key: ValueKey<String>(
                          'queue-slot-${_slotKey(tracks, index)}',
                        ),
                        child: Material(
                          // 选中底用次色容器（另一组色相），与主色的播放键 /
                          // 图标错开，整屏不至于只有一个颜色
                          color: current
                              ? scheme.secondaryContainer.withValues(alpha: 0.7)
                              : Colors.transparent,
                          // 通栏直角色块在圆角弹窗里很扎眼
                          borderRadius: BorderRadius.circular(Radii.md),
                          child: InkWell(
                            key: ValueKey<String>('queue-item-$index'),
                            borderRadius: BorderRadius.circular(Radii.md),
                            hoverColor: scheme.surfaceContainerHigh,
                            onTap: current
                                ? null
                                : () {
                                    Navigator.of(context).pop();
                                    widget.queue.jumpTo(index);
                                    unawaited(widget.onChanged());
                                  },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: Spacing.sm,
                              ),
                              child: Row(
                                children: <Widget>[
                                  // 序号这一格同时是长按把手：按住它就拎起这一行，
                                  // 行尾原来那枚六点不再占位置
                                  QuickDragStartListener(
                                    index: index,
                                    child: MouseRegion(
                                      cursor: SystemMouseCursors.grab,
                                      child: SizedBox(
                                        width: 24,
                                        child: Center(
                                          child: current
                                              ? PlayingBars(
                                                  size: 18,
                                                  color: scheme.primary,
                                                  playingListenable:
                                                      widget.playingListenable,
                                                )
                                              : Text(
                                                  '${index + 1}',
                                                  textAlign: TextAlign.center,
                                                  style: theme
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                        color: scheme
                                                            .onSurfaceVariant,
                                                      ),
                                                ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Spacing.xs),
                                  AlbumCover(
                                    path: track.coverPath,
                                    size: 44,
                                    radius: 12,
                                    playing: current,
                                  ),
                                  const SizedBox(width: Spacing.sm),
                                  // 标题 + 艺术家两行，与歌曲列表同一种排法
                                  Expanded(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Text(
                                          track.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodyMedium
                                              ?.copyWith(
                                                color: current
                                                    ? scheme.primary
                                                    : null,
                                              ),
                                        ),
                                        Text(
                                          trackArtist(track),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: Spacing.sm),
                                  Text(
                                    formatDuration(track.durationSecs),
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                      fontFeatures: const <FontFeature>[
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: Spacing.sm),
                                  IconButton(
                                    tooltip: '从队列移除',
                                    onPressed: () =>
                                        unawaited(_removeAt(index)),
                                    iconSize: 18,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 36,
                                      height: 36,
                                    ),
                                    padding: EdgeInsets.zero,
                                    icon: Icon(
                                      Icons.close,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ),
    );
  }
}
