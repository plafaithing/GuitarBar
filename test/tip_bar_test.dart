// 底部提示条（2026-12-09 用户需求："支持点击关闭，当前停留时间有点久"）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/ui/tip_bar.dart';

void main() {
  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => ScaffoldMessenger.of(context)
                        .showSnackBar(tipBar(Text('提示内容'))),
                    child: const Text('显示'))))));
    await tester.tap(find.text('显示'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // 入场动画结束
  }

  testWidgets('默认 2 秒后自动消失', (tester) async {
    await show(tester);
    expect(find.text('提示内容'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('提示内容'), findsNothing);
  });

  testWidgets('点一下提示条立即关闭', (tester) async {
    await show(tester);
    await tester.tap(find.text('提示内容'));
    await tester.pumpAndSettle();
    expect(find.text('提示内容'), findsNothing);
  });

  testWidgets('显式指定的停留时间照常生效', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => ScaffoldMessenger.of(context)
                        .showSnackBar(tipBar(Text('提示内容'),
                            duration: const Duration(seconds: 5))),
                    child: const Text('显示'))))));
    await tester.tap(find.text('显示'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('提示内容'), findsOneWidget, reason: '5 秒的提示在 3 秒时仍应显示');
  });
}
