import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../common/formatters/duration.dart';
import '../../common/widgets/album_cover.dart';
import '../../common/widgets/cover_shape.dart';
import '../../common/widgets/slim_slider.dart';
import '../../rust/api/model.dart';
import '../library/library_sort.dart';
import 'artist_picker_dialog.dart';
import 'cover_spin.dart';
import 'spectrum_bars.dart';
import 'playback_mode.dart';
import 'playback_queue.dart';
import '../../theme/tokens.dart';
import 'widgets/volume_control.dart';

// 页面侧只 import 本文件拿 VolumePanelPeek，这次类搬到 widgets/ 了，转出去
export 'widgets/volume_control.dart' show VolumePanelPeek;

/// 底部播放条：曲目信息、上一首 / 播放暂停 / 下一首、进度、音量与队列入口。
///
/// 布局是经典三段式：左「封面 + 曲名 / 迷你频谱」与右「时间 + 进度 +
/// 模式 + 音量」各占 flex 1（等宽），中间是三键 —— 两侧等宽，播放键才真正
/// 落在整条播放条的中轴上。
///
/// 右段宽度不够时逐级收：模式按钮 → 音量滑块 → 总时长，宽度永远先给进度条。
class PlayerBar extends StatelessWidget {
  /// 岛卡片高度，不含外边距。
  static const double cardHeight = 88;

  /// 卡片上方留的一点呼吸空间。
  static const double cardTopPadding = 8;

  /// 进度条左侧时间标签的定宽：够放 `59:59`（12px 等宽数字）。
  static const double timeLabelWidth = 44;

  /// 超过一小时那一档：够放 `1:23:45`。
  static const double timeLabelHourWidth = 56;

  /// 卡片底部外边距：岛贴窗口底，留一点呼吸空间。
  static const double cardBottomMargin = 12;

  /// 卡片左右外边距。岛外框比卡片本身宽这么多，对齐岛边缘的东西要减掉它。
  static const double cardSidePadding = 16;

  /// 岛在窗口底部占用的总高度。
  ///
  /// 曲库页的列表把底部留白设成它 + 8：列表可以一直滚到岛下面（悬浮感），
  /// 但滚到底时最后一行停在岛上方，不会被压住。
  static const double occupiedHeight =
      cardTopPadding + cardHeight + cardBottomMargin;

  /// 岛卡片本身从窗口底往上占的高度（不含上方那 8px 留白）。
  ///
  /// [occupiedHeight] 里的 `cardTopPadding` 是透明的：列表内容从那条缝里
  /// 能透出来。判断「被岛挡住」只能按卡片顶边算，多算 8px 会把透出来的
  /// 那一段也当成被挡住。
  static const double occludingHeight = cardHeight + cardBottomMargin;

  const PlayerBar({
    super.key,
    required this.isPlaying,
    required this.isAvailable,
    this.canSeek = true,
    required this.position,
    required this.duration,
    this.volume = 1,
    this.track,
    this.onPlayPause,
    this.onLocateCurrent,
    this.onPrevious,
    this.onNext,
    this.onSeekStart,
    this.onSeekChanged,
    this.onSeekEnd,
    this.onVolumeChanged,
    this.onToggleMute,
    this.onShowQueue,
    this.repeat = LoopMode.off,
    this.shuffle = false,
    this.onCyclePlayMode,
    this.onOpenNowPlaying,
    this.onOpenArtist,
    this.spectrum,
    this.volumePanelPeek,
  });

  /// 频谱数据：传了才在曲名右侧显示迷你条（测试不注入就不画）
  final ValueListenable<List<double>>? spectrum;

  /// 键盘调音量时用来弹出音量浮层；不传则只有悬停才显示
  final VolumePanelPeek? volumePanelPeek;

  final Track? track;
  final bool isPlaying;
  final bool isAvailable;

  /// 是否允许拖动进度：播放中 / 暂停中为 true，停止（含播完）为 false，
  /// 否则拖动只会改位置、播放键却从头重播。
  final bool canSeek;

  final double position;
  final double duration;

  /// 当前音量，`0.0..=1.0`。
  final double volume;

  /// 长按播放/暂停键定位正在播放的曲目；为空表示当前分区不可定位
  final VoidCallback? onLocateCurrent;

  final VoidCallback? onPlayPause;

