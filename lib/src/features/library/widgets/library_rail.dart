import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/physics.dart';

import '../../../common/lamp_icons.dart';
import '../../../common/scroll/smooth_scroll.dart';
import '../../../theme/tokens.dart';

/// 主界面左侧导航分区。
///
/// 与设计稿保持一致，共八个入口。
///
/// 八个分区都已接入真实数据：歌单 / 收藏 / 历史走 `api::collections`（契约 v0.3），
/// 艺术家 / 专辑由曲库聚合得到，音乐库管目录与扫描，设置页含主题切换与输出配置。
enum LibrarySection {
  // 未选中用线性图标、选中用实心图标：八个分区保持同一套状态语言。
  // 「歌单」「历史」原先两种状态是同一个字形，点击后只剩底色变化，看不出来。
  music('音乐', Icons.music_note_outlined, Icons.music_note),
  playlists('歌单', Icons.playlist_play_outlined, Icons.playlist_play),
  history('历史', Icons.access_time, Icons.access_time_filled),
  favorites('收藏', Icons.favorite_outline, Icons.favorite),
  artists('艺术家', Icons.person_outline, Icons.person),
  // 专辑用唱片字形（mdi:album），音乐库用店铺（mdi:store）：内置图标集里没有
  // 这两个形状，字形在 assets/icons，见 `lib/src/common/lamp_icons.dart`
  albums('专辑', LampIcons.albumOutlined, LampIcons.albumFilled),

  library('音乐库', LampIcons.storeOutline, LampIcons.storeFilled),

  settings('设置', Icons.settings_outlined, Icons.settings);

  const LibrarySection(this.label, this.icon, this.selectedIcon);

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

/// 可展开 / 折叠的侧边导航栏，画成一块浮在底色上的圆角卡片（岛）。
///
/// 展开 220dp、折叠 72dp。应用图标与名称不在这里——它们在顶部通栏条里
/// （见 `library_page` 的顶栏）。七项入口从卡片顶部起排，展开 / 收起按钮
/// 沉在卡片最下方：入口不为一颗按钮让位，按钮也不会随条目增减而挪动。
///
/// 宽度 / 条目高度 / 文字透明度全部交给隐式动画（`AnimatedContainer`、
/// `AnimatedOpacity`）：它们只更新 RenderObject，**不会每帧重建整列子树**。
/// 早期版本用 `AnimatedBuilder` 包住整列，每帧重建 7 个导航项，展开/收起
/// 时每帧要 20~30ms，肉眼可见地卡。
class LibraryRail extends StatefulWidget {
  /// 侧栏当前是展开还是收起。
  ///
  /// 曲库页持有真实状态，这里只做**镜像**：给曲库页之外的浮层（AppToast 之类）
  /// 用——它们不知道曲库页，但需要知道「主内容区从哪里开始」才能把自己
  /// 水平居中到主区域而不是整个窗口。
  static final ValueNotifier<bool> expandedNotifier = ValueNotifier<bool>(true);

  const LibraryRail({
    super.key,
    required this.expanded,
    required this.section,
    required this.onSelect,
    required this.onToggle,
  });

  final bool expanded;
  final LibrarySection section;
  final ValueChanged<LibrarySection> onSelect;
  final VoidCallback onToggle;

  static const double expandedWidth = 220;
  static const double collapsedWidth = 72;
  static const Duration animationDuration = Duration(milliseconds: 180);

  /// 岛与窗口边缘、岛与岛之间留的间隙
  static const double islandGap = 12;

  /// 岛卡片的圆角：与内容卡同一档（以前差 2px，看不出来却像随手写的两个数）
  static const double islandRadius = Radii.md;

  /// 主内容区的左边界：侧栏宽度 + 两侧间隙。
  ///
  /// 浮层（`AppToast` 之类）要水平居中到内容区时用它，而不是侧栏宽度本身。
  static double contentLeftInset(bool expanded) =>
      islandGap * 2 + (expanded ? expandedWidth : collapsedWidth);

