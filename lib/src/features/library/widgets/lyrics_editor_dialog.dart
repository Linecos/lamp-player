import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show FilteringTextInputFormatter, LogicalKeyboardKey, TextInputFormatter;

import '../../../theme/tokens.dart';

/// 一行开头的 LRC 时间标签：`[mm:ss]` / `[mm:ss.xxx]` / `[mm:ss:xxx]`
final RegExp _timeTag = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');

/// 看起来想写时间戳、但格式不对的行（`[数字:` 开头却套不上完整标签）
final RegExp _suspiciousTag = RegExp(r'^\[\d{1,3}:');

/// 这一行是不是逐字行：至少两个标签，且它们后面都跟着字。
///
/// 只看「标签数 ≥ 2」会误伤普通 LRC：`[00:10.00]第一行[00:12.00]` 这种行尾补
/// 结束时刻的写法也是两个标签，但那不是逐字，不该出现「折叠逐字」。
bool _isWordLine(String line) {
  final List<RegExpMatch> tags = _timeTag.allMatches(line).toList();
  if (tags.length < 2) {
    return false;
  }
  int withText = 0;
  for (int i = 0; i < tags.length; i += 1) {
    final int from = tags[i].end;
    final int to = i + 1 < tags.length ? tags[i + 1].start : line.length;
    if (line.substring(from, to).trim().isNotEmpty) {
      withText += 1;
    }
  }
  return withText >= 2;
}

/// 有没有逐字行（同一行里挂了两个以上时间标签）。
///
/// 逐字 LRC / TTML 每句都是一串 `[00:09.354]言[00:09.530]え…`，编辑时看到的是
/// 一串机器标签；这里只用来决定要不要露出「折叠逐字」按钮。普通 LRC 不会命中。
bool hasWordTimestamps(String text) {
  for (final String line in text.split('\n')) {
    if (_isWordLine(line)) {
      return true;
    }
  }
  return false;
}

/// 把逐字行折成整行：只留第一个时间标签，其余标签删掉、文字保留。
///
/// `[00:09.354]言[00:09.530]え[00:09.682]ば` → `[00:09.354]言えば`
/// 只有整行时间（一个标签）的行原样不动，所以原文行与译文行折叠后仍然并列。
String foldWordTimestamps(String text) {
  final List<String> lines = <String>[];
  for (final String line in text.split('\n')) {
    final List<RegExpMatch> tags = _timeTag.allMatches(line).toList();
    if (!_isWordLine(line)) {
      lines.add(line);
      continue;
    }
    final StringBuffer buffer = StringBuffer();
    int cursor = 0;
    for (int i = 0; i < tags.length; i += 1) {
      final RegExpMatch tag = tags[i];
      buffer.write(line.substring(cursor, tag.start));
      if (i == 0) {
        buffer.write(tag.group(0));
      }
      cursor = tag.end;
    }
    buffer.write(line.substring(cursor));
    lines.add(buffer.toString());
  }
  return lines.join('\n');
}

/// 第一个时间戳格式不对的行号（1 起）；没有返回 0。
///
/// 只挑「以 `[数字:` 开头却套不上完整标签」的行：`[ti:夜航]` 这类元信息标签
/// 不以数字开头，不会被误判。
int firstInvalidTimestampLine(String text) {
  final List<String> lines = text.split('\n');
  for (int i = 0; i < lines.length; i += 1) {
    final String line = lines[i].trimLeft();
    if (_suspiciousTag.hasMatch(line) && !line.startsWith(_timeTag)) {
      return i + 1;
    }
  }
  return 0;
}

/// 时间标签换算成毫秒：`[mm:ss.xx]` 的两位小数是百分秒（Rust 侧同一套规则：
/// 一位 ×100、两位 ×10、三位原样）。
int _tagMs(RegExpMatch tag) {
  final int minutes = int.parse(tag.group(1)!);
  final int seconds = int.parse(tag.group(2)!);
  // 补到三位再取前三位：`.5` → 500、`.50` → 500、`.345` → 345
  final String digits = (tag.group(3) ?? '').padRight(3, '0');
  final int millis = int.parse(digits.substring(0, 3));
  return (minutes * 60 + seconds) * 1000 + millis;
}