  /// 上一首 / 下一首；为空或没有曲目时按钮禁用。
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  /// 打开播放队列面板。
  final VoidCallback? onShowQueue;

  final LoopMode repeat;
  final bool shuffle;

  /// 顺序 / 随机 / 列表循环 / 单曲循环四态轮换
  final VoidCallback? onCyclePlayMode;

  /// 开始拖动进度：上游应暂停位置轮询，否则轮询值会把滑块拉回去。
  final ValueChanged<double>? onSeekStart;

  /// 拖动中的预览位置（秒），用于让时间标签实时跟随。
  final ValueChanged<double>? onSeekChanged;

  /// 松手后的目标位置（秒）。
  final ValueChanged<double>? onSeekEnd;

  final ValueChanged<double>? onVolumeChanged;

  final VoidCallback? onToggleMute;

  /// 点封面 / 曲名打开「正在播放」页
  final VoidCallback? onOpenNowPlaying;

  /// 点艺术家名跳到那位艺术家的详情；为空时副标题只是文字。
  ///
  /// 多艺术家（标签里用 `/` 隔开）时先弹窗选一位，和正在播放页同一套。
  final void Function(Track track, String artist)? onOpenArtist;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Track? current = track;
    final bool canControl = isAvailable && current != null;
    final double total = duration > 0 ? duration : 0;
    final double shown = position.clamp(0.0, total).toDouble();

