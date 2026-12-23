import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/tip_bar.dart';

void main() {
  Widget app({bool withAppBar = true}) => MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
          appBar: withAppBar ? AppBar(title: const Text('顶栏')) : null,
          body: Builder(
            builder: (ctx) => Column(children: [
              TextButton(
                onPressed: () => showTip(ctx, const Text('已保存')),
                child: const Text('短句'),
              ),
              TextButton(
                onPressed: () => showTip(
                    ctx, const Text('这是一句比较长的提示文字用来测试时长')),
                child: const Text('长句'),
              ),
              TextButton(
                onPressed: () => showTip(ctx, const Text('出错了'),
                    duration: const Duration(seconds: 5)),
                child: const Text('指定时长'),
              ),
            ]),
          ),
        ),
      );

  testWidgets('从顶部滑入，停在顶栏下方、屏幕内水平居中', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pump(); // 动画第一帧：还在屏幕顶边之外
    expect(tester.getRect(find.text('已保存')).bottom, lessThan(0));

    await tester.pumpAndSettle();
    final appBarBottom = tester.getRect(find.byType(AppBar)).bottom;
    final r = tester.getRect(find.text('已保存'));
    expect(r.top, greaterThanOrEqualTo(appBarBottom));
    final width = tester.getSize(find.byType(Scaffold)).width;
    expect(r.bottom, lessThan(tester.getSize(find.byType(Scaffold)).height));
    expect(r.center.dx, closeTo(width / 2, 1));

    // 胶囊有不透明底色（压在搜索框 / 筛选胶囊上也能读），不描边。
    final deco = tester
        .widget<DecoratedBox>(find
            .ancestor(of: find.text('已保存'), matching: find.byType(DecoratedBox))
            .first)
        .decoration as BoxDecoration;
    expect(deco.color, isNotNull);
    expect(deco.border, isNull);
  });

  testWidgets('有安全区（状态栏 24px）时落在顶栏实际下沿之下', (tester) async {
    // 像素比设 1：view.padding 是物理像素，默认 3.0 时逻辑值只有 8。
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 24);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(AppBar)).bottom, 72); // 24 + 48
    expect(tester.getRect(find.text('已保存')).top,
        greaterThanOrEqualTo(tester.getRect(find.byType(AppBar)).bottom));
  });

  testWidgets('短句停留 1 秒后收回顶部', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle(); // 约 0.22 秒
    await tester.pump(const Duration(milliseconds: 700)); // 约 0.92 秒
    expect(find.text('已保存'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 200)); // 过 1 秒，开始收回
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsNothing);
  });

  testWidgets('点击胶囊立即消失', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已保存'));
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsNothing);
  });

  testWidgets('新提示顶掉旧提示', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('指定时长'));
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsNothing);
    expect(find.text('出错了'), findsOneWidget);
  });

  testWidgets('长句按字数延长停留（30 字约 2.8 秒）', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('长句'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 2000));
    expect(find.text('这是一句比较长的提示文字用来测试时长'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pumpAndSettle();
    expect(find.text('这是一句比较长的提示文字用来测试时长'), findsNothing);
  });

  testWidgets('指定时长按传入的来', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('指定时长'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('出错了'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('出错了'), findsNothing);
  });

  testWidgets('胶囊文字不继承 MaterialApp 的兜底样式（加粗 + 黄色双下划线）',
      (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle();
    final style =
        DefaultTextStyle.of(tester.element(find.text('已保存'))).style;
    expect(style.decoration, isNull, reason: '不应带下划线');
    expect(style.fontWeight, isNull, reason: '不应加粗');
    expect(style.fontFamily, isNull, reason: '不应是等宽字体');
    expect(style.color, isNot(const Color(0xD0FF0000)), reason: '不应是兜底红');
  });

  testWidgets('没有顶栏时落在状态栏下方', (tester) async {
    await tester.pumpWidget(app(withAppBar: false));
    await tester.tap(find.text('短句'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('已保存')).top, greaterThanOrEqualTo(0));
  });
}
