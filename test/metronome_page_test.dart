import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/metronome_page.dart';
import 'package:provider/provider.dart';

// 页面取色走 palette 主题扩展，必须挂 GuitarBar 主题。
Widget _wrap(AppDatabase db) => MultiProvider(
      providers: [Provider<AppDatabase>.value(value: db)],
      child: MaterialApp(theme: GuitarBarTheme.light(), home: const MetronomePage()),
    );

/// 页面层：参数持久化（存了再进页面能读回）+ 宽 360 窄屏不溢出。
/// 不点播放——widget 测试环境没有音频设备/插件。
void main() {
  testWidgets('重进页面保持上次设置（settings 表读写）', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 预置上次会话的参数。
    Future<void> put(String key, String value) => db
        .into(db.settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));
    await put('metronomeBpm', '132');
    await put('metronomeBeats', '3');
    await put('metronomeSub', '2');

    await tester.pumpWidget(_wrap(db));
    await tester.pump(); // 异步读 settings
    await tester.pump();
    expect(find.text('132'), findsOneWidget);
    expect(find.text('3/4'), findsOneWidget);
    expect(find.text('八分'), findsOneWidget);

    // 改 BPM（+ 步进）→ 防抖落盘。
    await tester.tap(find.byIcon(Icons.add));
    await tester.pump();
    expect(find.text('133'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    final bpmRow = await (db.select(db.settings)
            ..where((t) => t.key.equals('metronomeBpm')))
        .getSingle();
    expect(bpmRow.value, '133');

    // 重进页面：读到新值。
    await tester.pumpWidget(_wrap(db));
    await tester.pump();
    await tester.pump();
    expect(find.text('133'), findsOneWidget);
    expect(find.text('3/4'), findsOneWidget);
    expect(find.text('八分'), findsOneWidget);
  });

  testWidgets('无 provider（无 AppDatabase）也能正常打开', (tester) async {
    await tester.pumpWidget(
        MaterialApp(theme: GuitarBarTheme.light(), home: const MetronomePage()));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('100'), findsOneWidget); // 默认 BPM
  });

  testWidgets('宽 360 窄屏不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await tester.pumpWidget(_wrap(db));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('每 4 小节静音第 4 小节'), findsOneWidget);
  });
}