    return Padding(
      // margin 必须放在外层：直接给 Container.margin 时，Column 的 loose
      // 约束会让 Row 先按整宽布局、再加 margin 外扩，右侧会被裁掉 16px
      padding: const EdgeInsets.fromLTRB(
        cardSidePadding,
        cardTopPadding,
        cardSidePadding,
        cardBottomMargin,
      ),
      child: SizedBox(
        height: cardHeight,
        // 整条播放条都能打开正在播放页，不只有左半段。
        //
        // 以前只有封面与曲名各自绑了 InkWell：左段的标题右侧 / 频谱区 /
        // 频谱两侧、右段时间与按钮之间的缝隙、卡片左右 14px 内边距全是死区。
        // 这里在卡片最外层兜一次底。按钮、滑块、InkWell 都在更深的层级，
        // 会先赢得手势竞争，所以点击行为与悬停高亮都不变，外层只接住空白。
        child: MouseRegion(
          cursor: current == null
              ? MouseCursor.defer
              : SystemMouseCursors.click,
          child: GestureDetector(
            key: const ValueKey<String>('player-bar-open-anywhere'),
            behavior: HitTestBehavior.opaque,
            onTap: current == null ? null : onOpenNowPlaying,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(Radii.xl),
                border: Border.all(color: scheme.outlineVariant),
                boxShadow: <BoxShadow>[
                  // 两层都只往下走（offset 6 / blur 16 时向上只剩约 3px，
                  // 不盖列表末行；窗口底那 12px 外边距正好吃下它）。
                  BoxShadow(
                    color: scheme.shadow.withValues(
                      alpha: scheme.brightness == Brightness.dark ? 0.60 : 0.16,
                    ),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                  BoxShadow(
                    color: scheme.shadow.withValues(
                      alpha: scheme.brightness == Brightness.dark ? 0.45 : 0.10,
                    ),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              // 底色在 Container 上，墨水层要单独垫一层透明 Material 才画得出来。
              child: Material(
                type: MaterialType.transparency,
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: _PlayerBarLeft(
                        track: current,
                        isPlaying: isPlaying,
                        isAvailable: isAvailable,
                        onOpenNowPlaying: onOpenNowPlaying,
                        onOpenArtist: onOpenArtist,
                        spectrum: spectrum,
                      ),
                    ),
                    // 中段宽度固定、两侧 Expanded 等宽 → 三键落在整条中轴上
                    _center(context, canControl: canControl),
                    Expanded(
                      child: _right(
                        context,
                        canControl: canControl,
                        shown: shown,
                        total: total,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 中段：上一首 / 播放暂停 / 下一首
  Widget _center(BuildContext context, {required bool canControl}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _BarIconButton(
          icon: Icons.skip_previous,
          tooltip: '上一首 (Ctrl+←)',
          size: 36,
          onPressed: canControl ? onPrevious : null,
        ),
        // 播放/暂停键同时承载长按定位，两者必须落在同一个 InkWell 里：
        // 用 GestureDetector 包 IconButton 收不到长按——内层 InkWell 会独占指针。
        _PlayPauseButton(
          isPlaying: isPlaying,
          enabled: canControl,
          onTap: onPlayPause,
          onLongPress: onLocateCurrent,
        ),
        _BarIconButton(
          icon: Icons.skip_next,
          tooltip: '下一首 (Ctrl+→)',
          size: 36,
          onPressed: canControl ? onNext : null,
        ),
      ],
    );
  }

  /// 右段：时间 + 进度 + 随机 / 循环 / 队列 + 音量
  ///
  /// 三段式把右段压到最小窗口约 215px、默认窗口约 546px，全塞进去会挤爆，
  /// 所以按可用宽度分档：先收总时长，再收当前时间。音量条改成悬停浮层后
  /// 不占常驻宽度，模式与队列两个按钮始终保留（合并成菜单要点两下才能切模式）。
  Widget _right(
    BuildContext context, {
    required bool canControl,
    required double shown,
    required double total,
  }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final TextStyle timeStyle =
        (theme.textTheme.labelMedium ?? const TextStyle()).copyWith(
          color: scheme.onSurfaceVariant,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        // 300 以下先收总时长：模式与队列各占一个按钮后右侧更挤，
        // 进度条是主操作，总时长还能从进度条末端推出来
        final bool showTotal = width >= 300;
        // 再窄连时间标签也去掉（窗口下限 900 时不会触发，纯兜底）
        final bool showTime = width >= 160;
        // 音量条改成悬停浮层后不再占常驻宽度：进度条吃掉这块宽度，
        // 右侧图标自然靠到岛的内边距上，和左段对称
        const double buttonSize = 32;

        return Row(
          children: <Widget>[
            if (showTime) ...<Widget>[
              // 定宽右对齐：秒数进位（0:09→0:10、59:59→1:00:00）会把右边的
              // 滑块推走，整条进度条跟着抖一下。宽度按这局的时长定死，播放中不变
              SizedBox(
                width: total >= 3600 ? timeLabelHourWidth : timeLabelWidth,
                child: Text(
                  formatDuration(shown),
                  style: timeStyle,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                ),
              ),
              const SizedBox(width: Spacing.xs),
            ],
            Expanded(
              child: SizedBox(
                // Slider 默认 48 高，压到 28 才塞得进 88 的播放条
                height: 28,
                child: SlimSlider(
                  key: const ValueKey<String>('player-progress'),
                  value: shown,
                  max: total > 0 ? total : 1,
                  enabled: canControl && canSeek && total > 0,
                  onChangeStart: onSeekStart,
                  onChanged: onSeekChanged,
                  onChangeEnd: onSeekEnd,
                  tipBuilder: total > 0
                      ? (double value) => '跳到 ${formatDuration(value)}'
                      : null,
                ),
              ),
            ),
            if (showTotal) ...<Widget>[
              const SizedBox(width: Spacing.xs),
              Text(formatDuration(total), style: timeStyle),
            ],
            const SizedBox(width: Spacing.xxs),
            // 播放模式与队列始终各占一个按钮：合并成菜单后要点两下才能切模式
            _BarIconButton(
              icon: playbackModeIcon(repeat, shuffle),
              tooltip: '播放模式：${playbackModeLabel(repeat, shuffle)}',
              size: buttonSize,
              selected: playbackModeActive(repeat, shuffle),
              onPressed: onCyclePlayMode,
            ),
            _BarIconButton(
              icon: Icons.queue_music,
              tooltip: '播放队列',
              size: buttonSize,
              onPressed: onShowQueue,
            ),
            const SizedBox(width: Spacing.xxs),
            VolumeControl(
              volume: volume,
              enabled: isAvailable,
              size: buttonSize,
              onChanged: onVolumeChanged,
              onToggleMute: onToggleMute,
              peek: volumePanelPeek,
              sliderKey: const ValueKey<String>('player-volume'),
            ),
          ],
        );
      },
    );
  }
}

/// 曲名那一块的点击区：点它打开正在播放页。
///
/// **不铺整块悬停底色**：那块高亮的宽度跟着歌名长短走，歌名一换它就一会儿
/// 宽一会儿窄，看着像一块随时在变的按钮。悬停改成把歌名提亮一档（与侧栏
/// 条目同一套做法），点击区仍是这一整块。
class _TitleLink extends StatefulWidget {
  const _TitleLink({required this.onTap, required this.builder});

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hovered) builder;

  @override
  State<_TitleLink> createState() => _TitleLinkState();
}

class _TitleLinkState extends State<_TitleLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: widget.onTap == null
          ? MouseCursor.defer
          : SystemMouseCursors.click,
      onEnter: (PointerEnterEvent _) => setState(() => _hovered = true),
      onExit: (PointerExitEvent _) => setState(() => _hovered = false),
      child: InkWell(
        key: const ValueKey<String>('player-bar-open-now-playing-title'),
        borderRadius: BorderRadius.circular(Radii.sm),
        hoverColor: Colors.transparent,
        splashFactory: NoSplash.splashFactory,
        onTap: widget.onTap,
        child: widget.builder(context, _hovered),
      ),
    );
  }
}

/// 左段：封面 + 曲名 / 艺术家，右侧是迷你频谱。
///
/// 这里原来还有一句「当前歌词」预览，占掉一半宽度。歌词在正在播放页有整屏
/// 可以看，播放条上那半行字既挤、又只在换行时闪一下；去掉之后这块宽度给了
/// 频谱——同样是「正在放什么」，但它是连续的，不跳字。
class _PlayerBarLeft extends StatelessWidget {
  const _PlayerBarLeft({
    required this.track,
    required this.isPlaying,
    required this.isAvailable,
    required this.onOpenNowPlaying,
    this.onOpenArtist,
    this.spectrum,
  });

  /// 迷你频谱的数据源；为空时不占位
  final ValueListenable<List<double>>? spectrum;

  final Track? track;
  final bool isPlaying;
  final bool isAvailable;

  final VoidCallback? onOpenNowPlaying;

  /// 点艺术家名跳到艺术家详情（见 [PlayerBar.onOpenArtist]）
  final void Function(Track track, String artist)? onOpenArtist;

  /// 封面边长
  static const double _coverSize = playerBarCoverSize;

  /// 频谱至少要有这么宽才画：再窄曲名会被挤成几个字，柱子也连成一条线
  static const double _spectrumMinWidth = 340;

  /// 频谱宽度上限：再宽就成了半条播放条，和「迷你」两字不搭。
  ///
  /// 从 240 收到 160、柱子也减到 16 根：这段宽度是从歌名那里借来的，
  /// 之前歌名稍长就被截断，而频谱本身少画几根柱子看不出区别。
  static const double _spectrumMaxWidth = 160;

  /// 副标题那一行：能点就做成链接（跳到这位艺术家的详情）。
  ///
  /// 外层那个 InkWell 是「打开正在播放页」，这里是内层、命中优先——点歌名
  /// 仍然走外层，点艺术家才跳走。
  Widget _artistLine(
    BuildContext context,
    ColorScheme scheme,
    String subtitle,
  ) {
    final Widget text = Text(
      subtitle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      // 与曲库列表的副标题同一档（bodyMedium + onSurfaceVariant）：播放岛
      // 原来用 bodySmall，比列表里小一号，两处并排看着不是一套字
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: scheme.onSurfaceVariant),
    );
    final Track? current = track;
    final void Function(Track track, String artist)? open = onOpenArtist;
    if (current == null || open == null) {
      // 不可点时也要补上同样的左内边距，否则和歌名差 8 个字宽
      return Padding(
        padding: const EdgeInsets.only(left: Spacing.xs, top: 2, bottom: 2),
        child: text,
      );
    }
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: InkWell(
        key: const ValueKey<String>('player-bar-open-artist'),
        // 圆角不能取 Radii.xs(16)：那一档是给卡片用的，套在二十来像素高的
        // 一行字上就成了胶囊，弧线直接切进字里。8 才是这种小块该有的角
        borderRadius: BorderRadius.circular(8),
        hoverColor: scheme.onSurface.withValues(alpha: 0.08),
        onTap: () => unawaited(_openArtist(context, current, open)),
        // 左右各留 8、上下 2：高亮框比文字宽出一圈，字才不会被圆角啃掉。
        // 再给一个最小宽度，短名字也不会缩成一小坨
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 72),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.xs,
              vertical: 2,
            ),
            child: Align(alignment: Alignment.centerLeft, child: text),
          ),
        ),
      ),
    );
  }

  /// 多艺术家（标签里用 `/` 隔开）先弹窗选一位：直接跳只会落到
  /// 「A/B」这个并不存在的合体艺术家上。与正在播放页同一套规则。
  Future<void> _openArtist(
    BuildContext context,
    Track track,
    void Function(Track track, String artist) open,
  ) async {
    final List<String> artists = splitTrackArtists(track);
    if (artists.length <= 1) {
      open(track, artists.isEmpty ? trackArtist(track) : artists.first);
      return;
    }
    final String? picked = await showArtistPickerDialog(
      context,
      artists: artists,
    );
    if (picked != null) {
      open(track, picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Track? current = track;
    final String subtitle = current != null
        ? trackArtist(current)
        : (isAvailable ? '从曲库中选一首开始' : '播放引擎不可用');
    final ValueListenable<List<double>>? bands = spectrum;

    // widthFactor: 1 —— 让曲名这块按文字宽度收缩，而不是撑满整行：
    // 撑满的话右侧会留一大片空白，频谱被顶到最右边，看着像贴着播放键
    final Widget titleBlock = Align(
      alignment: Alignment.centerLeft,
      widthFactor: 1,
      child: _TitleLink(
        onTap: current == null ? null : onOpenNowPlaying,
        builder: (BuildContext context, bool hovered) => Padding(
          // 左内边距留在**歌名那一行**，不留在整块上：下面那行艺术家自带
          // 8 的左右内边距（高亮框要比文字宽出一圈），整块再留 8 的话两行
          // 的左缘会差 8，看着是副标题缩进了一格
          padding: const EdgeInsets.fromLTRB(
            0,
            Spacing.xs,
            Spacing.xs,
            Spacing.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(left: Spacing.xs),
                child: Text(
                  current?.title ?? '尚未播放',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  // 与曲库列表的标题同一档：bodyLarge / titleSmall 差一号，
                  // 从列表点到岛上会明显感觉字缩水
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: hovered && current != null ? scheme.primary : null,
                  ),
                ),
              ),
              const SizedBox(height: 2),
              _artistLine(context, scheme, subtitle),
            ],
          ),
        ),
      ),
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        final bool showSpectrum = bands != null && width >= _spectrumMinWidth;
        // 频谱宽度：窗口很宽时也封顶，否则会拉成半条播放条，「迷你」就没了
        final double barsWidth = math.min(_spectrumMaxWidth, width * 0.32);
        // 曲名宽度上限：把封面、两侧间距、频谱和频谱两侧各 12 的留白都扣掉，
        // 长标题在这之前就省略，免得把频谱挤扁
        final double titleMax = math.max(
          0,
          width - _coverSize - 12 - 12 - barsWidth - 24,
        );

        return Row(
          children: <Widget>[
            // 封面可点：打开正在播放页（大封面 / 歌词）
            // 高亮只包封面本身：把 12px 间距放进 InkWell 会让高亮比封面
            // 宽出一截，看起来和封面错位
            ValueListenableBuilder<bool>(
              valueListenable: circularCovers,
              builder: (BuildContext context, bool circular, Widget? child) {
                return InkWell(
                  key: const ValueKey<String>('player-bar-open-now-playing'),
                  // 圆形封面时高亮也得是圆的，否则四角会露出方形底色
                  borderRadius: BorderRadius.circular(
                    circular ? _coverSize / 2 : playerBarCoverRadius,
                  ),
                  hoverColor: scheme.onSurface.withValues(alpha: 0.08),
                  onTap: current == null ? null : onOpenNowPlaying,
                  child: child,
                );
              },
              // Hero：打开正在播放页时封面从这里飞大、返回时飞回来。
              // 插值用普通 RectTween：`MaterialRectArcTween` 是四个角各自沿
              // 弧线挪，56px 飞到 340px 这种尺寸差会让宽高速度错开，
              // 中途变成竖长条；RectTween 是中心+尺寸线性，全程保持正方形。
              // 外面套一层边界：起飞 / 落地把占位换回封面时，脏区只到这一小块，
              // 不会把整个播放条（频谱、按钮）一起拖着重画
              child: RepaintBoundary(
                child: Hero(
                  tag: coverHeroTag,
                  createRectTween: (Rect? begin, Rect? end) =>
                      RectTween(begin: begin, end: end),
                  // 飞行期间这一端只铺播放条的底色：以前把原图留着，封面一边
                  // 飞一边在原点又留一张，看着像根本没飞走。可也不能空着——
                  // 底下是播放条底色 + 鼠标悬停那一圈高亮，空出来就是一块亮灰
                  // 圆盘。所以垫一层不透明底色把高亮盖掉，原封面用 `Offstage`
                  // 继续挂着：不布局不绘制，图片订阅却还活着，落地那一帧不用
                  // 重新解码（与播放页那端同一个写法）。
                  placeholderBuilder:
                      (BuildContext context, Size size, Widget child) =>
                          SizedBox.fromSize(
                            size: size,
                            child: ColoredBox(
                              color: scheme.surfaceContainerHigh,
                              child: Offstage(child: child),
                            ),
                          ),
                  // 圆形封面与小封面共用同一个旋转相位：播放页退出时封面是
                  // 「接着转」飞回来的，落地也不会突然跳回正面（见 CoverSpin）
                  child: SpinningCover(
                    playing: isPlaying,
                    child: AlbumCover(
                      key: const ValueKey<String>('player-bar-cover'),
                      path: current?.coverPath,
                      size: _coverSize,
                      radius: playerBarCoverRadius,
                      // 只有播放岛与正在播放页跟着「圆形封面」设置走
                      circular: true,
                      playing: isPlaying,
                      // 56px 的小图用比大封面更短的过渡、更小的起缩比：幅度一大
                      // 就成了「从别处飞过来」，几乎只留淡入才自然
                      animateOnChange: true,
                      transitionDuration: const Duration(milliseconds: 300),
                      transitionScale: 1.04,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: Spacing.sm),
            if (showSpectrum) ...<Widget>[
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: titleMax),
                child: titleBlock,
              ),
              const SizedBox(width: Spacing.sm),
              // 频谱放在「曲名之后」剩下的整块空白正中间：两侧留白相等，
              // 才不会像被播放键挤在右边缘（原来按对半分，左边空一大片）
              Expanded(
                child: Center(
                  child: SizedBox(
                    width: barsWidth,
                    height: 24,
                    child: SpectrumBars(
                      key: const ValueKey<String>('player-bar-spectrum'),
                      bands: bands,
                      height: 24,
                      barWidth: 3,
                      gap: 3,
                      // 16 根就够看出来在动；段数由 `_pool` 按组取峰值压下来，
                      // 省下的宽度还给了歌名
                      barCount: 16,
                      // 铺满这块：柱子按可用宽度均分
                      stretch: true,
                      minBar: 2,
                    ),
                  ),
                ),
              ),
            ] else
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: titleBlock,
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 播放条上的紧凑图标按钮：默认 40×40，避免默认 48 把控件挤出去。
class _BarIconButton extends StatelessWidget {
  const _BarIconButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.selected = false,
    this.size = 40,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool selected;

  /// 按钮边长：窄窗口收到 32
  final double size;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      isSelected: selected,
      iconSize: 20,
      // shrinkWrap：M3 默认把点击区撑到 48，会顶破三段式的固定宽度
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      constraints: BoxConstraints.tightFor(width: size, height: size),
      padding: EdgeInsets.zero,
      icon: Icon(
        icon,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
    );
  }
}

/// 播放/暂停键。
///
/// 用 `InkWell` 手写而不是 `IconButton`：需要同时挂 `onTap` 与 `onLongPress`，
/// 而 `IconButton` 没有长按参数，外层再套 `GestureDetector` 又会被它的内层
/// InkWell 抢走指针。样式对齐 MD3 的 filled 图标按钮（直径 40、图标 24）。
class _PlayPauseButton extends StatelessWidget {
  const _PlayPauseButton({
    required this.isPlaying,
    required this.enabled,
    this.onTap,
    this.onLongPress,
  });

  final bool isPlaying;
  final bool enabled;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool active = enabled;
    return Tooltip(
      message: isPlaying ? '暂停 (空格)' : '播放 (空格)',
      child: Material(
        color: active
            ? scheme.primary
            : scheme.onSurface.withValues(alpha: 0.12),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey<String>('player-play-pause'),
          customBorder: const CircleBorder(),
          onTap: active ? onTap : null,
          onLongPress: onLongPress,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(
              isPlaying ? Icons.pause : Icons.play_arrow,
              size: 24,
              color: active
                  ? scheme.onPrimary
                  : scheme.onSurface.withValues(alpha: 0.38),
            ),
          ),
        ),
      ),
    );
  }
}
