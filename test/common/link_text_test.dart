import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/common/widgets/link_text.dart';
import 'package:lamp_player/src/theme/app_theme.dart';

Future<void> _pump(
  WidgetTester tester, {
  double minWidth = 0,
  VoidCallback? onTap,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(AppTheme.defaultSeed),
      home: Scaffold(
        body: Center(
          child: LinkText(
            key: const ValueKey<String>('link'),
            text: '林间电台',
            style: const TextStyle(fontSize: 14, color: Color(0xFF888888)),
            minWidth: minWidth,
            onTap: onTap ?? () {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

/// 文字当前的颜色与装饰
TextStyle _styleOf(WidgetTester tester) =>
    tester.widget<Text>(find.text('林间电台')).style!;

void main() {
  testWidgets('静止态保持调用方给的原色，不划下划线', (WidgetTester tester) async {
    await _pump(tester);

    final TextStyle style = _styleOf(tester);
    expect(style.color, const Color(0xFF888888));
    expect(style.decoration, isNot(TextDecoration.underline));
  });

  testWidgets('悬停变主色，但不再划下划线', (WidgetTester tester) async {
    await _pump(tester);

    final TestGesture gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await gesture.addPointer(location: tester.getCenter(find.byType(LinkText)));
    await tester.pumpAndSettle();

    final ColorScheme scheme = Theme.of(tester.element(find.byType(LinkText)))
        .colorScheme;
    final TextStyle style = _styleOf(tester);
    expect(style.color, scheme.primary, reason: '悬停提亮到主色');
    // 三处（播放岛 / 正在播放页 / 专辑详情）统一成「提亮 + 淡底色」，
    // 不再用下划线：同一个跳转动作不该有两种长相
    expect(style.decoration, isNot(TextDecoration.underline));

    await gesture.removePointer();
  });

  testWidgets('点击走回调', (WidgetTester tester) async {
    int taps = 0;
    await _pump(tester, onTap: () => taps += 1);

    await tester.tap(find.byType(LinkText));
    await tester.pump();
    expect(taps, 1);
  });

  testWidgets('高亮块比文字宽出一圈，圆角不啃字', (WidgetTester tester) async {
    await _pump(tester);

    final Rect box = tester.getRect(find.byType(LinkText));
    final Rect text = tester.getRect(find.text('林间电台'));
    expect(text.left - box.left, greaterThanOrEqualTo(6));
    expect(box.right - text.right, greaterThanOrEqualTo(6));

    final InkWell ink = tester.widget<InkWell>(find.byType(InkWell));
    expect(ink.borderRadius, isNotNull);
    expect(
      (ink.borderRadius! as BorderRadius).topLeft.x,
      lessThanOrEqualTo(10),
      reason: '16 的角套在一行字上就成了胶囊',
    );
  });

  testWidgets('minWidth 让短名字不至于缩成一小坨', (WidgetTester tester) async {
    await _pump(tester, minWidth: 72);
    expect(
      tester.getRect(find.byType(LinkText)).width,
      greaterThanOrEqualTo(72),
    );
  });
}