/// 光标所在那一句的起始时刻（毫秒）。
///
/// 试听要从「正在改的这一句」开始放：光标前最近的带标签行就是它；前面一行
/// 标签都没有（比如光标停在纯文本行）就往后找第一行，再没有就是 0。
@visibleForTesting
int cursorLineStartMs(String text, int offset) {
  final int at = offset.clamp(0, text.length);
  final List<String> lines = text.split('\n');

  // 光标落在第几行：按累计长度数，不能截断前缀——光标常常停在一行中间，
  // 截出来的半行标签不完整，就找不到这一句了
  int index = lines.length - 1;
  int lineStart = 0;
  for (int i = 0; i < lines.length; i += 1) {
    final int lineEnd = lineStart + lines[i].length;
    if (at <= lineEnd) {
      index = i;
      break;
    }
    lineStart = lineEnd + 1;
  }

  for (int i = index; i >= 0; i -= 1) {
    final RegExpMatch? tag = _timeTag.firstMatch(lines[i]);
    if (tag != null) {
      return _tagMs(tag);
    }
  }
  for (int i = index + 1; i < lines.length; i += 1) {
    final RegExpMatch? tag = _timeTag.firstMatch(lines[i]);
    if (tag != null) {
      return _tagMs(tag);
    }
  }
  return 0;
}

/// 歌词编辑子窗：改文本 + 整体平移时间戳。
///
/// 从「编辑音频信息」界面里点「编辑歌词…」进来。单独一个窗，是因为歌词
/// 天生占地方（一屏几十行），和八个单行输入框抢同一层次只会谁都看不清。
///
/// 关闭时用 `Navigator.pop<String>` 把**新文本**带回父窗；「取消」返回 null，
/// 父窗据此决定要不要覆盖自己手里的那份。
class LyricsEditorDialog extends StatefulWidget {
  const LyricsEditorDialog({
    super.key,
    required this.lyricsText,
    required this.lyricsSource,
    required this.embedTarget,
    required this.onShiftLyrics,
    this.onPreview,
    this.onStopPreview,
  });

  /// 进来时的歌词原文（LRC / TTML 原样，可为空）
  final String lyricsText;

  /// 来源：`sidecar`（同名 `.lrc` / `.ttml`）/ `embedded`（音频标签）/ `none`
  final String lyricsSource;

  /// 上一层选的写入位置：true = 音频标签，false = 同名 `.lrc`。
  ///
  /// 子窗只负责改文本，落盘在上一层做；这里读它只是为了把「保存到哪儿」
  /// 说清楚，免得改完才发现写错了地方。
  final bool embedTarget;

  /// 整体平移时间戳：返回平移后的新文本（负数提前、正数延后）
  final Future<String> Function(String text, int deltaMs) onShiftLyrics;

  /// 试听：把这首歌定位到 [positionMs] 并放起来；为空时不显示试听按钮。
  ///
  /// 调偏移是「改完得听一下才知道对不对」的活，来回切播放页太慢。
  final Future<void> Function(int positionMs)? onPreview;

  /// 停止试听（暂停）
  final VoidCallback? onStopPreview;

  @override
  State<LyricsEditorDialog> createState() => _LyricsEditorDialogState();
}

/// 偏移量的单位：秒允许小数，毫秒按整数算
enum _OffsetUnit { seconds, millis }

class _LyricsEditorDialogState extends State<LyricsEditorDialog> {
  late final TextEditingController _lyrics = TextEditingController(
    text: widget.lyricsText,
  );

  /// 偏移量：一个带符号的输入框，正数延后、负数提前。
  ///
  /// 以前拆成「秒」「毫秒」两格 + 提前/延后两个按钮：两个窄输入框和旁边的
  /// 分段按钮长得一模一样，用户以为「秒 / 毫秒」也是切换按钮，实际却是要打字。
  final TextEditingController _offset = TextEditingController();
  _OffsetUnit _unit = _OffsetUnit.seconds;

  /// 编辑区的滚动位置：应用平移后要回到原处，不能把人甩到文末
  final ScrollController _scroll = ScrollController();

  /// 上一次的文本，给「撤销」用（折叠逐字、平移时间轴都会写一份）
  String? _undoText;

