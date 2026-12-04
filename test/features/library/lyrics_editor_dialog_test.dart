import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/features/library/widgets/lyrics_editor_dialog.dart';

const String _lrc = '[ti:夜航]\n[00:10.00]第一行\n[00:20.00]第二行\n';

/// 逐字行 + 同时间的译文行：编辑时最常见的噪音源
const String _wordLrc =
    '[00:09.354]言[00:09.530]え[00:09.682]ば\n'
    '[00:09.354]感觉越说越像个傻瓜似的\n';

/// 子窗 `Navigator.pop` 带回来的值（取消为 null）
String? _result;
bool _closed = false;

/// 打开子窗：走 `showDialog` 而不是直接塞进 `Scaffold`，
/// 这样 pop 的返回值能真的被接住（测「取消」与「确定」都靠它）
Future<void> _open(
  WidgetTester tester, {
  String lyrics = _lrc,
  String source = 'sidecar',
  bool embedTarget = false,
  Future<String> Function(String text, int deltaMs)? onShiftLyrics,
  Future<void> Function(int positionMs)? onPreview,
  VoidCallback? onStopPreview,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => TextButton(
            onPressed: () async {
              _result = await showDialog<String>(
                context: context,
                builder: (BuildContext _) => LyricsEditorDialog(
                  lyricsText: lyrics,
                  lyricsSource: source,
                  embedTarget: embedTarget,
                  onShiftLyrics:
                      onShiftLyrics ?? (String text, int deltaMs) async => text,
                  onPreview: onPreview,
                  onStopPreview: onStopPreview,
                ),
              );
              _closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void _bigWindow(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 来源小标签的 tooltip：说明保存会落到哪儿
String? _chipMessage(WidgetTester tester) {
  return tester
      .widget<Tooltip>(
        find.ancestor(of: find.text('来自 .lrc'), matching: find.byType(Tooltip)),
      )
      .message;
}

/// 编辑区里的正文
String _editorText(WidgetTester tester) => tester
    .widget<TextField>(find.byKey(const ValueKey<String>('lyrics-editor')))
    .controller!
    .text;

void main() {
  setUp(() {
    _result = null;
    _closed = false;
  });

  testWidgets('来源标签说明旁载歌词会写成 .lrc', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);
    expect(_chipMessage(tester), '保存时写入同名 .lrc');
  });

  testWidgets('选了内嵌时，来源标签说明写进音频标签', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, embedTarget: true);
    expect(_chipMessage(tester), '保存时写入音频标签');
  });

  testWidgets('预填原文，标题与来源都在', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);

    expect(find.text('编辑歌词'), findsOneWidget);
    expect(find.text('来自 .lrc'), findsOneWidget);
    expect(_editorText(tester), _lrc);
  });

  testWidgets('填 -1.2 秒：按 -1200ms 平移并替换文本', (WidgetTester tester) async {
    _bigWindow(tester);

    int? delta;
    String? received;
    await _open(
      tester,
      onShiftLyrics: (String text, int deltaMs) async {
        delta = deltaMs;
        received = text;
        return text.replaceAll('[00:10.00]', '[00:08.80]');
      },
    );

    // 一个带符号的输入框：负号就是「提前」，不再有单独的方向按钮
    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-offset')),
      '-1.2',
    );
    await tester.tap(find.byKey(const ValueKey<String>('lyrics-apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(delta, -1200, reason: '默认单位是秒，-1.2 秒 = 提前 1200ms');
    expect(received, _lrc, reason: '要把当前编辑器里的全文交出去');
    expect(_editorText(tester), contains('[00:08.80]'));

    // 平移成功后输入框清空，避免连点两次却以为是同一次
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey<String>('lyrics-offset')),
          )
          .controller!
          .text,
      '',
    );
  });

  testWidgets('正数就是延后，单位切到毫秒时按毫秒算', (WidgetTester tester) async {
    _bigWindow(tester);

    int? delta;
    await _open(
      tester,
      onShiftLyrics: (String text, int deltaMs) async {
        delta = deltaMs;
        return text;
      },
    );

    await tester.tap(find.text('毫秒'));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-offset')),
      '250',
    );
    await tester.tap(find.byKey(const ValueKey<String>('lyrics-apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(delta, 250);
    // 文本没变（stub 原样返回）：要提示「没有可平移的时间戳」，别让人以为点坏了
    expect(find.textContaining('没有可平移的时间戳'), findsOneWidget);
  });

  testWidgets('没填偏移就点应用：提示先填数字', (WidgetTester tester) async {
    _bigWindow(tester);

    int calls = 0;
    await _open(
      tester,
      onShiftLyrics: (String text, int deltaMs) async {
        calls += 1;
        return text;
      },
    );

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-apply')));
    await tester.pump();

    expect(calls, 0);
    expect(find.textContaining('先填偏移量'), findsOneWidget);
  });

  testWidgets('平移之后光标留在原处，不跳到文末', (WidgetTester tester) async {
    _bigWindow(tester);

    await _open(
      tester,
      onShiftLyrics: (String text, int deltaMs) async =>
          text.replaceAll('[00:10.00]', '[00:09.00]'),
    );

    final TextEditingController controller = tester
        .widget<TextField>(find.byKey(const ValueKey<String>('lyrics-editor')))
        .controller!;
    controller.selection = const TextSelection.collapsed(offset: 5);

    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-offset')),
      '-1',
    );
    await tester.tap(find.byKey(const ValueKey<String>('lyrics-apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(controller.selection.baseOffset, 5, reason: '改完还得接着看刚才那一行');
  });

  testWidgets('折叠逐字：只留第一个标签，还能展开回去', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, lyrics: _wordLrc);

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-fold-words')));
    await tester.pump();

    expect(_editorText(tester), '[00:09.354]言えば\n[00:09.354]感觉越说越像个傻瓜似的\n');
    // 折完按钮就地变成「展开」：只折不能回，等于单向丢数据
    expect(
      find.byKey(const ValueKey<String>('lyrics-fold-words')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('lyrics-unfold-words')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-unfold-words')));
    await tester.pump();
    expect(_editorText(tester), _wordLrc);
    // 展开后又可以折
    expect(
      find.byKey(const ValueKey<String>('lyrics-fold-words')),
      findsOneWidget,
    );
  });

  testWidgets('折叠后手动改过内容，就不再给展开', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, lyrics: _wordLrc);

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-fold-words')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-editor')),
      '[00:09.354]改过了\n',
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey<String>('lyrics-unfold-words')),
      findsNothing,
      reason: '展开会把改动盖掉',
    );
  });

  testWidgets('折叠后手动改过，撤销也不再可用（免得盖掉新改动）', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, lyrics: _wordLrc);

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-fold-words')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-editor')),
      '[00:09.354]自己改的\n',
    );
    await tester.pump();

    final IconButton undo = tester.widget<IconButton>(
      find.byKey(const ValueKey<String>('lyrics-undo')),
    );
    expect(undo.onPressed, isNull, reason: '撤销会把刚改的盖掉');
  });

  testWidgets('撤销把折叠前的文本放回来', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, lyrics: _wordLrc);

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-fold-words')));
    await tester.pump();
    expect(_editorText(tester), isNot(_wordLrc));

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-undo')));
    await tester.pump();
    expect(_editorText(tester), _wordLrc);
  });

  testWidgets('折叠/展开时编辑区不会上下跳', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester, lyrics: _wordLrc);

    double editorTop() =>
        tester.getRect(find.byKey(const ValueKey<String>('lyrics-editor'))).top;
    final double before = editorTop();

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-fold-words')));
    await tester.pump();
    expect(editorTop(), closeTo(before, 0.5), reason: '按钮出现不该把编辑区顶上去');

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-unfold-words')));
    await tester.pump();
    expect(editorTop(), closeTo(before, 0.5));
  });

  testWidgets('没有逐字行时两个按钮都不出现', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);
    expect(
      find.byKey(const ValueKey<String>('lyrics-fold-words')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('lyrics-unfold-words')),
      findsNothing,
    );
  });

  testWidgets('时间戳格式不对先拦一次，再点确定放行', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);

    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-editor')),
      '[00:123]坏行\n',
    );
    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pump();

    expect(_closed, isFalse, reason: '第一次只提示，不关窗');
    expect(find.textContaining('时间戳格式不对'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(_result, '[00:123]坏行\n', reason: '确认无误就放行');
  });

  testWidgets('点确定把新文本带回去', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);

    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-editor')),
      '[00:10.00]改过的\n',
    );
    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(_closed, isTrue);
    expect(_result, '[00:10.00]改过的\n');
    expect(find.byType(LyricsEditorDialog), findsNothing);
  });

  testWidgets('点取消返回 null，等于没改', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);

    await tester.enterText(
      find.byKey(const ValueKey<String>('lyrics-editor')),
      '[00:10.00]不该带回去\n',
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(_closed, isTrue);
    expect(_result, isNull);
  });

  testWidgets('试听用光标所在那一句的时间戳，再点停止', (WidgetTester tester) async {
    _bigWindow(tester);
    int? asked;
    int stops = 0;
    await _open(
      tester,
      lyrics: '[00:10.00]第一行\n[00:20.00]第二行\n',
      onPreview: (int positionMs) async => asked = positionMs,
      onStopPreview: () => stops += 1,
    );

    // 光标放到第二行
    tester
        .widget<TextField>(find.byKey(const ValueKey<String>('lyrics-editor')))
        .controller!
        .selection = const TextSelection.collapsed(
      offset: 20,
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-preview')));
    await tester.pump();
    expect(asked, 20000);
    expect(find.byIcon(Icons.pause), findsOneWidget, reason: '试听中显示暂停');

    await tester.tap(find.byKey(const ValueKey<String>('lyrics-preview')));
    await tester.pump();
    expect(stops, 1);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget, reason: '停下来后回到播放图标');
  });

  testWidgets('没有试听回调时不显示试听按钮', (WidgetTester tester) async {
    _bigWindow(tester);
    await _open(tester);
    expect(find.byKey(const ValueKey<String>('lyrics-preview')), findsNothing);
  });

  test('光标所在行的时间戳换算成毫秒', () {
    const String text = '[00:10.50]第一行\n[00:20.00]第二行\n';
    expect(cursorLineStartMs(text, 0), 10500, reason: '两位小数是百分秒');
    expect(cursorLineStartMs(text, 5), 10500, reason: '行中间仍算这一行');
    expect(cursorLineStartMs(text, 20), 20000);
    // 光标停在纯文本行：往上找最近的标签
    expect(cursorLineStartMs('纯文本\n[00:30.00]带标签\n', 2), 30000);
    expect(cursorLineStartMs('纯文本\n', 0), 0, reason: '一个标签都没有');
  });

  test('折叠逐字只动多标签行，单标签行原样保留', () {
    const String text =
        '[00:01.000]整行一句\n'
        '[00:02.000]逐[00:02.300]字[00:02.600]行\n'
        '[ti:标题]\n';
    expect(
      foldWordTimestamps(text),
      '[00:01.000]整行一句\n'
      '[00:02.000]逐字行\n'
      '[ti:标题]\n',
    );
  });

  test('行尾只有时间的空标签不算逐字行', () {
    // 普通 LRC 也会在一行里出现两个标签（末尾补结束时刻），那不是逐字
    const String plain = '[00:10.00]第一行[00:12.00]\n';
    expect(hasWordTimestamps(plain), isFalse);
    expect(foldWordTimestamps(plain), plain);
    expect(hasWordTimestamps('[00:10.00]逐[00:10.30]字\n'), isTrue);
  });

  test('格式校验只挑像时间戳又不像的行', () {
    expect(firstInvalidTimestampLine('[00:10.00]好行\n'), 0);
    expect(firstInvalidTimestampLine('[ti:标题]\n[ar:某人]\n'), 0);
    expect(firstInvalidTimestampLine('[00:10.00]好行\n[00:123]坏行\n'), 2);
  });
}
