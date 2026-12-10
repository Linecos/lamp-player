part of '../library_page.dart';

/// 音乐分区
///
/// 从 `_LibraryPageState` 拆出，仍直接读写页面状态：这一轮只做文件切分。
extension _MusicSection on _LibraryPageState {
  Widget _buildMusicSection(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<Track> base = _query.isEmpty
        ? _tracks
        : (_results ?? const <Track>[]);
    final List<Track> visible = base;
    final String countLabel = _query.isEmpty
        ? '${_tracks.length} 首音乐'
        : (_searching
              ? '正在搜索…'
              : (_searchTruncated
                    ? '找到 500+ 首（仅显示前 500）'
                    : '找到 ${visible.length} 首'));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '音乐',
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            _buildSelectionHeaderSlot(context),
            FilledButton.tonalIcon(
              style: _headerButtonStyle(),
              onPressed: visible.isEmpty || _searching
                  ? null
                  : () => unawaited(_playAll(visible)),
              icon: const Icon(Icons.play_arrow),
              label: Text(_query.isEmpty ? '播放全部' : '播放结果'),
            ),
            const SizedBox(width: Spacing.xs),
            _buildSelectionToggle(context),
            const SizedBox(width: Spacing.xs),
            _SortButton(
              mode: _sort,
              ascending: _sortAscending,
              // 和歌单 / 收藏一样多一项「自定义」：拖过行尾的六点抓手之后
              // 顺序就归用户，排序按钮也跟着切到这一项
              allowManual: true,
              onSelected: _changeSort,
              onToggleDirection: _toggleSortDirection,
            ),
          ],
        ),
        const SizedBox(height: 2),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Text(
              countLabel,
              style: theme.textTheme.bodyLarge?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        if (_searching)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xs),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Radii.pill),
              child: const LinearProgressIndicator(minHeight: 2),
            ),
          ),
        if (_scanSlow)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xs),
            child: Row(
              children: <Widget>[
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: Spacing.xs),
                Expanded(
                  child: Text(
                    _lastScanFolder == null
                        ? '正在扫描…'
                        : '正在扫描 ${_lastScanFolder!}…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: Spacing.xs),
        Expanded(child: _buildMusicBody(context)),
      ],
    );
  }

  Widget _buildMusicBody(BuildContext context) {
    if (_loading) {
      return const LoadingState(message: '正在读取曲库…');
    }
    if (_error != null) {
      return ErrorRetry(
        error: _error!,
        title: '曲库读取失败',
        onRetry: () => unawaited(_loadTracks()),
      );
    }
    if (_query.isNotEmpty) {
      if (_searchError != null) {
        return ErrorRetry(
          error: _searchError!,
          title: '搜索失败',
          onRetry: () => unawaited(_runSearch(_query)),
        );
      }
      if (_results == null) {
        return const LoadingState(message: '正在搜索…');
      }
      if (_results!.isEmpty) {
        if (_searching) {
          return const LoadingState(message: '正在搜索…');
        }
        return EmptyState(
          icon: Icons.search_off,
          title: '没有找到匹配的音乐',
          message: '没有标题、艺术家或专辑包含「$_query」的曲目。换个关键词试试。',
          action: TextButton(
            onPressed: _clearSearch,
            child: const Text('清除搜索'),
          ),
        );
      }
      final List<Track> list = _results!;
      return TrackListView(
        controller: _musicScroll,
        flashPath: _flashTrackPath,
        tracks: list,
        storageKey: const PageStorageKey<String>('tracks:search'),
        playingPath: _currentTrack?.path,
        playingListenable: _playingNotifier,
        onPlay: (Track track) => unawaited(_playFrom(list, track)),
        onOpenAlbum: _openAlbumOf,
        favoritePaths: _favoritePaths,
        onToggleFavorite: (Track track) => unawaited(_toggleFavorite(track)),
        onContextAction: (Track track, TrackContextAction action) =>
            _onTrackContext(list, track, action),
        selectionMode: _selectionMode,
        onSelectAll: _selectionMode ? _toggleSelectAll : null,
        selectionAllFavored: _selectionAllFavored,
        selectedPaths: _selectedPaths,
        onSelect: (Track track, {required bool toggle, required bool range}) =>
            _onTrackSelect(list, track, toggle: toggle, range: range),
      );
    }
    if (_tracks.isEmpty) {
      return EmptyState(
        icon: Icons.library_music_outlined,
        title: '曲库还是空的',
        message: '选择包含音乐的文件夹，扫描后曲目会自动出现在这里；也可以把文件夹直接拖进窗口。',
        action: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FilledButton.icon(
              onPressed: _scanning ? null : () => unawaited(_addMusicFolder()),
              icon: _scanning
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.create_new_folder_outlined),
              label: Text(_scanning ? '正在扫描…' : '添加音乐目录'),
            ),
            OutlinedButton.icon(
              onPressed: _scanning ? null : () => unawaited(_loadTracks()),
              icon: const Icon(Icons.refresh),
              label: const Text('重新读取'),
            ),
          ],
        ),
      );
    }
    final List<Track> list = _tracks;
    return TrackListView(
      controller: _musicScroll,
      flashPath: _flashTrackPath,
      tracks: list,
      storageKey: const PageStorageKey<String>('tracks:music'),
      playingPath: _currentTrack?.path,
      playingListenable: _playingNotifier,
      onPlay: (Track track) => unawaited(_playFrom(list, track)),
      onOpenAlbum: _openAlbumOf,
      favoritePaths: _favoritePaths,
      onToggleFavorite: (Track track) => unawaited(_toggleFavorite(track)),
      onContextAction: (Track track, TrackContextAction action) =>
          _onTrackContext(list, track, action),
      selectionMode: _selectionMode,
      onSelectAll: _selectionMode ? _toggleSelectAll : null,
      selectionAllFavored: _selectionAllFavored,
      selectedPaths: _selectedPaths,
      onSelect: (Track track, {required bool toggle, required bool range}) =>
          _onTrackSelect(list, track, toggle: toggle, range: range),
      // 搜索过滤时不给拖：这时候看到的是子集，拖出来的顺序没意义
      onReorder: _query.isEmpty
          ? (int from, int to) => _reorderMusic(list, from, to)
          : null,
    );
  }

  /// 曲库拖动排序：拖完的这一列就是新的自定义顺序，并把排序切回「自定义」。
  ///
  /// 与收藏同一套做法：以**眼前这份列表**为基准覆盖，别往之前的自定义顺序里
  /// 挪一格——按别的排序拖一下会先跳回旧顺序再动，等于白拖。
  void _reorderMusic(List<Track> visible, int from, int to) {
    if (from == to || from < 0 || from >= visible.length) {
      return;
    }
    final List<Track> next = List<Track>.of(visible);
    final int target = to.clamp(0, next.length - 1);
    next.insert(target, next.removeAt(from));
    _update(() {
      _tracks = next;
      _musicOrder = next.map((Track track) => track.path).toList();
      // 拖过之后看到的就是自定义顺序，排序按钮也跟着变
      _sort = null;
    });
    _saveSessionNow();
  }
}