  /// 折叠前的逐字原文；非空表示当前是折叠态，可以展开回去
  String? _unfoldText;

  /// 我们最后一次替用户写进去的文本。
  ///
  /// 正文一旦和它不一样，说明用户自己动过手：折叠 / 平移留下的撤销与展开
  /// 都作废，否则一按就把刚改的内容盖掉。
  String? _baseline;

  /// 上次因为格式问题被拦下的文本：同一份再点一次「确定」就放行
  String? _blockedText;

  bool _shifting = false;

  /// 试听中：按钮切成「停止」。外部暂停不会同步回来，这里只表示「这次试听
  /// 还没被叫停」——够用，且不必为它接一条播放状态流
  bool _previewing = false;

  String? _error;

  @override
  void initState() {
    super.initState();
    _baseline = _lyrics.text;
    _lyrics.addListener(_onTextEdited);
  }

  @override
  void dispose() {
    _lyrics.removeListener(_onTextEdited);
    _lyrics.dispose();
    _offset.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onTextEdited() {
    if (_baseline == null || _lyrics.text == _baseline) {
      return;
    }
    setState(() {
      _baseline = null;
      _undoText = null;
      _unfoldText = null;
      _error = null;
    });
  }

  /// 把输入框里的数字换算成毫秒增量；没填或为 0 时返回 null
  int? _deltaMs() {
    final double? value = double.tryParse(_offset.text.trim());
    if (value == null || value == 0) {
      return null;
    }
    final double millis = _unit == _OffsetUnit.seconds ? value * 1000 : value;
    return millis.round();
  }

  /// 用 [next] 替换正文，并尽量把光标与滚动位置留在原处
  void _replaceText(
    String next, {
    required TextSelection selection,
    required double scroll,
  }) {
    // 先认下这一版，再写进 controller：写的时候会触发监听，晚一步就会被
    // 当成「用户手改」，撤销栈立刻被清掉
    _baseline = next;
    _lyrics.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(
        offset: selection.baseOffset.clamp(0, next.length),
      ),
    );
    // 平移后每行长短会变（`[00:08.80]` → `[00:09.80]` 通常同长，但跨位时会差一），
    // 位置只能尽力还原；下一帧再对齐滚动，避免被 TextField 自己重置
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) {
        return;
      }
      _scroll.jumpTo(scroll.clamp(0, _scroll.position.maxScrollExtent));
    });
  }

  Future<void> _applyOffset() async {
    if (_shifting) {
      return;
    }
    final int? delta = _deltaMs();
    if (delta == null) {
      setState(() => _error = '先填偏移量：正数延后、负数提前');
      return;
    }
    setState(() {
      _shifting = true;
      _error = null;
    });
    final TextSelection selection = _lyrics.selection;
    final double scroll = _scroll.hasClients ? _scroll.offset : 0;
    try {
      final String before = _lyrics.text;
      final String after = await widget.onShiftLyrics(before, delta);
      if (!mounted) {
        return;
      }
      setState(() {
        if (after == before) {
          // 没有时间戳可动（纯文本歌词 / 已经夹到 0）：说清楚，别让人以为点坏了
          _error = '这段歌词里没有可平移的时间戳，或平移后没有变化';
        } else {
          _undoText = before;
          _replaceText(after, selection: selection, scroll: scroll);
          _offset.clear();
        }
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error = '平移时间戳失败：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _shifting = false);
      }
    }
  }

  /// 把逐字标签折成整行；折叠前的文本进撤销栈，也留着给「展开逐字」
  void _foldWords() {
    final String before = _lyrics.text;
    final String after = foldWordTimestamps(before);
    if (after == before) {
      setState(() => _error = '这段歌词里没有逐字时间戳');
      return;
    }
    final TextSelection selection = _lyrics.selection;
    final double scroll = _scroll.hasClients ? _scroll.offset : 0;
    setState(() {
      _undoText = before;
      _unfoldText = before;
      _error = null;
      _replaceText(after, selection: selection, scroll: scroll);
    });
  }

  /// 展开回折叠前的逐字文本
  void _unfoldWords() {
    final String? original = _unfoldText;
    if (original == null) {
      return;
    }
    final TextSelection selection = _lyrics.selection;
    final double scroll = _scroll.hasClients ? _scroll.offset : 0;
    setState(() {
      _undoText = _lyrics.text;
      _unfoldText = null;
      _error = null;
      _replaceText(original, selection: selection, scroll: scroll);
    });
  }

  void _undo() {
    final String? previous = _undoText;
    if (previous == null) {
      return;
    }
    final TextSelection selection = _lyrics.selection;
    final double scroll = _scroll.hasClients ? _scroll.offset : 0;
    setState(() {
      _undoText = null;
      _error = null;
      _replaceText(previous, selection: selection, scroll: scroll);
    });
  }

  /// 试听 / 停止试听
  Future<void> _togglePreview() async {
    final Future<void> Function(int)? preview = widget.onPreview;
    if (preview == null) {
      return;
    }
    if (_previewing) {
      widget.onStopPreview?.call();
      setState(() => _previewing = false);
      return;
    }
    setState(() {
      _previewing = true;
      _error = null;
    });
    try {
      await preview(
        cursorLineStartMs(_lyrics.text, _lyrics.selection.baseOffset),
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _previewing = false;
          _error = '试听失败：$error';
        });
      }
    }
  }

  /// 关闭并把文本带回上一层（不写盘）
  void _finish() {
    final int badLine = firstInvalidTimestampLine(_lyrics.text);
    if (badLine > 0 && _blockedText != _lyrics.text) {
      setState(() {
        _blockedText = _lyrics.text;
        _error = '第 $badLine 行时间戳格式不对（应为 [mm:ss.xxx]）；确认无误再点一次「确定」';
      });
      return;
    }
    Navigator.of(context).pop(_lyrics.text);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Size viewport = MediaQuery.sizeOf(context);

    final double width = math.min(820, math.max(460, viewport.width - 96));
    final double height = math.min(620, math.max(360, viewport.height - 96));

    return Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.all(48),
      child: SizedBox(
        width: width,
        height: height,
        child: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            // 键盘流：改完直接 Ctrl+Enter 确定，不必去够右下角
            const SingleActivator(LogicalKeyboardKey.enter, control: true):
                _finish,
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.lg,
                    Spacing.lg,
                    Spacing.lg,
                    Spacing.md,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      // 高度写死：按钮有/无不该把下面的编辑区顶得上下跳
                      SizedBox(
                        height: 40,
                        child: Row(
                          children: <Widget>[
                            Text('编辑歌词', style: theme.textTheme.titleMedium),
                            const SizedBox(width: Spacing.xs),
                            _sourceChip(theme, scheme),
                            const Spacer(),
                            // 有逐字行给「折叠」，折完给「展开」；手动改过折叠结果
                            // 就不再提供展开（会把改动盖掉）
                            ValueListenableBuilder<TextEditingValue>(
                              valueListenable: _lyrics,
                              builder:
                                  (
                                    BuildContext context,
                                    TextEditingValue value,
                                    Widget? _,
                                  ) {
                                    if (_unfoldText != null &&
                                        value.text == _baseline) {
                                      return TextButton.icon(
                                        key: const ValueKey<String>(
                                          'lyrics-unfold-words',
                                        ),
                                        onPressed: _unfoldWords,
                                        icon: const Icon(
                                          Icons.expand,
                                          size: 16,
                                        ),
                                        label: const Text('展开逐字'),
                                      );
                                    }
                                    if (!hasWordTimestamps(value.text)) {
                                      return const SizedBox.shrink();
                                    }
                                    return TextButton.icon(
                                      key: const ValueKey<String>(
                                        'lyrics-fold-words',
                                      ),
                                      onPressed: _foldWords,
                                      icon: const Icon(
                                        Icons.compress,
                                        size: 16,
                                      ),
                                      label: const Text('折叠逐字'),
                                    );
                                  },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: Spacing.sm),
                      Expanded(
                        child: TextField(
                          key: const ValueKey<String>('lyrics-editor'),
                          controller: _lyrics,
                          scrollController: _scroll,
                          expands: true,
                          maxLines: null,
                          minLines: null,
                          textAlignVertical: TextAlignVertical.top,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            // 等宽字体：时间戳与文本对得齐，改偏移时一眼看出哪行变了
                            fontFamily: 'Consolas',
                            height: 1.5,
                          ),
                          decoration: const InputDecoration(
                            hintText: '还没有歌词。可以直接粘贴 LRC 文本…',
                            contentPadding: EdgeInsets.all(Spacing.sm),
                          ),
                        ),
                      ),
                      const SizedBox(height: Spacing.sm),
                      if (_error != null) ...<Widget>[
                        Text(
                          _error!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                        const SizedBox(height: Spacing.xs),
                      ],
                      _buildControlRow(theme, scheme),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 歌词来源小标签：告诉用户保存会落到哪个文件
  Widget _sourceChip(ThemeData theme, ColorScheme scheme) {
    final String targetLabel = widget.embedTarget ? '音频标签' : '同名 .lrc';
    final (String label, String tip) = switch (widget.lyricsSource) {
      'sidecar' => ('来自 .lrc', '保存时写入$targetLabel'),
      'embedded' => ('来自文件内嵌', '保存时写入$targetLabel'),
      _ => ('暂无歌词', '保存时写入$targetLabel'),
    };
    return Tooltip(
      message: tip,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.xs,
          vertical: 2,
        ),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(Radii.sm),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  /// 底部一整行：偏移控件在左，取消 / 确定贴右。
  ///
  /// 左边那组用 [Wrap]：窗口够宽时一行放得下，和按钮同一行；窄窗口自己折行，
  /// 按钮不会被挤出去。
  Widget _buildControlRow(ThemeData theme, ColorScheme scheme) {
    return Row(
      // 窄窗口左侧会折成两行，按钮对齐最下面那一行，不当中间那块被夹住的
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Expanded(
          child: Wrap(
            spacing: Spacing.sm,
            runSpacing: Spacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (widget.onPreview != null)
                IconButton.filledTonal(
                  key: const ValueKey<String>('lyrics-preview'),
                  onPressed: _togglePreview,
                  tooltip: _previewing ? '停止试听' : '试听光标所在这一句',
                  icon: Icon(_previewing ? Icons.pause : Icons.play_arrow),
                  visualDensity: VisualDensity.compact,
                ),
              Text('整体偏移', style: theme.textTheme.labelLarge),
              Tooltip(
                // 不写占位数字：`±1.2` 看着像默认值，容易让人以为要填 1.2
                message: '正数延后，负数提前',
                child: SizedBox(
                  width: 96,
                  child: TextField(
                    key: const ValueKey<String>('lyrics-offset'),
                    controller: _offset,
                    keyboardType: const TextInputType.numberWithOptions(
                      signed: true,
                      decimal: true,
                    ),
                    inputFormatters: <TextInputFormatter>[
                      FilteringTextInputFormatter.allow(RegExp(r'[0-9.\-]')),
                    ],
                    onSubmitted: (_) => _applyOffset(),
                    decoration: const InputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                        vertical: Spacing.sm,
                      ),
                    ),
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ),
              SegmentedButton<_OffsetUnit>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: const <ButtonSegment<_OffsetUnit>>[
                  ButtonSegment<_OffsetUnit>(
                    value: _OffsetUnit.seconds,
                    label: Text('秒'),
                  ),
                  ButtonSegment<_OffsetUnit>(
                    value: _OffsetUnit.millis,
                    label: Text('毫秒'),
                  ),
                ],
                selected: <_OffsetUnit>{_unit},
                onSelectionChanged: (Set<_OffsetUnit> value) =>
                    setState(() => _unit = value.first),
              ),
              IconButton.outlined(
                key: const ValueKey<String>('lyrics-apply'),
                onPressed: _shifting ? null : _applyOffset,
                tooltip: '应用偏移',
                icon: const Icon(Icons.fast_rewind),
                visualDensity: VisualDensity.compact,
              ),
              // 平移和折叠都会盖掉原文，给一次反悔的机会
              IconButton(
                key: const ValueKey<String>('lyrics-undo'),
                onPressed: _undoText == null ? null : _undo,
                tooltip: '撤销上次折叠或平移',
                icon: const Icon(Icons.undo),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
        const SizedBox(width: Spacing.sm),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        const SizedBox(width: Spacing.xs),
        FilledButton(
          onPressed: _shifting ? null : _finish,
          child: const Text('确定'),
        ),
      ],
    );
  }
}
