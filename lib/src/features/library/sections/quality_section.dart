part of '../library_page.dart';

/// 音质分档与某一档的曲目子界面。
///
/// 评级是派生量（不落库），分档结果与统计都按 `_tracks` 的对象身份缓存：
/// 切主题、开关侧栏这类重建不该重算一遍全库。
extension _QualitySection on _LibraryPageState {
  Map<AudioQuality, List<Track>> get _tracksByQuality {
    if (identical(_qualityBucketsSource, _tracks) && _qualityBuckets != null) {
      return _qualityBuckets!;
    }
    final Map<AudioQuality, List<Track>> buckets = <AudioQuality, List<Track>>{
      for (final AudioQuality quality in AudioQuality.values)
        quality: <Track>[],
    };
    for (final Track track in _tracks) {
      buckets[audioQualityOf(track)]!.add(track);
    }
    _qualityBuckets = buckets;
    _qualityBucketsSource = _tracks;
    return buckets;
  }

  QualityBreakdown get _qualityBreakdown {
    if (identical(_qualityBreakdownSource, _tracks) &&
        _qualityBreakdownCache != null) {
      return _qualityBreakdownCache!;
    }
    final QualityBreakdown breakdown = QualityBreakdown.of(_tracks);
    _qualityBreakdownCache = breakdown;
    _qualityBreakdownSource = _tracks;
    return breakdown;
  }

  /// 点扇形或图例：打开这一档的曲目子界面。
  ///
  /// 以前是「切到音乐分区 + 挂一枚筛选胶囊」，会把整个音乐页占住、只能点 ×
  /// 恢复，跟「看某一档的东西」这个诉求不匹配。
  void _openQualityDetail(AudioQuality quality) {
    _update(() => _qualityDetail = quality);
    // 控制器是共用的：上一个档位滚到哪，这一个不该从那儿接着看
    _resetDetailScroll(_qualityDetailScroll);
  }

  /// 音质子界面：标题行 + 这一档的全部曲目。
  ///
  /// 与听歌统计同一套「分区内切换」：侧栏与播放岛都不动，返回只换内容。
  Widget _buildQualityDetail(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final AudioQuality quality = _qualityDetail!;
    final List<Track> all = _tracksByQuality[quality]!;
    // 常驻搜索框在这个子页里搜的就是曲目：与收藏 / 历史同一套就地过滤
    final List<Track> tracks = _filterTracks(all);
    final bool searching = _query.isNotEmpty;
    final int total = _tracks.length;
    final String percent = total == 0
        ? '0%'
        : '${(all.length * 100 / total).toStringAsFixed(1)}%';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            IconButton(
              key: const ValueKey<String>('quality-detail-back'),
              onPressed: () => _update(() => _qualityDetail = null),
              tooltip: '返回音乐库',
              icon: const Icon(Icons.arrow_back),
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: Spacing.xxs),
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: sliceColor(scheme, quality),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Text(
              '${qualityLabel(quality)} · ${qualityCaption(quality)}',
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            _buildSelectionHeaderSlot(context),
            FilledButton.tonalIcon(
              style: _headerButtonStyle(),
              onPressed: tracks.isEmpty
                  ? null
                  : () => unawaited(_playAll(tracks)),
              icon: const Icon(Icons.play_arrow),
              label: const Text('播放全部'),
            ),
            const SizedBox(width: Spacing.xs),
            _buildSelectionToggle(context),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          searching
              ? '找到 ${tracks.length} 首'
              : '${all.length} 首 · 占全库 $percent',
          style: theme.textTheme.bodyLarge?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Expanded(
          child: tracks.isEmpty
              ? EmptyState(
                  icon: searching ? Icons.search_off : Icons.tune,
                  title: searching ? '没有找到匹配的音乐' : '这一档没有歌曲',
                  message: searching
                      ? '这一档里没有标题、艺术家或专辑包含「$_query」的曲目。'
                      : '整个曲库里没有 ${qualityLabel(quality)} '
                            '（${qualityCaption(quality)}）的曲目。',
                  action: searching
                      ? TextButton(
                          onPressed: _clearSearch,
                          child: const Text('清除搜索'),
                        )
                      : null,
                )
              : TrackListView(
                  key: ValueKey<String>('quality-detail-${quality.name}'),
                  controller: _qualityDetailScroll,
                  tracks: tracks,
                  storageKey: PageStorageKey<String>(
                    'tracks:quality-${quality.name}',
                  ),
                  playingPath: _currentTrack?.path,
                  playingListenable: _playingNotifier,
                  flashPath: _flashTrackPath,
                  onPlay: (Track track) => unawaited(_playFrom(tracks, track)),
                  onOpenAlbum: _openAlbumOf,
                  favoritePaths: _favoritePaths,
                  onToggleFavorite: (Track track) =>
                      unawaited(_toggleFavorite(track)),
                  onContextAction: (Track track, TrackContextAction action) =>
                      _onTrackContext(tracks, track, action),
                  selectionMode: _selectionMode,
                  onSelectAll: _selectionMode ? _toggleSelectAll : null,
                  selectionAllFavored: _selectionAllFavored,
                  selectedPaths: _selectedPaths,
                  onSelect:
                      (
                        Track track, {
                        required bool toggle,
                        required bool range,
                      }) => _onTrackSelect(
                        tracks,
                        track,
                        toggle: toggle,
                        range: range,
                      ),
                ),
        ),
      ],
    );
  }
}