  @override
  State<LibraryRail> createState() => _LibraryRailState();
}

class _LibraryRailState extends State<LibraryRail>
    with SingleTickerProviderStateMixin {
  /// 标签是否还挂在树上。
  ///
  /// 收起时保留到动画结束，好让文字跟着宽度一起淡出；动画走完再摘掉，
  /// 读屏与测试都不该在收起状态下找到「音乐」这类文字。展开时立刻挂回。
  late bool _showLabels = widget.expanded;

  /// 指示器停在滚动内容里的哪个 y（像素）与它的速度（px/s）
  double _indicatorPos = 0;
  double _indicatorVel = 0;
  double _indicatorTarget = 0;

  /// 位置走通知器：每帧只重建胶囊那一层，条目不用跟着重建
  final ValueNotifier<double> _indicatorPosNotifier = ValueNotifier<double>(0);

  Ticker? _ticker;
  Duration _lastTick = Duration.zero;

  /// 这一趟用的弹簧（按起点到目标的距离挑，见 [_springFor]）
  SpringDescription _spring = _indicatorSpring;

  /// 单帧最多推进 32ms（两帧的量）。
  ///
  /// 这一条是整个动画不「瞬间到达」的关键：弹簧原来是交给
  /// `AnimationController.animateWith` 按**帧时间戳**推进的，切分区那一帧主线程
  /// 要建整屏子树、还要同步查库，一卡就是几十上百毫秒，下一帧的 elapsed 整段
  /// 跳过去 —— 胶囊直接窜到终点再弹回来，看着就是「顿一下 + 瞬间到达 + 回弹」。
  /// 自己积时间、把单帧步长截断，卡顿之后动画只是慢半拍，位置始终连续。
  static const Duration _maxSpringStep = Duration(milliseconds: 32);

  /// 弹簧按这两个容差算「停住了」
  static const Tolerance _springTolerance = Tolerance(
    velocity: 40,
    distance: 0.5,
  );

  /// 这次分区变化是不是用户点的胶囊。
  ///
  /// 会话恢复也会改 `section`（一启动就落到上次那个分区），那不是「切换」，
  /// 让胶囊从「音乐」那格弹下来纯属多此一举——所以只有用户点的那一下才弹，
  /// 其它来源直接就位。
  bool _pickedByUser = false;

  /// 选中项在八项里的下标：指示器按它算落点
  int get _selectedIndex {
    final int index = LibrarySection.values.indexOf(widget.section);
    return index < 0 ? 0 : index;
  }

  @override
  void initState() {
    super.initState();
    _indicatorPos = _selectedIndex * _itemPitch;
    _indicatorTarget = _indicatorPos;
    _indicatorPosNotifier.value = _indicatorPos;
    _ticker = createTicker(_onSpringTick);
  }

  /// 每帧把弹簧往前推一小步：位置与速度都从上一帧接着算。
  void _onSpringTick(Duration elapsed) {
    final double dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dt <= 0) {
      return;
    }
    final double step = math.min(
      dt,
      _maxSpringStep.inMicroseconds / Duration.microsecondsPerSecond,
    );
    final SpringSimulation sim = SpringSimulation(
      _spring,
      _indicatorPos,
      _indicatorTarget,
      _indicatorVel,
      tolerance: _springTolerance,
    );
    _indicatorPos = sim.x(step);
    _indicatorVel = sim.dx(step);
    if ((_indicatorPos - _indicatorTarget).abs() < _springTolerance.distance &&
        _indicatorVel.abs() < _springTolerance.velocity) {
      // 收尾对齐到整格：弹簧还差零点几像素就算停，别让胶囊永远偏那一点
      _indicatorPos = _indicatorTarget;
      _indicatorVel = 0;
      _ticker?.stop();
    }
    _indicatorPosNotifier.value = _indicatorPos;
  }

  /// 弹到 [target]（滚动内容坐标）
  void _springTo(double target) {
    _spring = _springFor((target - _indicatorPos).abs());
    _indicatorTarget = target;
    if (_ticker?.isActive ?? false) {
      // 半路改目标：速度与位置都留着，弹簧直接从当前状态拐过去
      return;
    }
    _lastTick = Duration.zero;
    _ticker?.start();
  }

  /// 直接就位（会话恢复、外部改分区）：不弹
  void _snapTo(double target) {
    _ticker?.stop();
    _indicatorVel = 0;
    _indicatorTarget = target;
    _indicatorPos = target;
    _indicatorPosNotifier.value = target;
  }

