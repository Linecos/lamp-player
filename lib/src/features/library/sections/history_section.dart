part of '../library_page.dart';

/// 历史分区
///
/// 从 `_LibraryPageState` 拆出，仍直接读写页面状态：这一轮只做文件切分。
extension _HistorySection on _LibraryPageState {
  /* -------------------------------------------------------------- 历史 */

  Future<void> _loadHistory() async {
    if (_historyLoading) {
      return;
    }
    _update(() {
      _historyLoading = true;
      _historyError = null;
    });
    try {
      final List<Track> tracks = await _repository.loadRecentTracks(limit: 100);
      if (!mounted) {
        return;
      }
      _update(() {
        _historyTracks = tracks;
        _historyLoading = false;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      _update(() {
        _historyError = error;
        _historyLoading = false;
      });
    }
  }

  Future<void> _clearHistory() async {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清空播放历史？'),
        content: const Text('只清空「最近播放」列表；听歌统计与常听排行不受影响。'),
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
    try {
      // 后端只删最近播放列表：次数在 play_totals、时长在 play_sessions，
      // 排行与统计不会跟着变小
      await _repository.clearHistory();
      if (!mounted) {
        return;
      }
      _update(() => _historyTracks = const <Track>[]);
      _showMessage('播放历史已清空');
    } catch (error) {
      if (!mounted) {
        return;
      }
      _showMessage('清空失败：${ErrorRetry.describe(error)}');
    }
  }

  Widget _buildHistorySection(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<Track> visible = _filterTracks(_historyTracks);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '历史',
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            _buildSelectionHeaderSlot(context),
            FilledButton.tonalIcon(
              style: _headerButtonStyle(),
              onPressed: visible.isEmpty
                  ? null
                  : () => unawaited(_playAll(visible)),
              icon: const Icon(Icons.play_arrow),
              label: const Text('播放全部'),
            ),
            const SizedBox(width: Spacing.xs),
            _buildSelectionToggle(context),
            // 三颗按钮统一 8，与其它分区标题行同一个节奏；「清空历史」是破坏性
            // 操作，靠红色文字区分。也不能再塞弹性占位——标题行里未多选时已经
            // 有一个，两个弹性段会把按钮组平分成居中
            const SizedBox(width: Spacing.xs),
            OutlinedButton.icon(
              style: _headerButtonStyle().copyWith(
                foregroundColor: WidgetStatePropertyAll<Color>(scheme.error),
              ),
              onPressed: _historyTracks.isEmpty
                  ? null
                  : () => unawaited(_clearHistory()),
              icon: const Icon(Icons.delete_sweep_outlined),
              label: const Text('清空历史'),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          _query.isEmpty
              ? '${_historyTracks.length} 条播放记录'
              : '找到 ${visible.length} 条播放记录',
          style: theme.textTheme.bodyLarge?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Expanded(child: _buildHistoryBody(context, visible)),
      ],
    );
  }

  Widget _buildHistoryBody(BuildContext context, List<Track> visible) {
    if (_historyLoading && _historyTracks.isEmpty) {
      return const LoadingState(message: '正在读取播放历史…');
    }
    if (_historyError != null) {
      return ErrorRetry(
        error: _historyError!,
        title: '播放历史读取失败',
        onRetry: () => unawaited(_loadHistory()),
      );
    }
    if (_historyTracks.isEmpty) {
      return EmptyState(
        icon: Icons.history,
        title: '还没有播放记录',
        message: '播放过的曲目会按最近播放排在这里，方便接着上次继续听。',
        action: FilledButton.tonal(
          onPressed: () => _selectSection(LibrarySection.music),
          child: const Text('去曲库看看'),
        ),
      );
    }
    if (visible.isEmpty) {
      return _searchEmptyState('没有找到匹配的记录');
    }
    return TrackListView(
      controller: _historyScroll,
      flashPath: _flashTrackPath,
      tracks: visible,
      storageKey: const PageStorageKey<String>('tracks:history'),
      playingPath: _currentTrack?.path,
      playingListenable: _playingNotifier,
      onPlay: (Track track) => unawaited(_playFrom(visible, track)),
      onOpenAlbum: _openAlbumOf,
      favoritePaths: _favoritePaths,
      onToggleFavorite: (Track track) => unawaited(_toggleFavorite(track)),
      onContextAction: (Track track, TrackContextAction action) =>
          _onTrackContext(visible, track, action),
      selectionMode: _selectionMode,
      onSelectAll: _selectionMode ? _toggleSelectAll : null,
      selectionAllFavored: _selectionAllFavored,
      selectedPaths: _selectedPaths,
      onSelect: (Track track, {required bool toggle, required bool range}) =>
          _onTrackSelect(visible, track, toggle: toggle, range: range),
    );
  }
}
