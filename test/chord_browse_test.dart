import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/gbar_dropdown.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/chord_page.dart';
import 'package:provider/provider.dart';

void main() {
  Future<void> pumpPage(WidgetTester tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    // 预设加载完成再挂页面（对齐 preset_sheet_test 的先例）。
    await tuning.load();
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TuningState>.value(value: tuning),
      ],
      child: MaterialApp(
          theme: GuitarBarTheme.light(), home: const ChordPage()),
    ));
    await tester.pumpAndSettle();
  }

  /// 打开级联下拉选一项（key=字段 Key，item=菜单项文本）。
  Future<void> pickDropdown(WidgetTester tester,
      {required String key, required String item}) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(item).last);
    await tester.pumpAndSettle();
  }

  testWidgets('默认浏览模式：级联下拉选根音 C 出指法卡', (tester) async {
    await pumpPage(tester);
    // 默认即浏览（2026-11-01 走查）：级联下拉选根音 C → C 大三指法卡。
    await pickDropdown(tester, key: 'chord-root', item: '根音 C');
    expect(find.byType(Card), findsWidgets);
    // 卡片标和弦名（走查需求）：卡片标题是一段富文本
    // "和弦名  中文类型  指法 N"（两个空格分隔，纯文本合并匹配）。
    expect(find.textContaining('C  大三'), findsWidgets);
  });

  testWidgets('浏览模式：换子类到小三 → 输入框同步 Cm', (tester) async {
    await pumpPage(tester);
    await pickDropdown(tester, key: 'chord-root', item: '根音 C');
    // 子类下拉选"小三（m）"。
    await pickDropdown(tester, key: 'chord-type', item: '小三（m）');
    // 名字写回输入框：切回输入模式可见（浏览模式下输入行互斥隐藏）。
    await tester.tap(find.text('输入'));
    await tester.pumpAndSettle();
    expect(find.text('Cm'), findsOneWidget);
  });

  testWidgets('浏览模式：首次打开默认展示 C 大三示例（无需先选根音）', (tester) async {
    await pumpPage(tester);
    // 2.0 评审：默认即出 C 大三指法卡（可试听），不再空等选根音。
    expect(find.byType(Card), findsWidgets);
    expect(find.textContaining('C  大三'), findsWidgets);
    expect(find.textContaining('选定根音后显示指法'), findsNothing);
  });

  testWidgets('浏览模式：三个下拉统一为紧凑 GbarDropdown，换选项照常出结果', (tester) async {
    await pumpPage(tester);
    // V1.4 精修 2：浏览模式三个下拉都是统一控件（无浮动标签）。
    // GbarDropdown 带泛型，用谓词匹配各实例化。
    expect(find.byWidgetPredicate((w) => w is GbarDropdown), findsNWidgets(3));
    // 换大类：默认选它的第一个子类（七和弦 → 属七）；根音已默认 C，
    // 直接按新子类出 C7 指法卡。
    await pickDropdown(tester, key: 'chord-cat', item: '七和弦');
    expect(find.textContaining('属七'), findsWidgets);
    // 选根音照常出指法卡（卡片标题"和弦名  中文类型  指法 N"富文本）。
    await pickDropdown(tester, key: 'chord-root', item: '根音 C');
    expect(find.byType(Card), findsWidgets);
    expect(find.textContaining('C7  属七'), findsWidgets);
  });
}
