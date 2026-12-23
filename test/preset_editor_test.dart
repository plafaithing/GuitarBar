import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/music/note.dart';
import 'package:guitarbar/core/music/tuning.dart';
import 'package:guitarbar/data/database.dart' hide TuningPreset;
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/chord_page.dart';
import 'package:guitarbar/ui/toolbox/fretboard_page.dart';
import 'package:guitarbar/ui/tuner/preset_editor.dart';
import 'package:guitarbar/ui/tuner/preset_sheet.dart';
import 'package:guitarbar/ui/tuner/tuner_page.dart';
import 'package:provider/provider.dart';

class _TestState extends TuningState {
  _TestState(super.db);
  int addCalls = 0;
  int failCount = 0;
  Completer<void>? gate;

  @override
  Future<TuningPreset> addCustom(String name, List<String> notes) async {
    addCalls++;
    if (gate != null) await gate!.future;
    if (failCount > 0) {
      failCount--;
      throw StateError('模拟写入失败');
    }
    return super.addCustom(name, notes);
  }
}

class _EditorSession {
  _EditorSession(this.results, this.dark);
  final List<TuningPreset?> results;
  final ValueNotifier<bool> dark;
}

void main() {
  late AppDatabase db;
  late TuningState state;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    state = TuningState(db);
    await state.load();
  });
  tearDown(() => db.close());

  Future<_EditorSession> pumpEditor(
    WidgetTester tester, {
    TuningState? tuning,
    TuningPreset? base,
    TuningPreset? editing,
    bool lockNotes = false,
    String initialName = '',
    Size size = const Size(800, 600),
    bool dark = false,
    double textScale = 1.0,
    ValueNotifier<bool>? themeNotifier,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final results = <TuningPreset?>[];
    final darkNotifier = themeNotifier ?? ValueNotifier<bool>(dark);
    if (themeNotifier == null) addTearDown(darkNotifier.dispose);
    final s = tuning ?? state;
    await tester.pumpWidget(ValueListenableBuilder<bool>(
      valueListenable: darkNotifier,
      builder: (context, isDark, _) => MaterialApp(
        theme: isDark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
        debugShowCheckedModeBanner: false,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: TextButton(
                key: const Key('open-editor'),
                onPressed: () async {
                  final r = await showPresetEditor(ctx, s,
                      base: base,
                      editing: editing,
                      lockNotes: lockNotes,
                      initialName: initialName);
                  results.add(r);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-editor')));
    await tester.pumpAndSettle();
    return _EditorSession(results, darkNotifier);
  }

  String stringName(WidgetTester tester, int stringNumber) {
    final texts = tester
        .widgetList<Text>(find.descendant(
            of: find.byKey(ValueKey('string-$stringNumber')),
            matching: find.byType(Text)))
        .map((t) => t.data)
        .whereType<String>()
        .toList();
    return texts.last;
  }

  List<String> allNames(WidgetTester tester) =>
      [for (var n = 6; n >= 1; n--) stringName(tester, n)];

  int selectedString(WidgetTester tester) {
    for (var n = 6; n >= 1; n--) {
      final material = tester.widget<Material>(find
          .descendant(
              of: find.byKey(ValueKey('string-$n')),
              matching: find.byType(Material))
          .first);
      final shape = material.shape as RoundedRectangleBorder;
      if (shape.side.width > 1.2) return n;
    }
    return -1;
  }

  Future<void> tapPiano(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(ValueKey('piano-$id')));
    await tester.pumpAndSettle();
  }

  Future<void> tapString(WidgetTester tester, int n) async {
    await tester.tap(find.byKey(ValueKey('string-$n')));
    await tester.pumpAndSettle();
  }

  Future<void> openQuick(WidgetTester tester) async {
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pumpAndSettle();
  }

  Future<void> applyQuick(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('quick-input-field')), text);
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
  }

  Future<void> enterName(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('preset-name')), text);
    await tester.pump();
  }

  // T01
  testWidgets('T01 打开新建：标准音、选中6弦、顶栏顺序、底栏与无系统键盘', (tester) async {
    await pumpEditor(tester);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 6);
    expect(find.byType(PresetEditor), findsOneWidget);
    final reset = tester.getRect(find.byTooltip('重置'));
    final quick = tester.getRect(find.byTooltip('快捷输入'));
    final close = tester.getRect(find.byTooltip('关闭'));
    expect(reset.left, lessThan(quick.left));
    expect(quick.left, lessThan(close.left));
    expect(quick.left - reset.right, lessThanOrEqualTo(1.0),
        reason: '重置紧邻键盘左侧');
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('应用'), findsNothing);
    expect(find.text('重置'), findsNothing, reason: '重置是图标，不是底栏按钮');
    expect(tester.testTextInput.isVisible, isFalse,
        reason: '打开时不自动弹出系统键盘');
    expect(tester.takeException(), isNull);
  });

  // T02
  testWidgets('T02 连续点 D A D F# B D 的顺序与结果', (tester) async {
    await pumpEditor(tester);
    await tapPiano(tester, 'D');
    expect(selectedString(tester), 5);
    await tapPiano(tester, 'A');
    expect(selectedString(tester), 4);
    await tapPiano(tester, 'D');
    expect(selectedString(tester), 3);
    await tapPiano(tester, 'F#');
    expect(selectedString(tester), 2);
    await tapPiano(tester, 'B');
    expect(selectedString(tester), 1);
    await tapPiano(tester, 'D');
    expect(selectedString(tester), 1);
    final names = allNames(tester);
    expect(names, ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    expect(names.map((n) => Note.parse(n).midi).toList(),
        [38, 45, 50, 54, 59, 62]);
    await tapPiano(tester, 'E');
    expect(allNames(tester), ['D2', 'A2', 'D3', 'F#3', 'B3', 'E4']);
    expect(selectedString(tester), 1);
  });

  // T03
  testWidgets('T03 点第 3 弦后点 F：只改 G3→F3 并前进到第 2 弦', (tester) async {
    await pumpEditor(tester);
    final before = allNames(tester);
    await tapString(tester, 3);
    expect(selectedString(tester), 3);
    expect(allNames(tester), before, reason: '选弦不改音高');
    await tapPiano(tester, 'F');
    expect(allNames(tester), ['E2', 'A2', 'D3', 'F3', 'B3', 'E4']);
    expect(selectedString(tester), 2);
  });

  // T04
  testWidgets('T04 第 6 弦 A → 点回 6 → 再点 6 展开选 A1', (tester) async {
    await pumpEditor(tester);
    await tapPiano(tester, 'A');
    expect(stringName(tester, 6), 'A2');
    expect(selectedString(tester), 5);

    await tapString(tester, 6);
    expect(selectedString(tester), 6);
    expect(find.byKey(const ValueKey('octave-A1')), findsNothing,
        reason: '第一次点回只选中，不展开八度');

    await tapString(tester, 6);
    expect(find.byKey(const ValueKey('octave-A1')), findsOneWidget);
    expect(find.byKey(const ValueKey('octave-A2')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('octave-A1')));
    await tester.pumpAndSettle();
    expect(stringName(tester, 6), 'A1');
    expect(selectedString(tester), 6);
    expect(find.byKey(const ValueKey('octave-A1')), findsNothing,
        reason: '选后收起八度');

    await tapPiano(tester, 'A');
    expect(stringName(tester, 6), 'A1', reason: '相同音名保留已选八度');
    expect(selectedString(tester), 5);
  });

  // T05
  testWidgets('T05 编辑模式改名称/音高/展开八度后重置，再取消不污染原记录', (tester) async {
    final t = await state.addCustom(
        '原调弦', ['D2', 'A2', 'D3', 'G3', 'B3', 'D4']);
    await state.select(t);
    final session = await pumpEditor(tester, editing: t);
    await enterName(tester, '改过的名字');
    await tapString(tester, 1);
    await tapString(tester, 1);
    expect(find.byKey(const ValueKey('octave-D5')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('octave-D5')));
    await tester.pumpAndSettle();
    expect(stringName(tester, 1), 'D5');
    expect(find.byKey(const Key('high-note-warning')), findsOneWidget);

    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '改过的名字');
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 6);
    expect(find.byKey(const ValueKey('octave-D5')), findsNothing);
    expect(find.byKey(const Key('high-note-warning')), findsNothing);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    expect(state.custom.single.id, t.id);
    expect(state.custom.single.name, '原调弦');
    expect(state.custom.single.strings.map((n) => n.name).toList(),
        ['D2', 'A2', 'D3', 'G3', 'B3', 'D4']);
    expect(state.current.id, t.id);
  });

  // T10
  testWidgets('T10 快捷输入取消保留旧草稿，再粘贴应用一次替换且不持久化', (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, '草稿名');
    await tapPiano(tester, 'C');
    expect(stringName(tester, 6), 'C2');

    await openQuick(tester);
    await tester.enterText(find.byKey(const Key('quick-input-field')), 'DADGB');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '草稿名');
    expect(stringName(tester, 6), 'C2');

    await openQuick(tester);
    await applyQuick(tester, 'DADF#BD');
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(allNames(tester), ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '草稿名');
    expect(state.custom, isEmpty, reason: '应用快捷输入不自动保存');
    expect(session.results, isEmpty);
    expect(find.text('保存'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse, reason: '应用后系统键盘收起');
  });

  // T08 组件侧
  testWidgets('T08 快捷输入应用失败后原六音不变', (tester) async {
    await pumpEditor(tester);
    await openQuick(tester);
    await applyQuick(tester, 'DA!DGBE');
    expect(find.textContaining('非法'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
  });

  // T11
  testWidgets('T11 高音提醒：含弦号、取消确认不提交、恢复消失、确认仅提交一次', (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, '高音测试');
    await openQuick(tester);
    await applyQuick(tester, 'E2 A2 D3 G3 B3 G4');
    expect(find.byKey(const Key('high-note-warning')), findsOneWidget);
    expect(find.textContaining('目标音偏高'), findsOneWidget);
    expect(find.textContaining('第 1 弦'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester
        .tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('取消')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(state.custom, isEmpty);
    expect(session.results, isEmpty);

    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('high-note-warning')), findsNothing);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);

    await openQuick(tester);
    await applyQuick(tester, 'E2 A2 D3 G3 B3 G4');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await tester
        .tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('仍要保存')));
    await tester.pumpAndSettle();
    expect(session.results.length, 1);
    expect(session.results.single, isNotNull);
    expect(state.custom.length, 1);
    expect(find.byType(PresetEditor), findsNothing);
  });

  // T12
  testWidgets('T12 新建含 A1 预设：保存、重启、重新打开与目标 MIDI 33', (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, '我的 A1');
    await openQuick(tester);
    await applyQuick(tester, 'A1 E2 A2 D3 F#3 B3');
    expect(stringName(tester, 6), 'A1');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(session.results.single, isNotNull);
    expect(state.custom.length, 1);
    final rows = await db.select(db.tuningPresets).get();
    expect(rows.length, 1);

    final restarted = TuningState(db);
    await restarted.load();
    expect(restarted.custom.length, 1);
    expect(restarted.custom.single.name, '我的 A1');
    expect(restarted.custom.single.strings.map((n) => n.midi).toList(),
        [33, 40, 45, 50, 54, 59]);
    await restarted.select(restarted.custom.single);
    expect(restarted.current.strings.first.midi, 33,
        reason: '调音器第 6 弦目标为 MIDI 33');

    await pumpEditor(tester, tuning: restarted, editing: restarted.custom.single);
    expect(stringName(tester, 6), 'A1');
    expect(allNames(tester), ['A1', 'E2', 'A2', 'D3', 'F#3', 'B3']);
  });

  // T13
  testWidgets('T13 编辑保持原 ID，复制生成新 ID 且不改写源记录', (tester) async {
    final src = await state.addCustom(
        '源调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    await state.select(src);
    final s1 = await pumpEditor(tester, editing: src);
    await enterName(tester, '改后');
    await openQuick(tester);
    await applyQuick(tester, 'D2 A2 D3 G3 B3 E4');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = s1.results.single!;
    expect(saved.id, src.id, reason: '编辑保持原 ID');
    expect(state.custom.length, 1);
    expect(state.current.id, src.id);
    expect(state.current.name, '改后', reason: '更新当前项并刷新 current');
    final updated = state.custom.single;

    final s2 = await pumpEditor(tester, base: updated);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '改后 副本');
    await enterName(tester, '副本新名');
    await tapPiano(tester, 'E');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final copied = s2.results.single!;
    expect(copied.id, isNot(updated.id));
    expect(state.custom.length, 2);
    final sourceAfter = state.custom.firstWhere((c) => c.id == updated.id);
    expect(sourceAfter.name, '改后', reason: '复制不改写源记录');
    expect(sourceAfter.strings.map((n) => n.name).toList(),
        ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(state.current.id, updated.id, reason: '复制保存不切换当前预设');
  });

  // T14
  testWidgets('T14 名称校验与重复预设拦截', (tester) async {
    await state.addCustom('已有调弦', ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await pumpEditor(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('给它起个名字'), findsOneWidget);
    expect(state.custom.length, 1);

    await enterName(tester, '坏名-暂存');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('名字不能以「-暂存」结尾'), findsOneWidget);

    await enterName(tester, '新调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「已有调弦」'), findsOneWidget);

    await tapPiano(tester, 'F'); // 6 弦 E2 → F2，音高不再相同
    await enterName(tester, '已有调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('名字已被使用：「已有调弦」是另一个调弦'), findsOneWidget);
    expect(state.custom.length, 1);
  });

  testWidgets('T14 连续点保存只写一次，且只回传一次', (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    st.gate = Completer<void>();
    final session = await pumpEditor(tester, tuning: st);
    await enterName(tester, '连点测试');
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.tap(find.text('保存'), warnIfMissed: false);
    await tester.pump();
    st.gate!.complete();
    await tester.pumpAndSettle();
    expect(st.addCalls, 1);
    expect(st.custom.length, 1);
    expect(session.results.length, 1);
    expect(session.results.single, isNotNull);
  });

  testWidgets('T14 保存失败：不关闭、保留草稿、重试只生成一条', (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    st.failCount = 1;
    final session = await pumpEditor(tester, tuning: st);
    await enterName(tester, '重试调弦');
    await tapPiano(tester, 'D');
    expect(allNames(tester).first, 'D2');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '重试调弦');
    expect(allNames(tester).first, 'D2');
    expect(st.custom, isEmpty);
    expect(session.results, isEmpty);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(st.custom.length, 1);
    expect(st.custom.single.name, '重试调弦');
    expect(session.results.length, 1);
    expect(session.results.single, isNotNull);
    expect(find.byType(PresetEditor), findsNothing);
  });

  // T15
  testWidgets('T15 取消/关闭/系统返回退出：不污染原预设与当前调音', (tester) async {
    final orig = await state.addCustom(
        '原调弦', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await state.select(orig);
    Future<void> checkUnchanged() async {
      expect(state.custom.length, 1);
      expect(state.custom.single.id, orig.id);
      expect(state.custom.single.name, '原调弦');
      expect(state.custom.single.strings.map((n) => n.name).toList(),
          ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
      expect(state.current.id, orig.id);
    }

    var session = await pumpEditor(tester, editing: orig);
    await enterName(tester, '临时');
    await tapPiano(tester, 'C');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await checkUnchanged();

    session = await pumpEditor(tester, editing: orig);
    await enterName(tester, '临时');
    await tapPiano(tester, 'C');
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await checkUnchanged();

    session = await pumpEditor(tester, editing: orig);
    await enterName(tester, '临时');
    await tapPiano(tester, 'C');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await checkUnchanged();
  });

  testWidgets('T15 子层优先：快捷输入打开时关闭/系统返回只关子层', (tester) async {
    final session = await pumpEditor(tester);
    await openQuick(tester);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(session.results, isEmpty);

    await openQuick(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(session.results, isEmpty);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(session.results, [null]);
  });

  // T16
  testWidgets('T16 深浅主题与放大文字窄屏不溢出，升号可辨', (tester) async {
    for (final dark in [false, true]) {
      await pumpEditor(tester,
          size: const Size(360, 700), dark: dark, textScale: 1.4);
      expect(tester.takeException(), isNull);
      expect(find.text('C♯'), findsOneWidget);
      expect(find.text('A♯'), findsOneWidget);
      expect(find.text('保存'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('T16 旋转与切主题保留草稿', (tester) async {
    final notifier = ValueNotifier<bool>(false);
    addTearDown(notifier.dispose);
    await pumpEditor(tester,
        size: const Size(360, 800), themeNotifier: notifier);
    await enterName(tester, '旋转草稿');
    await tapPiano(tester, 'D');
    expect(allNames(tester).first, 'D2');

    tester.view.physicalSize = const Size(800, 360);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '旋转草稿');
    expect(allNames(tester).first, 'D2');

    notifier.value = true;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '旋转草稿');
    expect(allNames(tester).first, 'D2');
  });

  testWidgets('T16 软键盘出现规避让、收起恢复草稿', (tester) async {
    await pumpEditor(tester, size: const Size(360, 700));
    addTearDown(tester.view.resetViewInsets);
    await enterName(tester, '软键盘草稿');
    await tapPiano(tester, 'D');
    await tester.tap(find.byKey(const Key('preset-name')));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('保存').hitTestable(), findsOneWidget,
        reason: '系统键盘出现时底栏操作仍可达');

    tester.view.viewInsets = const FakeViewPadding();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '软键盘草稿');
    expect(allNames(tester).first, 'D2');
  });

  // T18
  testWidgets('T18 曲谱暂存改名：只读无输入入口，无冲突时原 ID 改名', (tester) async {
    await state.applyScoreTuning('曲名', ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4']);
    final staged = state.staging!;
    final session = await pumpEditor(tester,
        editing: staged, lockNotes: true, initialName: '曲名');
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byTooltip('重置'), findsNothing);
    expect(find.byTooltip('快捷输入'), findsNothing);
    expect(find.byKey(const ValueKey('piano-C')), findsNothing);
    expect(find.text('音高由曲谱决定，不可修改'), findsOneWidget);
    expect(find.text('音高来自曲谱，只需给它起个名字'), findsOneWidget);
    expect(find.text('F#4'), findsOneWidget);
    expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '曲名');
    await tester.enterText(find.byType(TextField), '我的名字');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = session.results.single!;
    expect(saved.id, staged.id);
    expect(state.staging, isNull);
    expect(state.custom.single.name, '我的名字');
    expect(state.custom.single.strings.map((n) => n.name).toList(),
        ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4']);
    expect(state.current.name, '我的名字');
  });

  testWidgets('T18 曲谱暂存改名命中已有同音高：复用已有项并清暂存', (tester) async {
    const odd = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];
    await state.applyScoreTuning('曲名', odd);
    final staged = state.staging!;
    final existing = await state.addCustom('我早存的', odd);
    final session = await pumpEditor(tester,
        editing: staged, lockNotes: true, initialName: '曲名');
    await tester.enterText(find.byType(TextField), '随便改名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(session.results.single!.id, existing.id);
    expect(state.staging, isNull);
    expect(state.custom.length, 1);
    expect(state.custom.single.name, '我早存的');
    expect(state.current.id, existing.id);
  });

  // T19 组件侧
  testWidgets('T19 组件：E1/E6 可用可回读，D#1/F6 拒绝', (tester) async {
    await pumpEditor(tester);
    await openQuick(tester);
    await applyQuick(tester, 'E1 A2 D3 G3 B3 E6');
    expect(allNames(tester), ['E1', 'A2', 'D3', 'G3', 'B3', 'E6']);

    await openQuick(tester);
    await applyQuick(tester, 'D#1 A2 D3 G3 B3 E4');
    expect(find.textContaining('超出音域'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allNames(tester), ['E1', 'A2', 'D3', 'G3', 'B3', 'E6']);

    await openQuick(tester);
    await applyQuick(tester, 'E1 A2 D3 G3 B3 F6');
    expect(find.textContaining('超出音域'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allNames(tester), ['E1', 'A2', 'D3', 'G3', 'B3', 'E6']);
  });

  // T21 内置重音放行
  testWidgets('T21 仅与内置项重名/同音高允许保存', (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, 'Drop D');
    await openQuick(tester);
    await applyQuick(tester, 'D2 A2 D3 G3 B3 E4');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(session.results.single, isNotNull);
    expect(state.custom.length, 1);
    expect(state.custom.single.name, 'Drop D');
    expect(state.custom.single.strings.map((n) => n.name).toList(),
        ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
  });

  // T22
  testWidgets('走查修复：八度候选键触控区 ≥ 48×48；旋转后弹窗按新尺寸重算',
      (tester) async {
    final session = await pumpEditor(tester, size: const Size(360, 800));
    // 第 6 弦已是选中格，再点一次展开八度候选。
    await tapString(tester, 6);
    for (final n in ['E1', 'E2', 'E3', 'E4', 'E5', 'E6']) {
      final key = find.byKey(ValueKey('octave-$n'));
      expect(key, findsOneWidget, reason: 'octave-$n 应出现');
      final size = tester.getSize(key);
      expect(size.width, greaterThanOrEqualTo(48), reason: 'octave-$n 宽');
      expect(size.height, greaterThanOrEqualTo(48), reason: 'octave-$n 高');
    }
    expect(tester.getSize(find.byType(PresetEditor)).width, closeTo(324, 1));

    // 旋转到横屏：宽度按新尺寸重算（min(800×0.9, 520) = 520），高度不超过
    // 可用高度的 90%，草稿不动。
    tester.view.physicalSize = const Size(800, 360);
    await tester.pumpAndSettle();
    final size = tester.getSize(find.byType(PresetEditor));
    expect(size.width, closeTo(520, 1));
    expect(size.height, lessThanOrEqualTo(360 * 0.9 + 0.5));
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(session.results, isEmpty);
  });

  testWidgets('T22 宽度/高度/触控/圆角/遮罩/窄屏横向滚动', (tester) async {
    const cases = [(1024.0, 520.0), (560.0, 504.0), (360.0, 324.0)];
    const keyIds = [
      'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
    ];
    for (final (screenW, expectedW) in cases) {
      await pumpEditor(tester, size: Size(screenW, 600));
      final size = tester.getSize(find.byType(PresetEditor));
      expect(size.width, closeTo(expectedW, 0.5), reason: '屏幕宽 $screenW');
      expect(size.height, lessThanOrEqualTo(540.0));

      // 展开八度后高度仍不超 540。
      await tapString(tester, 6);
      expect(find.byKey(const ValueKey('octave-E1')), findsOneWidget);
      expect(tester.getSize(find.byType(PresetEditor)).height,
          lessThanOrEqualTo(540.0));

      final rects = <Rect>[];
      for (final id in keyIds) {
        final r = tester.getRect(find.byKey(ValueKey('piano-$id')));
        expect(r.width, greaterThanOrEqualTo(48.0), reason: '$id 宽');
        expect(r.height, greaterThanOrEqualTo(48.0), reason: '$id 高');
        rects.add(r);
      }
      for (var i = 0; i < rects.length; i++) {
        for (var j = i + 1; j < rects.length; j++) {
          expect(rects[i].overlaps(rects[j]), isFalse,
              reason: '${keyIds[i]} 与 ${keyIds[j]} 热区不重叠');
        }
      }

      final mat = tester.widget<Material>(find
          .descendant(
              of: find.byType(PresetEditor), matching: find.byType(Material))
          .first);
      final shape = mat.shape as RoundedRectangleBorder;
      expect((shape.borderRadius as BorderRadius).topLeft.x, 16);
      final barriers = tester.widgetList<ModalBarrier>(find.byType(ModalBarrier));
      expect(
          barriers.any(
              (b) => b.color == Colors.black.withValues(alpha: 0.42)),
          isTrue);

      // 窄屏可触达最右侧按键 B。
      await tester.ensureVisible(find.byKey(const ValueKey('piano-B')));
      await tester.pumpAndSettle();
      await tapPiano(tester, 'B');
      expect(stringName(tester, 6), 'B1');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    }

    // 父级更窄时不超过实际可用宽度。
    await pumpEditor(tester, size: const Size(280, 600));
    final narrow = tester.getSize(find.byType(PresetEditor));
    expect(narrow.width, lessThanOrEqualTo(252.0 + 0.5));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  // T20 四个页面入口（调音器 / 和弦库 / 指板；曲谱详情见 tuning_jump_test 与
  // score_detail_page_test 的既有回归）
  testWidgets('T20 从调音页打开：取消无副作用，保存新增正确自定义项', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'), null));
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: state),
        ChangeNotifierProvider<TuningJump>.value(value: TuningJump()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: TunerPage(gridFlow: Duration.zero)),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('新建自定义调弦'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(state.custom, isEmpty);
    expect(state.current.name, 'Standard');
    expect(find.byType(PresetEditor), findsNothing);

    await tester.tap(find.byTooltip('新建自定义调弦'));
    await tester.pumpAndSettle();
    await enterName(tester, '调音页新建');
    await tapPiano(tester, 'F');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(state.custom.length, 1);
    expect(state.custom.single.name, '调音页新建');
    expect(state.custom.single.strings.first.name, 'F2');
    expect(state.current.name, 'Standard', reason: '新建后保持基线选中行为');
  });

  testWidgets('T20 从和弦页打开：取消无副作用，保存后可选中新预设', (tester) async {
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider<TuningState>.value(
      value: state,
      child: MaterialApp(
          theme: GuitarBarTheme.light(), home: const ChordPage()),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('切换调弦预设'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetSheet), findsOneWidget);
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(state.custom, isEmpty);
    expect(find.byType(PresetSheet), findsOneWidget, reason: '取消只关编辑器');

    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    await enterName(tester, '和弦页新建');
    await tapPiano(tester, 'F');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(state.custom.length, 1);
    expect(state.custom.single.name, '和弦页新建');
    expect(state.current.name, 'Standard');
    expect(find.byType(PresetSheet), findsOneWidget);

    await tester.tap(find.text('和弦页新建'));
    await tester.pumpAndSettle();
    expect(state.current.name, '和弦页新建');
    expect(find.byType(PresetSheet), findsNothing);
  });

  testWidgets('T20 从指板页打开：取消无副作用，保存后可选中新预设', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: state),
      ],
      child: MaterialApp(
          theme: GuitarBarTheme.light(), home: const FretboardPage()),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('切换调弦预设'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetSheet), findsOneWidget);
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(state.custom, isEmpty);
    expect(find.byType(PresetSheet), findsOneWidget);

    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    await enterName(tester, '指板页新建');
    await tapPiano(tester, 'F');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(state.custom.length, 1);
    expect(state.custom.single.name, '指板页新建');
    expect(state.current.name, 'Standard');
    expect(find.byType(PresetSheet), findsOneWidget);

    await tester.tap(find.text('指板页新建'));
    await tester.pumpAndSettle();
    expect(state.current.name, '指板页新建');
    expect(find.byType(PresetSheet), findsNothing);
  });
}
