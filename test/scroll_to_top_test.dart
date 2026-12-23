import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/ui/top_bar_scroll.dart';

void main() {
  testWidgets('点顶栏回顶部：纵向列表拉回 0；按钮不被抢；没有滚动视图时无操作',
      (tester) async {
    final key = GlobalKey();
    final list = ScrollController();
    var buttonTaps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        appBar: TappableAppBar(
          onTap: () => scrollSubtreeToTop(key.currentContext),
          child: AppBar(
            title: const Text('顶栏'),
            actions: [
              IconButton(
                  onPressed: () => buttonTaps++,
                  icon: const Icon(Icons.add),
                  tooltip: '按钮'),
            ],
          ),
        ),
        body: KeyedSubtree(
          key: key,
          child: ListView(
            controller: list,
            children: [
              for (var i = 0; i < 50; i++)
                SizedBox(height: 100, child: Text('$i')),
            ],
          ),
        ),
      ),
    ));
    await tester.drag(find.text('3'), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(list.offset, greaterThan(0));

    // 点标题也算点顶栏。
    await tester.tap(find.text('顶栏'));
    await tester.pumpAndSettle();
    expect(list.offset, 0);

    // 顶栏上的按钮照常触发，不回顶。
    await tester.drag(find.text('3'), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(list.offset, greaterThan(0));
    await tester.tap(find.byTooltip('按钮'));
    await tester.pumpAndSettle();
    expect(buttonTaps, 1);
    expect(list.offset, greaterThan(0));

    // 子树里没有纵向滚动视图：不抛错。
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('空'))));
    scrollSubtreeToTop(null);
  });
}
