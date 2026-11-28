import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lamp_player/src/features/library/widgets/library_rail.dart';
import 'package:lamp_player/src/theme/app_theme.dart';

/// 像曲库页那样：点了就带着新分区重建
class _Host extends StatefulWidget {
  const _Host({required this.initial});

  final LibrarySection initial;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late LibrarySection _section = widget.initial;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: AppTheme.dark(AppTheme.defaultSeed),
      home: Scaffold(
        body: SizedBox(
          height: 700,
          child: LibraryRail(
            expanded: true,
            section: _section,
            onSelect: (LibrarySection s) => setState(() => _section = s),
            onToggle: () {},
          ),
        ),
      ),
    );
  }
}

/// 外部改分区：直接换 widget 重建，不走点击（会话恢复就是这条路）
Widget _external(LibrarySection section) => MaterialApp(
  theme: AppTheme.dark(AppTheme.defaultSeed),
  home: Scaffold(
    body: SizedBox(
      height: 700,
      child: LibraryRail(
        expanded: true,
        section: section,
        onSelect: (LibrarySection _) {},
        onToggle: () {},
      ),
    ),
  ),
);

void main() {
  testWidgets('外部改分区直接就位，用户点了才弹', (WidgetTester tester) async {
    await tester.pumpWidget(const _Host(initial: LibrarySection.music));
    await tester.pumpAndSettle();
    final Finder indicator = find.byKey(
      const ValueKey<String>('rail-indicator'),
    );
    final double start = tester.getCenter(indicator).dy;

    // 会话恢复会直接改 section，那不是「切换」：胶囊应该当帧就位，
    // 不能从「音乐」那格一路弹下来
    await tester.pumpWidget(_external(LibrarySection.settings));
    await tester.pump();
    expect(
      tester.getCenter(indicator).dy,
      closeTo(start + 7 * 58, 0.5),
      reason: '外部改分区不弹，直接落到目标项',
    );

    // 用户点的那一下才该弹
    await tester.pumpWidget(const _Host(initial: LibrarySection.music));
    await tester.pumpAndSettle();
    await tester.tap(find.text('歌单').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 48));
    final double mid = tester.getCenter(indicator).dy;
    expect(mid, greaterThan(start + 2), reason: '已经开始走');
    expect(mid, lessThan(start + 58), reason: '48ms 还在路上');

    await tester.pumpAndSettle();
    expect(tester.getCenter(indicator).dy, closeTo(start + 58, 0.5));
  });

  testWidgets('跨七项时不会甩过头', (WidgetTester tester) async {
    await tester.pumpWidget(const _Host(initial: LibrarySection.music));
    await tester.pumpAndSettle();
    final Finder indicator = find.byKey(
      const ValueKey<String>('rail-indicator'),
    );
    final double start = tester.getCenter(indicator).dy;
    final double target = start + 7 * 58;

    await tester.tap(find.text('设置').last);
    await tester.pump();
    double far = start;
    for (int i = 0; i < 30; i += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      final double y = tester.getCenter(indicator).dy;
      if (y > far) {
        far = y;
      }
    }

    // 过冲的比例只由阻尼比决定，跨七项按官方 0.6 会冲 38px、压到下一项上。
    // 现在按距离反解阻尼比，把过冲像素钉在 8px 以内
    expect(
      far - target,
      lessThan(10),
      reason: '跨七项最多冲 8px 上下（实测 ${far - target}px）',
    );
    expect(far, greaterThan(target), reason: '仍然要有回弹，不是干脆停住');

    await tester.pumpAndSettle();
    expect(tester.getCenter(indicator).dy, closeTo(target, 0.5));
  });

  testWidgets('条目不铺悬浮底色，悬停只把图标与文字提亮', (WidgetTester tester) async {
    await tester.pumpWidget(const _Host(initial: LibrarySection.music));
    await tester.pumpAndSettle();

    InkWell inkOf(String label) => tester.widget<InkWell>(
      find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first,
    );
    Color iconOf(String label) => tester
        .widget<Icon>(
          find.descendant(
            of: find
                .ancestor(of: find.text(label), matching: find.byType(Row))
                .first,
            matching: find.byType(Icon),
          ),
        )
        .color!;

    // 状态层的形状就是一枚胶囊，和选中态那枚同一副轮廓，而且画在它上面
    // （条目排在指示器之后），飞过去时会把弹簧遮住——所以一律不画
    expect(inkOf('歌单').hoverColor, Colors.transparent);
    expect(inkOf('歌单').highlightColor, Colors.transparent);
    expect(inkOf('歌单').splashFactory, NoSplash.splashFactory);

    // 悬停反馈改成提亮：图标颜色变一档，不动底色
    final Color idle = iconOf('歌单');
    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.text('歌单')));
    await tester.pumpAndSettle();
    expect(iconOf('歌单'), isNot(idle), reason: '悬停时图标提亮');

    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(iconOf('歌单'), idle, reason: '移开恢复原色');
  });
}
