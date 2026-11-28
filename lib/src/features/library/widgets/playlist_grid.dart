import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import '../../../common/scroll/smooth_scroll.dart';
import '../../../common/widgets/album_cover.dart';
import 'cover_flight.dart';
import '../../../rust/api/model.dart';
import '../../player/player_bar.dart';
import '../../../theme/tokens.dart';

/// 歌单卡片上的操作。
enum PlaylistAction { rename, delete }

/// 歌单网格：封面占位 + 名称 + 曲目数 / 更新时间 + 操作菜单。
class PlaylistGridView extends StatelessWidget {
  const PlaylistGridView({
    super.key,
    required this.playlists,
    required this.onOpen,
    required this.onAction,
    this.storageKey,
    this.coverPathOf,
    this.flyingTag,
  });

  final List<Playlist> playlists;

  /// 点开歌单时把封面矩形一起带出去：详情头部按它当飞行起点
  final void Function(Playlist playlist, Rect coverRect, Rect? viewport) onOpen;
  final void Function(Playlist playlist, PlaylistAction action) onAction;
  final Key? storageKey;

  /// 当前应该显示的封面（自定义优先）。
  ///
  /// 歌单自己的 `coverPath` 是「最新加入那首歌」的封面，不含用户自定义的
  /// 那张；这条回调让列表与详情用同一套取值逻辑。为空时退回 `coverPath`。
  final String? Function(Playlist playlist)? coverPathOf;

  /// 正在飞的那张封面（见 [playlistCoverTag]）：对应的卡片先把自己藏起来
  final Object? flyingTag;

  @override
  Widget build(BuildContext context) {
    return SmoothScroll(
      builder: (BuildContext context, ScrollController controller) =>
          GridView.builder(
            key: storageKey,
            controller: controller,
            padding: const EdgeInsets.only(
              top: Spacing.xs,
              // 同上：滚到底时最后一行停在播放岛上方
              bottom: PlayerBar.occupiedHeight + 8,
            ),
            // 歌单不是封面墙：一条一条铺满整宽（以前 340 宽，1280 的窗口里只占 1/3，
            // 右侧空出大片，读起来像散落的卡片）。单列 + 固定行高的长条更像列表
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 1,
              mainAxisExtent: 92,
              mainAxisSpacing: 12,
            ),
            itemCount: playlists.length,
            itemBuilder: (BuildContext context, int index) {
              final Playlist playlist = playlists[index];
              return _PlaylistCard(
                playlist: playlist,
                coverPath: coverPathOf?.call(playlist) ?? playlist.coverPath,
                hidden: flyingTag == playlistCoverTag(playlist.id.toInt()),
                onOpen: (Rect coverRect, Rect? viewport) =>
                    onOpen(playlist, coverRect, viewport),
                onAction: (PlaylistAction action) => onAction(playlist, action),
              );
            },
          ),
    );
  }
}

class _PlaylistCard extends StatefulWidget {
  const _PlaylistCard({
    required this.playlist,
    required this.coverPath,
    required this.hidden,
    required this.onOpen,
    required this.onAction,
  });

  final Playlist playlist;
  final String? coverPath;

  /// 这张的封面正在飞行中：先让位给飞行层
  final bool hidden;
  final void Function(Rect coverRect, Rect? viewport) onOpen;
  final ValueChanged<PlaylistAction> onAction;

  @override
  State<_PlaylistCard> createState() => _PlaylistCardState();
}

class _PlaylistCardState extends State<_PlaylistCard> {
  /// 封面：点开时按它量出飞行动画的起点
  ///
  /// 放 State 里：放在 widget 字段上的话每次 rebuild 都换一个 key，整棵封面
  /// 子树连同图片订阅一起重建。
  final GlobalKey _coverKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String? coverPath = widget.coverPath;
    final Playlist playlist = widget.playlist;

    return Material(
      color: scheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.xl),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: InkWell(
        onTap: () => widget.onOpen(
          rectOfKey(_coverKey) ?? Rect.zero,
          scrollViewportOf(context),
        ),
        hoverColor: scheme.surfaceContainerHigh,
        child: Padding(
          // 卡片外框是 Radii.xl（40），左内边距跟着放大到 16：外圆角越大，
          // 贴着左缘的封面越容易被弧线「切」进去，靠左 12 看着是往左歪的
          padding: const EdgeInsets.fromLTRB(
            Spacing.md,
            Spacing.sm,
            Spacing.xs,
            Spacing.sm,
          ),
          child: Row(
            children: <Widget>[
              // 歌单自己没有封面图：拿最新加入那首歌的（由仓储一次查出来），
              // 一首都没封面时才退回歌单图标
              if (coverPath != null && coverPath.isNotEmpty)
                CoverFlightTarget(
                  key: _coverKey,
                  hidden: widget.hidden,
                  child: AlbumCover(
                    path: coverPath,
                    size: 56,
                    radius: Radii.md,
                  ),
                )
              else
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer,
                    // 40 外框 - 16 内边距 = 24，内外圆角才平行
                    borderRadius: BorderRadius.circular(Radii.md),
                  ),
                  child: Icon(
                    Icons.queue_music,
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${playlist.trackCount} 首 · 更新于 '
                      '${formatPlaylistUpdated(playlist.updatedAt)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              // 两个动作直接摆出来：歌单卡片就这两个操作，藏在三点菜单里
              // 等于多点两下（菜单项本身也只是一行字）
              IconButton(
                key: ValueKey<String>('playlist-rename-${playlist.name}'),
                tooltip: '重命名歌单',
                onPressed: () => widget.onAction(PlaylistAction.rename),
                icon: Icon(
                  Icons.edit_outlined,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              IconButton(
                key: ValueKey<String>('playlist-delete-${playlist.name}'),
                tooltip: '删除歌单',
                onPressed: () => widget.onAction(PlaylistAction.delete),
                icon: Icon(
                  Icons.delete_outline,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Unix 秒 → `M月d日`（跨年时带年份）。
String formatPlaylistUpdated(PlatformInt64 timestamp) {
  final DateTime date = DateTime.fromMillisecondsSinceEpoch(
    timestamp.toInt() * 1000,
  );
  final DateTime now = DateTime.now();
  if (date.year == now.year) {
    return '${date.month}月${date.day}日';
  }
  return '${date.year}年${date.month}月${date.day}日';
}