  @override
  void didUpdateWidget(covariant LibraryRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool picked = _pickedByUser;
    _pickedByUser = false;
    if (widget.section != oldWidget.section) {
      if (picked) {
        // 起点取「现在在哪」而不是上一项的静态位置：连点几下时胶囊从半路
        // 接着弹过去，不会先跳回去再走
        _springTo(_selectedIndex * _itemPitch);
      } else {
        _snapTo(_selectedIndex * _itemPitch);
      }
    }
    if (widget.expanded == oldWidget.expanded) {
      return;
    }
    if (widget.expanded) {
      setState(() => _showLabels = true);
      return;
    }
    Future<void>.delayed(LibraryRail.animationDuration, () {
      if (mounted && !widget.expanded) {
        setState(() => _showLabels = false);
      }
    });
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _indicatorPosNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    // 宽度交给隐式动画；**颜色不能也放在这里**。
    //
    // MaterialApp 切深浅色时 `AnimatedTheme` 已经在 200ms 内逐帧插值，如果
    // 这层 `AnimatedContainer` 再对底色做一次 180ms 动画，就是「追一个每帧
    // 都在移动的目标」——实际要将近两倍时长才到位，观感是内容区变完了、
    // 侧栏还在慢慢追。底色改成静态 `Container`，直接跟着主题插值走。
    //
    // 圆角由外层 `ClipRRect` 负责：宽度动画期间每帧都会重裁一次，
    // 边缘不会先出现直角、动画结束才补圆角。
    return ClipRRect(
      borderRadius: BorderRadius.circular(LibraryRail.islandRadius),
      child: AnimatedContainer(
        duration: LibraryRail.animationDuration,
        curve: Curves.easeInOutCubic,
        width: widget.expanded
            ? LibraryRail.expandedWidth
            : LibraryRail.collapsedWidth,
        child: Container(
          key: const ValueKey<String>('rail-surface'),
          decoration: BoxDecoration(
            color: scheme.surfaceContainer,
            borderRadius: BorderRadius.circular(LibraryRail.islandRadius),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                // 左右内边距固定 8、条目自己的左内边距固定 16，两者相加 24 与图标
                // 的原始左边距完全一致 —— 展开时 220-16=204 宽，收起时 72-16=56 宽，
                // 图标都停在 x=36。这里不留任何动画：两个隐式动画各自起跑，
                // 中途会把图标带偏几像素（试过，会漂 4px）。
                //
                // 折叠按钮已经沉到卡片底部，入口从卡片顶部起排：原来按钮占的
                // 64dp 让整列入口整体下移一截，顶上留一块空。
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.xs,
                    Spacing.xs,
                    Spacing.xs,
                    Spacing.xxs,
                  ),
                  child: SmoothScroll(
                    builder:
                        (
                          BuildContext context,
                          ScrollController controller,
                        ) => SingleChildScrollView(
                          controller: controller,
                          // 不裁剪：胶囊冲过头 / 拉伸时会有几像素画到内容区外面，
                          // 默认的 Clip.hardEdge 正好把那一小块切掉（像被削了角）
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: <Widget>[
                              // 选中态的背景是一块会**走**的胶囊：条目高度与
                              // 间距固定，落点按序号就能算出来，切分区时它从
                              // 旧条目弹到新条目，不再是一块熄、一块亮的硬切。
                              // 排在条目之前：ink 与图标都盖在它上面
                              AnimatedBuilder(
                                key: const ValueKey<String>('rail-indicator'),
                                animation: _indicatorPosNotifier,
                                builder: (BuildContext context, Widget? child) {
                                  // 动得越快拉得越长，停住收回 56：
                                  // 沿运动方向的那点惯性，是「灵」的来源
                                  final double speed = _indicatorVel.abs();
                                  final double stretch = speed < 40
                                      ? 0
                                      : (speed * _stretchPerSpeed).clamp(
                                          0,
                                          _maxStretch,
                                        );
                                  return Positioned(
                                    left: 0,
                                    right: 0,
                                    top: _indicatorPos - stretch / 2,
                                    height: _itemHeight + stretch,
                                    child: child!,
                                  );
                                },
                                child: const _RailIndicator(),
                              ),
                              Column(
                                children: <Widget>[
                                  for (final LibrarySection item
                                      in LibrarySection.values)
                                    // 间距固定：条目位置在整段动画里不动，
                                    // 指示器的上沿才算得准
                                    Padding(
                                      padding: const EdgeInsets.only(
                                        bottom: _itemGap,
                                      ),
                                      child: _RailItem(
                                        section: item,
                                        expanded: widget.expanded,
                                        showLabel: _showLabels,
                                        selected: item == widget.section,
                                        onTap: () {
                                          _pickedByUser = true;
                                          widget.onSelect(item);
                                        },
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                  ),
                ),
              ),
              // 展开 / 收起放在卡片最下方：七项入口从顶上排下来，按钮固定在
              // 底部不随列表滚动、也不会因为条目增减而挪位置。
              SizedBox(
                height: 64,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(
                      left: Spacing.sm,
                      bottom: Spacing.xs,
                    ),
                    child: IconButton(
                      onPressed: widget.onToggle,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 48,
                        height: 48,
                      ),
                      iconSize: 24,
                      tooltip: widget.expanded ? '收起导航栏' : '展开导航栏',
                      icon: Icon(
                        widget.expanded ? Icons.menu_open : Icons.menu,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 导航项的占位高度与条目间距。
///
/// 指示器按这两个值算上沿（见 [_LibraryRailState._selectedIndex]），条目与
/// 指示器必须读同一份，改一处就够。
const double _itemHeight = 56;
const double _itemGap = 2;
const double _itemPitch = _itemHeight + _itemGap;

/// 指示器滑动的弹簧：M3 Expressive 的 `spatial-fast` 参数（阻尼 0.6 / 刚度 800）。
///
/// 取自 `androidx.compose.material3.MotionScheme` 的 expressive 方案 —— 约 360ms
/// 落定，落点会冲过头一点再收回来。这一档是「小而频繁的位移」用的，正合导航
/// 切换；slow / default（0.8 / 200 / 380）更适合整页转场那种大位移。
///
/// 位置动效一律走弹簧、不走固定曲线：弹簧中途被打断时是从当前速度和位置
/// 接着走，固定曲线只能重新计时。
const _indicatorSpring = SpringDescription(
  mass: 1,
  stiffness: 800,
  damping: 33,
);

/// 过冲的像素目标：3~8px（见 [_springFor]）
///
/// 上限压到 8：再大胶囊就会顶出列表内容区，在首尾两项上看着像被削掉一角。
const double _minOvershoot = 3;
const double _maxOvershoot = 8;

/// 按距离挑阻尼比，让**冲过头的像素数**保持在 4~10px。
///
/// 弹簧的过冲**比例**只由阻尼比决定，与距离无关：官方 0.6 那档是约 10%，
/// 相邻两格 58px 冲 5px 恰到好处，从「音乐」一路弹到「设置」406px 就是 38px——
/// 冲过一整个条目，看着像在甩，还会压到下一项上。所以这里按距离反解阻尼比：
/// 过冲像素钉在 4~10px 之间，短距离还留得住弹跳，长距离不会脱缰。
///
/// 反解用的就是包络 `exp(-πζ/√(1-ζ²)) = f`（f 为过冲比例）。
SpringDescription _springFor(double distance) {
  if (distance <= 1) {
    return _indicatorSpring;
  }
  final double overshoot = (distance * 0.10).clamp(
    _minOvershoot,
    _maxOvershoot,
  );
  final double f = overshoot / distance;
  final double l = -math.log(f) / math.pi;
  final double ratio = l / math.sqrt(1 + l * l);
  return SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 800,
    // 0.5 以下几乎等于永动，0.95 以上就完全没弹性了
    ratio: ratio.clamp(0.5, 0.95),
  );
}

/// 速度换算成拉伸的系数：1px/s 拉 0.012px，最多 12px。
///
/// 移动时沿运动方向拉长、停住收回 56 高，是 Expressive 里「东西有惯性」的
/// 那点暗示；离手太快反而不像在做界面。
const double _stretchPerSpeed = 0.007;
const double _maxStretch = 8;

/// 选中态的背景：一块跟着选中项走的胶囊。
///
/// 以前是每个条目各自一块 `Material`（选中涂 secondaryContainer、其余透明），
/// 切分区只能「一块熄、一块亮」。抽到条目下面之后它能在两项之间移动，
/// 切换方向一眼看得出来。
class _RailIndicator extends StatelessWidget {
  const _RailIndicator();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondaryContainer,
        // 半径取高度的一半：展开时是两端半圆的胶囊；收起后可用宽度也是 56，
        // 正好变成一个正圆
        borderRadius: BorderRadius.circular(_itemHeight / 2),
      ),
    );
  }
}

class _RailItem extends StatefulWidget {
  const _RailItem({
    required this.section,
    required this.expanded,
    required this.showLabel,
    required this.selected,
    required this.onTap,
  });

  final LibrarySection section;
  final bool expanded;
  final bool showLabel;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> {
  /// 鼠标是否停在这一项上
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final LibrarySection section = widget.section;
    final bool selected = widget.selected;

    // **悬停不铺底色**。原来的悬停高亮是一块和选中态同形状的胶囊：两枚叠在
    // 一起既碍眼，又因为条目在树里排在指示器之后、画在它上面，把飞过去的
    // 弹簧整个遮住。改成「图标与文字提亮一档」，全屏就只剩一枚胶囊。
    final Color base = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    final Color lit = selected ? base : scheme.onSurface;

    // 占位高度固定 56：位置不动，收起过程中八个条目不会上下挪（那就是「抖」），
    // 指示器按同一份高度算上沿也才准。
    final Widget item = SizedBox(
      height: _itemHeight,
      child: Center(
        // Center 给的是松约束，这里摊开撑满可用宽，否则 Material 会缩到
        // OverflowBox 的固有宽度（220）而溢出条目
        child: SizedBox(
          width: double.infinity,
          child: Material(
            key: ValueKey<String>('rail-capsule-${section.name}'),
            // 底色由条目下面那块会走的指示器负责（见 [_RailIndicator]）：
            // 这里只留一层透明的 Material 托住 ink，并把水道裁成胶囊形状
            color: Colors.transparent,
            shape: const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              // 状态层一律不画：它的形状就是一整枚胶囊，和选中态那枚同一副
              // 轮廓，叠上去只会打架；水波纹也一并关掉，点下去由胶囊自己动
              hoverColor: Colors.transparent,
              highlightColor: Colors.transparent,
              splashFactory: NoSplash.splashFactory,
              child: MouseRegion(
                onEnter: (PointerEnterEvent _) =>
                    setState(() => _hovered = true),
                onExit: (PointerExitEvent _) =>
                    setState(() => _hovered = false),
                child: Container(
                  // 高度两态一致：展开 56 高的胶囊、收起 56×56 的正圆，
                  // 两端半圆半径都是 28，形状才对得上。左内边距 16 与外面
                  // 那层 8 相加是 24，图标始终停在 x=36，这一层不需要动画
                  height: _itemHeight,
                  padding: const EdgeInsets.only(
                    left: Spacing.md,
                    right: Spacing.sm,
                  ),
                  // 内容按固有宽度布局、交给外层裁剪：动画中途容器比文字窄时，
                  // 若让 Row 去挤，Text 在极窄约束下会撑破布局并触发溢出断言。
                  // 用 OverflowBox 而不是 UnconstrainedBox：后者会自己报溢出。
                  child: ClipRect(
                    child: OverflowBox(
                      alignment: Alignment.centerLeft,
                      minWidth: 0,
                      maxWidth: LibraryRail.expandedWidth,
                      minHeight: 0,
                      maxHeight: _itemHeight,
                      child: TweenAnimationBuilder<double>(
                        // 悬停提亮做成 120ms 过渡，不是硬切
                        tween: Tween<double>(begin: 0, end: _hovered ? 1 : 0),
                        duration: const Duration(milliseconds: 120),
                        curve: Curves.easeOut,
                        builder:
                            (BuildContext context, double t, Widget? child) {
                              final Color foreground =
                                  Color.lerp(base, lit, t) ?? base;
                              return Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  // 与其它分区图标同尺寸 24；字形即时切换，不做过渡
                                  Icon(
                                    selected
                                        ? section.selectedIcon
                                        : section.icon,
                                    size: 24,
                                    color: foreground,
                                  ),
                                  if (widget.showLabel) ...<Widget>[
                                    const SizedBox(width: Spacing.xs),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 164,
                                      ),
                                      child: AnimatedOpacity(
                                        opacity: widget.expanded ? 1 : 0,
                                        duration: LibraryRail.animationDuration,
                                        curve: Curves.easeInOutCubic,
                                        child: Text(
                                          section.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.clip,
                                          style: theme.textTheme.labelLarge
                                              ?.copyWith(color: foreground),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    return Semantics(
      button: true,
      selected: selected,
      label: section.label,
      // 完全收起后只剩图标，用悬停提示补足名称。
      child: widget.expanded
          ? item
          : Tooltip(message: section.label, child: item),
    );
  }
}
