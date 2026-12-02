import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

/// 一行里「能点的文字」：悬停变主色、垫一层淡底色，点一下跳到别处。
///
/// 播放岛的歌手名、正在播放页的歌手 / 专辑名、专辑详情的歌手名共用这一个。
/// 原来三处各写一套——有的只铺底色、有的划下划线——同一个动作看着像三种东西。
///
/// 只做「文字 + 点击」，不管跳去哪：多艺术家要先弹窗选人这类规则留给调用方。
/// 不可点的地方（没有回调）不要传空 onTap，调用方直接渲染 [Text] 就行——
/// 那样也能少一个永远不响应的热区。
class LinkText extends StatefulWidget {
  const LinkText({
    super.key,
    required this.text,
    required this.style,
    required this.onTap,
    this.tooltip,
    this.minWidth = 0,
  });

  final String text;
  final TextStyle? style;
  final VoidCallback onTap;
  final String? tooltip;

  /// 高亮块的最小宽度：短名字（两个字）单独垫一块会缩成一小坨
  final double minWidth;

  @override
  State<LinkText> createState() => _LinkTextState();
}

class _LinkTextState extends State<LinkText> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Widget label = Text(
      widget.text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _hovered
          ? widget.style?.copyWith(color: scheme.primary)
          : widget.style,
    );

    final Widget link = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (PointerEnterEvent _) => setState(() => _hovered = true),
      onExit: (PointerExitEvent _) => setState(() => _hovered = false),
      child: InkWell(
        // 圆角不能取 Radii.xs(16)：那一档是给卡片用的，套在二十来像素高的
        // 一行字上就成了胶囊，弧线直接切进字里。8 才是这种小块该有的角
        borderRadius: BorderRadius.circular(8),
        hoverColor: scheme.onSurface.withValues(alpha: 0.08),
        onTap: widget.onTap,
        // 左右各留 8、上下 2：高亮块比文字宽出一圈，字才不会被圆角啃掉
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.xs,
            vertical: 2,
          ),
          child: widget.minWidth <= 0
              ? label
              : ConstrainedBox(
                  constraints: BoxConstraints(minWidth: widget.minWidth),
                  child: Align(alignment: Alignment.centerLeft, child: label),
                ),
        ),
      ),
    );
    final String? tooltip = widget.tooltip;
    return tooltip == null
        ? link
        : Tooltip(
            message: tooltip,
            waitDuration: const Duration(milliseconds: 600),
            child: link,
          );
  }
}
