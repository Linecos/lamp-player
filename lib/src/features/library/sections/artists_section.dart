part of '../library_page.dart';

/// 艺术家分区
///
/// 从 `_LibraryPageState` 拆出，仍直接读写页面状态：这一轮只做文件切分。
extension _ArtistsSection on _LibraryPageState {
  Widget _buildArtistsSection(BuildContext context) {
    ArtistGroup? selected;
    final String? name = _selectedArtist;
    if (name != null) {
      for (final ArtistGroup candidate in _artistGroupsCache) {
        if (candidate.name == name) {
          selected = candidate;
          break;
        }
      }
    }

    // 列表 ↔ 详情之间做个淡入上滑，和歌单、专辑、音乐库同款：只动不透明度与
    // 位移，两份子树各自 RepaintBoundary。
    //
    // 不用「换 key 让切换器重建」：分区切回来后的第一次点击会正好赶上重建，
    // 旧页面就不参与过渡了（见 [SubPageSwitcher]）。
    return SubPageSwitcher(
      jumpToken: _sectionEpochs[LibrarySection.artists] ?? 0,
      // key 一变才会触发过渡：列表与每位艺术家详情各用一个 key
      child: selected == null
          ? KeyedSubtree(
              key: const ValueKey<String>('artists-list'),
              child: RepaintBoundary(child: _buildArtistsList(context)),
            )
          : KeyedSubtree(
              key: ValueKey<String>('artists-detail-${selected.name}'),
              child: RepaintBoundary(
                child: _buildArtistDetail(context, selected),
              ),
            ),
    );
  }

  Widget _buildArtistsList(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<ArtistGroup> all = _artistGroupsCache;

    final List<ArtistGroup> groups = _filterArtists(all);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          '艺术家',
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          _query.isEmpty ? '${all.length} 位艺术家' : '找到 ${groups.length} 位艺术家',
          style: theme.textTheme.bodyLarge?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Expanded(
          child: groups.isEmpty && _query.isNotEmpty
              ? _searchEmptyState('没有找到匹配的艺术家')
              : _buildCollectionBody(context, groups.isEmpty, () {
                  return ArtistGridView(
                    artists: groups,
                    storageKey: const PageStorageKey<String>('grid:artists'),
                    // 带上卡片封面的矩形，详情页用它做「头像飞过去」的起点
                    onSelect: _openArtistDetail,
                    // 正在飞的那张卡片先藏着，落地再显形
                    flyingTag: _coverFlightTag,
                  );
                }),
        ),
      ],
    );
  }

  Widget _buildArtistDetail(BuildContext context, ArtistGroup group) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    // 展示 / 播放 / 多选共用这一份，排序后播放顺序与所见一致。
    // 先就地过滤再排序：详情页里的搜索框搜的是这位艺术家的歌。
    final List<Track> tracks = _sortDetailTracks(_filterTracks(group.tracks));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Stack(
          // 背景要铺到内容区那 16 的左右内边距外面
          clipBehavior: Clip.none,
          children: <Widget>[
            Positioned(
              left: -_detailHeaderInset,
              right: -_detailHeaderInset,
              // 贴到分区内容区的顶部（那里还留着 12 的上内边距）
              top: -12,
              bottom: 0,
              // 和专辑 / 歌单详情同一套：头像放大铺满、模糊、压暗，
              // 底部收进页面底色，跟下面的曲目列表接上
              child: CoverBackdrop(coverPath: group.coverPath),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _DetailBar(
                  label: '艺术家',
                  // 退回列表时让头像按原路飞回去
                  onBack: _closeArtistDetail,
                ),
                Padding(
                  padding: const EdgeInsets.only(
                    left: _detailHeaderInset,
                    top: Spacing.xs,
                    bottom: Spacing.xs,
                  ),
                  child: Row(
                    // 名字 / 统计 / 播放键贴住头像底边，见专辑详情的同一处注释
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      // 飞行期间先藏着，等列表那张飞到位再显形
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        // 点封面 → 打开封面编辑窗
                        onTap: () =>
                            unawaited(_openCoverEditorFor(artist: group)),
                        child: CoverFlightTarget(
                          key: _artistDetailCoverKey,
                          hidden: _coverFlightTag == artistCoverTag(group.name),
                          child: artistAvatar(
                            context,
                            group.name,
                            detailCoverSize,
                            coverPath: group.coverPath,
                          ),
                        ),
                      ),
                      const SizedBox(width: Spacing.lg),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              group.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.headlineSmall,
                            ),
                            const SizedBox(height: Spacing.xs),
                            Text(
                              '${group.albumCount} 张专辑 · ${group.trackCount} 首音乐',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: Spacing.md),
                            Row(
                              children: <Widget>[
                                FilledButton.tonalIcon(
                                  style: _headerButtonStyle(),
                                  onPressed: () => unawaited(_playAll(tracks)),
                                  icon: const Icon(Icons.play_arrow),
                                  // 搜着的时候放的是命中结果，不是这位艺术家的全部
                                  label: Text(_query.isEmpty ? '播放全部' : '播放结果'),
                                ),
                                const SizedBox(width: Spacing.sm),
                                _buildSelectionToggle(context),
                                const SizedBox(width: Spacing.sm),
                                // 默认「原序」＝这位艺术家的原有顺序
                                _SortButton(
                                  mode: _detailSort,
                                  ascending: _detailAscending,
                                  keySuffix: 'artist-detail',
                                  onSelected: (LibrarySort? sort) {
                                    if (sort != null) {
                                      _changeDetailSort(sort);
                                    }
                                  },
                                  onToggleDirection: _toggleDetailSortDirection,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        Expanded(
          child: tracks.isEmpty && _query.isNotEmpty
              ? _searchEmptyState('没有找到匹配的歌曲', scope: '这位艺术家名下')
              : TrackListView(
                  // 详情页也要能「定位正在播放」：控制器与高亮路径都跟列表分区共用同一套
                  controller: _artistScroll,
                  flashPath: _flashTrackPath,
                  tracks: tracks,
                  storageKey: PageStorageKey<String>(
                    'tracks:artist:${group.name}',
                  ),
                  playingPath: _currentTrack?.path,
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
