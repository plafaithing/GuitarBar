import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Tristate;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_tuning.dart';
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

class _FakeAuditionPlayer implements AuditionPlayer {
  final List<({String sample, double scale, double volume, Duration delay})>
      plays = [];
  final List<int> stopped = [];
  final List<String> disposed = [];
  final Map<String, Completer<void>> gates = {};
  final Set<int> _alive = {};
  int _nextVoice = 1;
  int pcmLoads = 0;
  bool engineDown = false;

  @override
  Future<void> prepare() async {
    if (engineDown) throw StateError('引擎不可用');
  }

  @override
  Duration now() => Duration.zero;

  @override
  void holdDevice() {}

  @override
  void releaseDevice() {}

  @override
  Future<AuditionSample> loadOgg(String key, Uint8List bytes) async {
    final gate = gates[key];
    if (gate != null) await gate.future;
    return AuditionSample('ogg:$key');
  }

  @override
  Future<AuditionSample> loadPcm(Int16List pcm) async {
    pcmLoads++;
    return AuditionSample('pcm:$pcmLoads');
  }

  @override
  AuditionVoice play(AuditionSample source,
      {double scale = 1, double volume = 1}) {
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: Duration.zero
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  AuditionVoice playAfter(AuditionSample source,
      {required Duration delay, double scale = 1, double volume = 1}) {
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: delay
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  Future<void> stop(AuditionVoice voice) async {
    stopped.add(voice.id);
    _alive.remove(voice.id);
  }

  @override
  void setVolume(AuditionVoice voice, double volume) {}

  @override
  bool isAlive(AuditionVoice voice) => _alive.contains(voice.id);

  @override
  Future<void> disposeSource(AuditionSample source) async {
    disposed.add(source.raw as String);
  }
}

/// 采样文件名形如 ...-01-6E40-040-none-none.ogg：字符串第 6 位是弦号，
/// 末尾三位是采样自身 MIDI。
int fakeSampleString(String sample) =>
    int.parse(RegExp(r'-01-(\d)[A-G]\d+-').firstMatch(sample)!.group(1)!);

int fakeSampleMidi(String sample) =>
    int.parse(RegExp(r'-(\d{3})-none-none\.ogg$').firstMatch(sample)!.group(1)!);

double fakeSoundingMidi(
    String sample, double scale, double a4) {
  final file = sample.startsWith('ogg:') ? sample.substring(4) : sample;
  // 试听倍率已含采样实测音准校正（sampleSpeedCorrection），换算实际
  // 音高时把校正抵消掉（与 GuitarBar-Guitar-Audio 的试听口径一致）。
  final correction = sampleSpeedCorrection(file);
  final samplePitch = fakeSampleMidi(sample) -
      12 * math.log(correction) / math.ln2;
  return samplePitch + 12 * math.log(scale * 440 / a4) / math.ln2;
}

class _TestState extends TuningState {
  _TestState(super.db);
  int addCalls = 0;
  int failCount = 0;
  Completer<void>? gate;

  int updateCalls = 0;
  int updateFailCount = 0;
  Completer<void>? updateGate;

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

  @override
  Future<void> updateCustom(TuningPreset t,
      {required String name, List<String>? notes}) async {
    updateCalls++;
    if (updateGate != null) await updateGate!.future;
    if (updateFailCount > 0) {
      updateFailCount--;
      throw StateError('模拟写入失败');
    }
    return super.updateCustom(t, name: name, notes: notes);
  }
}

class _EditorSession {
  _EditorSession(this.results, this.dark);
  final List<TuningPreset?> results;
  final ValueNotifier<bool> dark;
  _FakeAuditionPlayer? player;
  GuitarAudition? audition;
}

void main() {
  void testWidgetsWithSemantics(
      String description, WidgetTesterCallback callback) {
    testWidgets(description, (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await callback(tester);
      } finally {
        handle.dispose();
      }
    });
  }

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
    GuitarAudition? audition,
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
                      initialName: initialName,
                      audition: audition);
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

  SemanticsData semData(WidgetTester tester, Key key) =>
      tester.getSemantics(find.byKey(key)).getSemanticsData();

  bool semSelected(WidgetTester tester, Key key) =>
      semData(tester, key).flagsCollection.isSelected == Tristate.isTrue;

  void expectTapAction(WidgetTester tester, Key key,
      {bool enabled = true}) {
    final data = semData(tester, key);
    expect(data.hasAction(SemanticsAction.tap), enabled,
        reason: '$key 语义 tap 动作');
    expect(data.flagsCollection.isButton, isTrue,
        reason: '$key 语义应为按钮');
  }

  /// 六弦格显示文字（界面拼写：♯ / ♭），如 E2 / F♯3 / G♭3。
  String stringDisplay(WidgetTester tester, int stringNumber) {
    final label = semData(tester, ValueKey('string-$stringNumber')).label;
    return label.split(' ').last;
  }

  /// 六弦格音高的规范写法（Note.name，如 F#3），由显示文字解析而来。
  String stringName(WidgetTester tester, int stringNumber) {
    final display = stringDisplay(tester, stringNumber)
        .replaceAll('♯', '#')
        .replaceAll('♭', 'b');
    return Note.parse(display).name;
  }

  List<String> allNames(WidgetTester tester) =>
      [for (var n = 6; n >= 1; n--) stringName(tester, n)];

  List<String> allDisplays(WidgetTester tester) =>
      [for (var n = 6; n >= 1; n--) stringDisplay(tester, n)];

  List<int> allMidis(WidgetTester tester) =>
      [for (var n = 6; n >= 1; n--) Note.parse(stringName(tester, n)).midi];

  bool stringSelected(WidgetTester tester, int stringNumber) =>
      semSelected(tester, ValueKey('string-$stringNumber'));

  int selectedString(WidgetTester tester) {
    for (var n = 6; n >= 1; n--) {
      if (stringSelected(tester, n)) return n;
    }
    return -1;
  }

  bool pianoSelected(WidgetTester tester, String id) =>
      semSelected(tester, ValueKey('piano-$id'));

  String pianoLabel(WidgetTester tester, String id) =>
      semData(tester, ValueKey('piano-$id')).label;

  bool selectedSemantics(WidgetTester tester, Key key) =>
      semSelected(tester, key);

  String gestureLabel(WidgetTester tester, Key key) =>
      semData(tester, key).label;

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

  bool saveEnabled(WidgetTester tester) =>
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
          .onPressed !=
      null;

  String quickDraft(WidgetTester tester) => tester
      .widget<TextField>(find.byKey(const Key('quick-input-field')))
      .controller!
      .text;

  Future<void> flushAudio(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 5));
  }

  Future<void> settleAudio(WidgetTester tester, GuitarAudition audition) async {
    audition.stop('preset-editor');
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<({_EditorSession session, _FakeAuditionPlayer player, GuitarAudition audition})>
      pumpAudioEditor(
    WidgetTester tester, {
    TuningState? tuning,
    TuningPreset? base,
    TuningPreset? editing,
    Size size = const Size(800, 600),
    bool dark = false,
    double textScale = 1.0,
    ValueNotifier<bool>? themeNotifier,
  }) async {
    final player = _FakeAuditionPlayer();
    final audition = GuitarAudition(
        player: player, assetLoader: (_) async => Uint8List(0));
    final session = await pumpEditor(tester,
        tuning: tuning,
        base: base,
        editing: editing,
        size: size,
        dark: dark,
        textScale: textScale,
        themeNotifier: themeNotifier,
        audition: audition);
    return (session: session, player: player, audition: audition);
  }

  /// 顶栏图标热区（Semantics 包 IconButton 的 48×48 实际可点区）。
  Rect headerRect(WidgetTester tester, String tooltip) => tester.getRect(
      find.ancestor(
          of: find.byTooltip(tooltip), matching: find.byType(IconButton)));

  // T01
  testWidgetsWithSemantics('T01 打开新建：标准音、选中6弦、顶栏顺序、底栏与无系统键盘', (tester) async {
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
  testWidgetsWithSemantics('T02 连续点 D A D F# B D 的顺序与结果', (tester) async {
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
  testWidgetsWithSemantics('T03 点第 3 弦后点 F：只改 G3→F3 并前进到第 2 弦', (tester) async {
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
  testWidgetsWithSemantics('T04 第 6 弦 A → 点回 6 → 再点 6 展开选 A1', (tester) async {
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
  testWidgetsWithSemantics('T05 编辑模式改名称/音高/展开八度后重置，再取消不污染原记录', (tester) async {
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
  testWidgetsWithSemantics('T10 快捷输入取消保留旧草稿，再粘贴应用一次替换且不持久化', (tester) async {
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
  testWidgetsWithSemantics('T08 快捷输入应用失败后原六音不变', (tester) async {
    await pumpEditor(tester);
    await openQuick(tester);
    await applyQuick(tester, 'DA!DGBE');
    expect(find.textContaining('非法'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
  });

  // T11
  testWidgetsWithSemantics('T11 高音提醒：含弦号、取消确认不提交、恢复消失、确认仅提交一次', (tester) async {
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
  testWidgetsWithSemantics('T12 新建含 A1 预设：保存、重启、重新打开与目标 MIDI 33', (tester) async {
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
  testWidgetsWithSemantics('T13 编辑保持原 ID，复制生成新 ID 且不改写源记录', (tester) async {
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
  testWidgetsWithSemantics('T14 名称校验与重复预设拦截', (tester) async {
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

  testWidgetsWithSemantics('T14 连续点保存只写一次，且只回传一次', (tester) async {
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

  testWidgetsWithSemantics('T14 保存失败：不关闭、保留草稿、重试只生成一条', (tester) async {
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
  testWidgetsWithSemantics('T15 取消/关闭/系统返回退出：不污染原预设与当前调音', (tester) async {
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

  testWidgetsWithSemantics('T15 子层优先：快捷输入打开时关闭/系统返回只关子层', (tester) async {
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
  testWidgetsWithSemantics('T16 深浅主题与放大文字窄屏不溢出，升号可辨', (tester) async {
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

  testWidgetsWithSemantics('T16 旋转与切主题保留草稿', (tester) async {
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

  testWidgetsWithSemantics('T16 软键盘出现规避让、收起恢复草稿', (tester) async {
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
  testWidgetsWithSemantics('T18 曲谱暂存改名：只读无输入入口，无冲突时原 ID 改名', (tester) async {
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

  testWidgetsWithSemantics('T18 曲谱暂存改名命中已有同音高：复用已有项并清暂存', (tester) async {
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

  // S01
  testWidgetsWithSemantics('S01 只读改名保存中拦截关闭/取消/返回/遮罩/连点，放行后只回传一次',
      (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    const odd = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    await st.applyScoreTuning('曲名', odd);
    final staged = st.staging!;
    final origMidis = [for (final s in staged.strings) s.midi];
    st.updateGate = Completer<void>();
    final session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '新名字');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(st.updateCalls, 1);

    await tester.tap(find.byTooltip('关闭'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中关闭无效');

    await tester.tap(find.text('取消'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中取消无效');

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中系统返回无效');

    await tester.tapAt(const Offset(4, 4));
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中遮罩不关闭');

    await tester.tap(find.text('保存'), warnIfMissed: false);
    await tester.pump();
    await tester.tap(find.text('保存'), warnIfMissed: false);
    await tester.pump();

    expect(session.results, isEmpty, reason: '写入未完成前不返回结果');
    expect(st.updateCalls, 1, reason: '写入只调用一次');

    st.updateGate!.complete();
    await tester.pumpAndSettle();

    expect(find.byType(PresetEditor), findsNothing);
    expect(session.results.length, 1);
    expect(session.results.single!.id, staged.id);
    expect(st.staging, isNull);
    expect(st.custom.length, 1);
    expect(st.custom.single.name, '新名字');
    expect(st.custom.single.strings.map((n) => n.midi).toList(), origMidis);
    expect(st.updateCalls, 1);
  });

  // S02
  testWidgetsWithSemantics('S02 暂存改名写入失败保留弹窗与暂存，重试后原 ID 转正', (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    const odd = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    await st.applyScoreTuning('曲名', odd);
    final staged = st.staging!;
    final origMidis = [for (final s in staged.strings) s.midi];
    st.updateFailCount = 1;
    final session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '改名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '改名');
    for (final n in ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']) {
      expect(find.text(n), findsOneWidget, reason: '六音 $n 保留');
    }
    expect(st.staging?.id, staged.id);
    expect(st.staging!.name, '曲名-暂存');
    expect(st.custom.length, 1);
    final rowsAfterFail = await db2.select(db2.tuningPresets).get();
    expect(rowsAfterFail.length, 1);
    expect(rowsAfterFail.single.name, '曲名-暂存');
    expect(session.results, isEmpty);
    expect(st.updateCalls, 1);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(session.results.length, 1);
    expect(session.results.single!.id, staged.id);
    expect(st.staging, isNull);
    expect(st.custom.length, 1);
    expect(st.custom.single.name, '改名');
    expect(st.custom.single.strings.map((n) => n.midi).toList(), origMidis);
    final rows = await db2.select(db2.tuningPresets).get();
    expect(rows.length, 1);
    expect(rows.single.name, '改名');
    expect(st.updateCalls, 2);
  });

  /// S03 公共流程：当前 = 暂存 A，另有同音高正式预设 B。用 SQLite 触发器
  /// 注入故障 → 保存失败后直接查两张表与内存 → 撤掉故障在原弹窗重试。
  Future<void> runS03(WidgetTester tester, {required bool failCurrentWrite}) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    const odd = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    await st.applyScoreTuning('曲名', odd);
    final staged = st.staging!;
    final existing = await st.addCustom('我早存的', odd);
    final stagedDbId = int.parse(staged.id.substring('custom-'.length));
    // 每次保存前记录：当前预设 ID、暂存 ID、正式预设 ID。
    expect(st.current.id, staged.id);
    expect(st.staging!.id, staged.id);
    expect(st.custom.map((t) => t.id), [staged.id, existing.id]);

    final triggerNames = failCurrentWrite
        ? ['fail_current']
        : ['fail_delete_staging', 'fail_compensation'];
    if (failCurrentWrite) {
      await db2.customStatement(
          "CREATE TRIGGER fail_current BEFORE INSERT ON settings "
          "WHEN NEW.key = 'currentTuning' "
          "BEGIN SELECT RAISE(ABORT, '模拟当前预设写入失败'); END");
    } else {
      await db2.customStatement(
          "CREATE TRIGGER fail_delete_staging BEFORE DELETE ON tuning_presets "
          "WHEN OLD.id = $stagedDbId "
          "BEGIN SELECT RAISE(ABORT, '模拟删除暂存失败'); END");
      // 旧实现在删除失败后会写回 A；这里把它也拦下，复现双重故障。
      await db2.customStatement(
          "CREATE TRIGGER fail_compensation BEFORE INSERT ON settings "
          "WHEN NEW.key = 'currentTuning' AND NEW.value = '${staged.id}' "
          "BEGIN SELECT RAISE(ABORT, '模拟补偿写入失败'); END");
    }

    // 监听者收到的当前预设变化。
    final seen = <String>[];
    st.addListener(() => seen.add(st.current.id));

    final session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '随便改名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // ---- 失败后、重试前：直接查两张表 ----
    expect(find.byType(PresetEditor), findsOneWidget, reason: '弹窗可操作');
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(
        tester.widget<TextField>(find.byKey(const Key('preset-name'))).controller!.text,
        '随便改名');
    expect(session.results, isEmpty, reason: '未回传保存结果');
    final settingsAfterFail = await db2.select(db2.settings).get();
    expect(settingsAfterFail.firstWhere((r) => r.key == 'currentTuning').value,
        staged.id,
        reason: '库里的当前预设仍是提交前的 A');
    final rowsAfterFail = await db2.select(db2.tuningPresets).get();
    expect(rowsAfterFail.map((r) => r.name).toSet(), {'曲名-暂存', '我早存的'},
        reason: '暂存 A 与正式预设 B 都在');
    expect(st.current.id, staged.id, reason: '内存仍选中原预设');
    expect(st.staging?.id, staged.id);
    expect(st.custom.length, 2);
    expect(seen, isEmpty, reason: '监听者未收到切换到 B 的中间状态');

    // ---- S03c：撤掉故障，在原弹窗重试 ----
    for (final name in triggerNames) {
      await db2.customStatement('DROP TRIGGER $name');
    }
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(session.results.length, 1, reason: '只回传一次');
    expect(session.results.single!.id, existing.id);
    final settingsAfterRetry = await db2.select(db2.settings).get();
    expect(settingsAfterRetry.firstWhere((r) => r.key == 'currentTuning').value,
        existing.id,
        reason: '库里选中 B');
    final rowsAfterRetry = await db2.select(db2.tuningPresets).get();
    expect(rowsAfterRetry.length, 1, reason: '暂存 A 已删除，正式预设数量不变');
    expect(rowsAfterRetry.single.name, '我早存的');
    expect(st.current.id, existing.id, reason: '内存选中 B');
    expect(st.staging, isNull);
    expect(st.custom.length, 1);
    expect(seen, [existing.id]);
    final reloaded = TuningState(db2);
    await reloaded.load();
    expect(reloaded.current.id, existing.id, reason: '重载后仍选中 B');
    expect(reloaded.custom.length, 1);
  }

  // S03
  testWidgetsWithSemantics('S03a 当前预设写入失败：两张表与内存保持提交前，弹窗提示失败；S03c 撤故障重试成功',
      (tester) async {
    await runS03(tester, failCurrentWrite: true);
  });

  testWidgetsWithSemantics('S03b 删除暂存失败（并拦截补偿写入）：事务回滚后当前预设仍为 A；S03c 撤故障重试成功',
      (tester) async {
    await runS03(tester, failCurrentWrite: false);
  });

  // S04
  testWidgetsWithSemantics('S04 暂存只读改名弹窗取消/关闭/返回：收到取消，暂存原样可再保存',
      (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    const odd = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    await st.applyScoreTuning('曲名', odd);
    final staged = st.staging!;
    final origMidis = [for (final s in staged.strings) s.midi];
    Future<void> unchanged() async {
      expect(st.staging?.id, staged.id);
      expect(st.staging!.name, '曲名-暂存');
      expect(st.staging!.strings.map((n) => n.midi).toList(), origMidis);
      expect(st.current.id, staged.id);
      expect(st.custom.length, 1);
      final rows = await db2.select(db2.tuningPresets).get();
      expect(rows.length, 1);
      expect(rows.single.name, '曲名-暂存');
    }

    var session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '新名字');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await unchanged();

    session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '新名字');
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await unchanged();

    session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '新名字');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    await unchanged();

    session = await pumpEditor(tester,
        tuning: st, editing: staged, lockNotes: true, initialName: '曲名');
    await enterName(tester, '最终名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(session.results.length, 1);
    expect(session.results.single!.id, staged.id);
    expect(session.results.single!.name, '最终名');
    expect(st.staging, isNull);
    expect(st.custom.single.id, staged.id);
    expect(st.custom.single.name, '最终名');
    expect(st.custom.single.strings.map((n) => n.midi).toList(), origMidis);
  });

  // T19 组件侧
  testWidgetsWithSemantics('T19 组件：E1/E6 可用可回读，D#1/F6 拒绝', (tester) async {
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
  testWidgetsWithSemantics('T21 仅与内置项重名/同音高允许保存', (tester) async {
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
  testWidgetsWithSemantics('走查修复：八度候选键触控区 ≥ 48×48；旋转后弹窗按新尺寸重算',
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

  testWidgetsWithSemantics('T22 宽度/高度/触控/圆角/遮罩/窄屏横向滚动', (tester) async {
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
  testWidgetsWithSemantics('T20 从调音页打开：取消无副作用，保存新增正确自定义项', (tester) async {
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

  testWidgetsWithSemantics('T20 从和弦页打开：取消无副作用，保存后可选中新预设', (tester) async {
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

  testWidgetsWithSemantics('T20 从指板页打开：取消无副作用，保存后可选中新预设', (tester) async {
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

  // M03
  testWidgetsWithSemantics('M03 等音写法重复创建正式自定义预设：提示同音高冲突', (tester) async {
    await state.addCustom('升号调弦', ['C#2', 'G#2', 'E3', 'G#3', 'B3', 'E4']);
    final session = await pumpEditor(tester);
    await enterName(tester, '降号写法');
    await openQuick(tester);
    await applyQuick(tester, 'Db2 Ab2 E3 Ab3 B3 E4');
    expect(allNames(tester), ['C#2', 'G#2', 'E3', 'G#3', 'B3', 'E4'],
        reason: '等音写法在编辑器里归一到同一音高');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「升号调弦」'), findsOneWidget);
    expect(state.custom.length, 1, reason: '没有写入重复项');
    expect(session.results, isEmpty);
  });

  // U01 平板深浅主题：新建 / 编辑 / 复制
  testWidgetsWithSemantics('U01 平板深浅主题打开新建/编辑/复制：无独立方框、选中语义与初值', (tester) async {
    final source = await state.addCustom(
        '源调弦', ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4']);
    const keyIds = [
      'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
    ];
    for (final dark in [false, true]) {
      final palette = dark ? darkPalette : lightPalette;
      // 新建
      await pumpEditor(tester, size: const Size(1150, 800), dark: dark);
      expect(allDisplays(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
      expect(selectedString(tester), 6);
      expect(selectedSemantics(tester, const Key('sound-toggle')), isFalse);
      expect(selectedSemantics(tester, const Key('notation-toggle')), isFalse);
      expect(find.text('C♯'), findsOneWidget);
      expect(find.textContaining('保存后出现在「自定义」组'), findsNothing,
          reason: '可编辑布局移除常驻副标题');
      expect(find.text('名称'), findsOneWidget);
      expect(find.byKey(const Key('string-indicator')), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('string-indicator'))),
          const Size(32, 3));
      for (var n = 6; n >= 1; n--) {
        expect(
            find.descendant(
                of: find.byKey(ValueKey('string-$n')),
                matching: find.byType(DecoratedBox)),
            findsNothing,
            reason: '第 $n 弦无独立底板/边框');
      }
      for (final id in keyIds) {
        expect(
            find.descendant(
                of: find.byKey(ValueKey('piano-$id')),
                matching: find.byType(DecoratedBox)),
            findsNothing,
            reason: '音名键 $id 无独立方框');
        final mat = tester.widget<Material>(find
            .descendant(
                of: find.byKey(ValueKey('piano-$id')),
                matching: find.byType(Material))
            .first);
        expect(mat.color, isNull, reason: '音名键 $id 无独立底板');
        expectTapAction(tester, ValueKey('piano-$id'));
      }
      for (var n = 6; n >= 1; n--) {
        expectTapAction(tester, ValueKey('string-$n'));
      }
      for (final key in const [
        Key('header-reset'),
        Key('header-quick'),
        Key('header-close'),
        Key('notation-toggle'),
        Key('sound-toggle'),
      ]) {
        expectTapAction(tester, key);
      }
      final numText = tester.widget<Text>(find.descendant(
          of: find.byKey(const ValueKey('string-6')),
          matching: find.text('6 弦')));
      expect(numText.style!.color, palette.dataHue);
      expect(tester.widget<Text>(find.text('新建调弦')).style!.fontSize, 19);
      expect(tester.widget<Text>(find.text('名称')).style!.fontSize, 14);
      expect(headerRect(tester, '重置').size, const Size(48, 48));
      expect(headerRect(tester, '快捷输入').size, const Size(48, 48));
      expect(headerRect(tester, '关闭').size, const Size(48, 48));
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      // 编辑（默认升号显示，来源真实音高）
      await pumpEditor(tester,
          size: const Size(1150, 800), dark: dark, editing: source);
      expect(allDisplays(tester), ['D2', 'A2', 'D3', 'F♯3', 'B3', 'D4']);
      expect(
          tester
              .widget<TextField>(find.byKey(const Key('preset-name')))
              .controller!
              .text,
          '源调弦');
      expect(selectedString(tester), 6);
      expect(selectedSemantics(tester, const Key('sound-toggle')), isFalse);
      expect(selectedSemantics(tester, const Key('notation-toggle')), isFalse);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      // 复制
      await pumpEditor(tester,
          size: const Size(1150, 800), dark: dark, base: source);
      expect(allDisplays(tester), ['D2', 'A2', 'D3', 'F♯3', 'B3', 'D4']);
      expect(
          tester
              .widget<TextField>(find.byKey(const Key('preset-name')))
              .controller!
              .text,
          '源调弦 副本');
      expect(selectedString(tester), 6);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
    }
  });

  // U04 等音显示 / 切换 / 保存重开 / 等音查重
  testWidgetsWithSemantics('U04 升降号切换同步六弦、八度与键盘，MIDI 不变且等音查重有效',
      (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, 'U04 调弦');
    await tapString(tester, 3);
    await tapPiano(tester, 'F#');
    expect(stringDisplay(tester, 3), 'F♯3');

    await tapString(tester, 3);
    await tapString(tester, 3);
    expect(find.byKey(const ValueKey('octave-F#3')), findsOneWidget);
    expect(selectedSemantics(tester, const ValueKey('octave-F#3')), isTrue);
    expectTapAction(tester, const ValueKey('octave-F#3'));

    await tester.tap(find.byKey(const Key('notation-toggle')));
    await tester.pumpAndSettle();
    expect(selectedSemantics(tester, const Key('notation-toggle')), isTrue);
    expect(stringDisplay(tester, 3), 'G♭3');
    expect(gestureLabel(tester, const ValueKey('octave-F#3')), 'G♭3');
    expect(pianoLabel(tester, 'F#'), 'G♭');
    expect(pianoSelected(tester, 'F#'), isTrue);
    expect(allMidis(tester), [40, 45, 50, 54, 59, 64]);

    await tester.tap(find.byKey(const Key('notation-toggle')));
    await tester.pumpAndSettle();
    expect(selectedSemantics(tester, const Key('notation-toggle')), isFalse);
    expect(stringDisplay(tester, 3), 'F♯3');
    expect(gestureLabel(tester, const ValueKey('octave-F#3')), 'F♯3');
    expect(pianoLabel(tester, 'F#'), 'F♯');

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = session.results.single!;
    expect(saved.strings.map((n) => n.midi).toList(),
        [40, 45, 50, 54, 59, 64]);

    final s2 = await pumpEditor(tester, editing: saved);
    expect(allDisplays(tester), ['E2', 'A2', 'D3', 'F♯3', 'B3', 'E4']);
    await tester.tap(find.byKey(const Key('notation-toggle')));
    await tester.pumpAndSettle();
    expect(stringDisplay(tester, 3), 'G♭3');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(s2.results, [null]);

    // 等音写法新建：显示降号，保存按同音高查重
    final s3 = await pumpEditor(tester);
    await enterName(tester, '等音名字');
    await openQuick(tester);
    await applyQuick(tester, 'E2 A2 D3 Gb3 B3 E4');
    expect(allDisplays(tester), ['E2', 'A2', 'D3', 'G♭3', 'B3', 'E4']);
    expect(saveEnabled(tester), isTrue);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「U04 调弦」'), findsOneWidget);
    expect(state.custom.length, 1);
    expect(s3.results, isEmpty);
  });

  // U05 快捷输入原地展开/收起动画、连续切换与减少动态效果
  testWidgetsWithSemantics('U05 快捷输入展开/收起过渡、连续切换与减少动态效果', (tester) async {
    await pumpEditor(tester);
    final closedH = tester.getSize(find.byType(PresetEditor)).height;
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('quick-input-field')), findsOneWidget);
    expect(find.text('新建调弦'), findsOneWidget);
    expect(find.byKey(const ValueKey('string-6')), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2),
        reason: '仅名称 + 一个快捷输入框');
    expect(saveEnabled(tester), isFalse);

    // 过渡中反向切换
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));
    expect(find.byKey(const Key('string-indicator')), findsOneWidget);

    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(find.text('应用'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.getSize(find.byType(PresetEditor)).height,
        closeTo(closedH, 1.0),
        reason: '收起后释放空间、无残留高度');

    // 减少动态效果：即时切换
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pump();
    expect(find.byKey(const Key('quick-input-field')), findsOneWidget);
    expect(find.text('应用'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pump();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  // U06 快捷输入应用：降号优先 / 升号回车 / 回第 6 弦且不入库
  testWidgetsWithSemantics('U06 快捷输入应用：降号/升号显示、回第 6 弦、名称保留且不入库',
      (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, '夜航调弦');
    await openQuick(tester);
    await applyQuick(tester, 'D A D G♭ B D');
    expect(allNames(tester), ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    expect(allDisplays(tester), ['D2', 'A2', 'D3', 'G♭3', 'B3', 'D4']);
    expect(selectedString(tester), 6);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(saveEnabled(tester), isTrue);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        '夜航调弦');
    expect(state.custom, isEmpty);
    expect(session.results, isEmpty);

    // 只含自然音：沿用当前降号偏好
    await openQuick(tester);
    expect(quickDraft(tester), isEmpty, reason: '应用成功后草稿清空');
    await applyQuick(tester, 'D A D G B D');
    expect(allDisplays(tester), ['D2', 'A2', 'D3', 'G3', 'B3', 'D4']);
    expect(pianoLabel(tester, 'F#'), 'G♭');

    await openQuick(tester);
    expect(quickDraft(tester), isEmpty, reason: '应用成功后草稿清空');
    await tester.enterText(
        find.byKey(const Key('quick-input-field')), 'DADF#BD');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(allNames(tester), ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    expect(allDisplays(tester), ['D2', 'A2', 'D3', 'F♯3', 'B3', 'D4']);
    expect(allMidis(tester), [38, 45, 50, 54, 59, 62]);
    expect(selectedString(tester), 6);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        '夜航调弦');
    expect(state.custom, isEmpty);
    expect(session.results, isEmpty);
    await openQuick(tester);
    expect(quickDraft(tester), isEmpty, reason: '应用成功后草稿清空');
    await tester.tap(find.byTooltip('快捷输入'));
    await tester.pumpAndSettle();
  });

  // 混合升降号：降号显示优先，实际音高按原文解析
  testWidgetsWithSemantics('U06/U04 混合升降号文本：降号优先显示、音高按原文解析',
      (tester) async {
    await pumpEditor(tester);
    await openQuick(tester);
    await applyQuick(tester, 'Db2 A2 D3 F#3 B3 E4');
    expect(allDisplays(tester), ['D♭2', 'A2', 'D3', 'G♭3', 'B3', 'E4']);
    expect(allMidis(tester), [37, 45, 50, 54, 59, 64]);
    expect(selectedSemantics(tester, const Key('notation-toggle')), isTrue);
    expect(pianoLabel(tester, 'F#'), 'G♭');
    expect(selectedString(tester), 6);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
  });

  // U07 无效输入与首次退出收起子层、草稿恢复、组字回车
  testWidgetsWithSemantics('U07 快捷输入无效就地报错、展开禁用保存、退出先收子层并恢复草稿',
      (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, 'U07 草稿');
    await openQuick(tester);
    final field = find.byKey(const Key('quick-input-field'));
    await tester.enterText(field, 'DADGB');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    expect(find.textContaining('需要 6 个音'), findsOneWidget);
    expect(saveEnabled(tester), isFalse);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);

    // 缺音 / 非法字符 / 越界音均就地拒绝，原六音不变
    await tester.enterText(field, 'DA!DGBE');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('非法'), findsOneWidget);
    await tester.enterText(field, 'A99 E2 A2 D3 F#3 B3');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('超出音域'), findsOneWidget);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(saveEnabled(tester), isFalse);

    // 取消：只收起快速输入，草稿保留
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(session.results, isEmpty);
    await openQuick(tester);
    expect(quickDraft(tester), 'A99 E2 A2 D3 F#3 B3');

    // 关闭按钮：只收起子层，草稿保留
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    await openQuick(tester);
    expect(quickDraft(tester), 'A99 E2 A2 D3 F#3 B3');

    // Esc：只收起子层
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);

    // 系统返回：只收起子层
    await openQuick(tester);
    expect(quickDraft(tester), 'A99 E2 A2 D3 F#3 B3');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);

    // 输入法组字期间回车只确认组字
    await openQuick(tester);
    final field2 = find.byKey(const Key('quick-input-field'));
    await tester.enterText(field2, 'DADGB');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'DADGB',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    ));
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')), findsNothing);
    expect(find.byKey(const Key('quick-input-field')), findsOneWidget);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('quick-input-field')))
            .focusNode!
            .hasFocus,
        isTrue,
        reason: '组字回车只确认组字，不失焦');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'DADGB',
      selection: TextSelection.collapsed(offset: 5),
    ));
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('quick-input-field')))
            .focusNode!
            .hasFocus,
        isTrue,
        reason: '应用失败保留焦点与输入法连接');
    expect(quickDraft(tester), 'DADGB');

    // 修正为合法输入后，物理回车（Focus 按键处理）应用
    await tester.enterText(field2, 'DADF#BD');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(allNames(tester), ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(saveEnabled(tester), isTrue);

    // 子层已收起，系统返回退出弹窗
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(session.results, [null]);
  });

  // U08 快捷输入展开时点音名 / 点弦 / 重置
  testWidgetsWithSemantics('U08 快捷输入展开时点音名/点弦/重置只执行一次，重置清草稿与提醒',
      (tester) async {
    final session = await pumpEditor(tester);
    await enterName(tester, 'U08 名称');

    await openQuick(tester);
    final field = find.byKey(const Key('quick-input-field'));
    await tester.enterText(field, 'DADGB');
    await tapPiano(tester, 'D');
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(allNames(tester), ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 5, reason: '只前进一次');

    // 未应用文字仍可恢复
    await openQuick(tester);
    expect(quickDraft(tester), 'DADGB');
    // 点弦收起快捷输入并使本次点按只生效一次（当前第 5 弦：展开八度）
    await tapString(tester, 5);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(find.byKey(const ValueKey('octave-A1')), findsOneWidget);
    expect(selectedString(tester), 5);

    // 制造高音提醒 + 草稿错误后重置
    await openQuick(tester);
    await tester.enterText(field, 'E2 A2 D3 G3 B3 G4');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('high-note-warning')), findsOneWidget);
    await openQuick(tester);
    await tester.enterText(field, 'bad');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('high-note-warning')), findsNothing);
    expect(find.byKey(const Key('quick-error')), findsNothing);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 6);
    expect(quickDraft(tester), isEmpty);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        'U08 名称');

    // 重置后快捷草稿清除；点弦关闭层且不改音高
    await tester.enterText(field, 'DADGB');
    await tapString(tester, 3);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(selectedString(tester), 3);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
  });

  // U09 点按试听（测试替身记录弦号/目标 MIDI，真实采样实听待设备验收）
  testWidgetsWithSemantics('U09 点按试听：开关、连续录入、点弦选八度、静默操作与关闭停止',
      (tester) async {
    await state.setA4(442);
    final env = await pumpAudioEditor(tester);
    final player = env.player;
    final audition = env.audition;
    final session = env.session;
    expect(selectedSemantics(tester, const Key('sound-toggle')), isFalse);

    // 默认静音：录入不发声
    await tapPiano(tester, 'D');
    await flushAudio(tester);
    expect(player.plays, isEmpty, reason: '默认静音');
    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 6);

    // 开启扬声器：立即试听当前选中弦（6 弦 E2）
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    expect(selectedSemantics(tester, const Key('sound-toggle')), isTrue);
    expect(player.plays, hasLength(1));
    expect(fakeSampleString(player.plays.single.sample), 6);
    expect(
        fakeSoundingMidi(
            player.plays.single.sample, player.plays.single.scale, 442),
        closeTo(40, 1e-6));

    // 连续录入六音：在自动前进前取当前弦号和 MIDI
    const keys = ['D', 'A', 'D', 'F#', 'B', 'D'];
    const expectedMidis = [38, 45, 50, 54, 59, 62];
    final before = player.plays.length;
    for (final key in keys) {
      await tapPiano(tester, key);
      await flushAudio(tester);
    }
    expect(allMidis(tester), expectedMidis);
    final entered = player.plays.sublist(before);
    expect(entered, hasLength(6));
    for (var i = 0; i < 6; i++) {
      expect(fakeSampleString(entered[i].sample), 6 - i);
      expect(fakeSoundingMidi(entered[i].sample, entered[i].scale, 442),
          closeTo(expectedMidis[i], 1e-6));
    }

    // 点弦试听当前音高；再点当前弦展开八度仍试听原音高
    await tapString(tester, 5);
    await flushAudio(tester);
    var last = player.plays.last;
    expect(fakeSampleString(last.sample), 5);
    expect(fakeSoundingMidi(last.sample, last.scale, 442), closeTo(45, 1e-6));
    await tapString(tester, 5);
    await flushAudio(tester);
    last = player.plays.last;
    expect(fakeSoundingMidi(last.sample, last.scale, 442), closeTo(45, 1e-6));
    expect(find.byKey(const ValueKey('octave-A1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('octave-A1')));
    await tester.pumpAndSettle();
    await flushAudio(tester);
    last = player.plays.last;
    expect(fakeSampleString(last.sample), 5);
    expect(fakeSoundingMidi(last.sample, last.scale, 442), closeTo(33, 1e-6));
    expect(allMidis(tester)[1], 33);
    expect(selectedString(tester), 5);

    // 切换升降号 / 重置 / 输入文本 / 应用六音：静默更新
    final silentBefore = player.plays.length;
    await tester.tap(find.byKey(const Key('notation-toggle')));
    await tester.pumpAndSettle();
    await flushAudio(tester);
    expect(player.plays.length, silentBefore);
    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    await flushAudio(tester);
    expect(player.plays.length, silentBefore);
    await openQuick(tester);
    await flushAudio(tester);
    await tester.enterText(
        find.byKey(const Key('quick-input-field')), 'DADF#BD');
    await flushAudio(tester);
    expect(player.plays.length, silentBefore);
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    await flushAudio(tester);
    expect(player.plays.length, silentBefore);
    expect(allMidis(tester), expectedMidis);

    // 关闭试听：停止余音并撤销；静音时仍可编辑
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await tester.pump();
    expect(selectedSemantics(tester, const Key('sound-toggle')), isFalse);
    expect(audition.isSoundingFor('preset-editor'), isFalse);
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.stopped, isNotEmpty);
    await tapPiano(tester, 'E');
    await flushAudio(tester);
    expect(player.plays.length, silentBefore, reason: '静音后不发声');

    // 再开启后关闭弹窗：停止本弹窗音频
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    expect(player.plays.length, silentBefore + 1);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    expect(audition.isSoundingFor('preset-editor'), isFalse);
    await settleAudio(tester, audition);
  });

  // U10 快速连点 / 加载中关闭 / 播放失败 / 取消不改原值
  testWidgetsWithSemantics('U10 快速连点不迟到、加载中关闭撤销、音频失败可编辑保存、取消不改原值',
      (tester) async {
    // 快速连点：旧请求晚到被丢弃（开启后 E2 采样已缓存，另选第 5 弦未缓存采样做闸门）
    final env1 = await pumpAudioEditor(tester);
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    env1.player.plays.clear();
    final aStringFile =
        SteelSampleBank.resolve(string: 5, fret: 0, soundingMidi: 45)!.file;
    final gate1 = Completer<void>();
    env1.player.gates[aStringFile] = gate1;
    await tester.tap(find.byKey(const ValueKey('string-5')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('piano-D')));
    await tester.pump();
    await flushAudio(tester);
    expect(env1.player.plays, hasLength(1));
    expect(fakeSampleString(env1.player.plays.single.sample), 5);
    expect(
        fakeSoundingMidi(env1.player.plays.single.sample,
            env1.player.plays.single.scale, 440),
        closeTo(50, 1e-6));
    gate1.complete();
    await tester.pump();
    await flushAudio(tester);
    expect(env1.player.plays, hasLength(1), reason: '晚到的旧请求不发声');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(env1.session.results, [null]);
    expect(state.custom, isEmpty);
    expect(state.current.name, 'Standard');
    expect(env1.audition.isSoundingFor('preset-editor'), isFalse);
    await settleAudio(tester, env1.audition);

    // 加载中关闭弹窗：撤销待播请求，迟到不发声
    final env2 = await pumpAudioEditor(tester, size: const Size(800, 600));
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    expect(env2.player.plays, hasLength(1));
    env2.player.plays.clear();
    final gate2 = Completer<void>();
    env2.player.gates[aStringFile] = gate2;
    await tester.tap(find.byKey(const ValueKey('string-5')));
    await tester.pump();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(env2.session.results, [null]);
    expect(env2.audition.isSoundingFor('preset-editor'), isFalse);
    gate2.complete();
    await tester.pump();
    await flushAudio(tester);
    expect(env2.player.plays, isEmpty, reason: '退出后迟到请求不发声');
    await settleAudio(tester, env2.audition);

    // 模拟音频失败：仍可编辑与保存，无未处理异常
    final env3 = await pumpAudioEditor(tester);
    env3.player.engineDown = true;
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    await tapPiano(tester, 'F');
    await flushAudio(tester);
    expect(stringName(tester, 6), 'F2');
    expect(env3.player.plays, isEmpty);
    expect(state.custom, isEmpty, reason: '不自动保存');
    await enterName(tester, '音频失败也能保存');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(env3.session.results.length, 1);
    expect(env3.session.results.single, isNotNull);
    expect(state.custom.length, 1);
    expect(tester.takeException(), isNull);
    await settleAudio(tester, env3.audition);

    // 编辑时开启试听再取消：原预设与当前调弦保持原值
    final orig =
        await state.addCustom('原值', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await state.select(orig);
    final env4 = await pumpAudioEditor(tester, editing: orig);
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    await tapPiano(tester, 'C');
    await flushAudio(tester);
    expect(stringName(tester, 6), 'C2');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(env4.session.results, [null]);
    final savedOrig = state.custom.firstWhere((c) => c.id == orig.id);
    expect(savedOrig.strings.first.name, 'D2');
    expect(state.current.id, orig.id);
    await settleAudio(tester, env4.audition);
  });

  // U11 高音确认 / 失败重试 / 校验与连点
  testWidgetsWithSemantics('U11 高音确认取消回到草稿、写入失败重试一次成功、校验有效',
      (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    await st.addCustom('标准已存', ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await st.addCustom('已有名', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    st.failCount = 1;
    final session = await pumpEditor(tester, tuning: st);

    // 空名 / 保留后缀 / 同音高 / 重名
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('给它起个名字'), findsOneWidget);
    await enterName(tester, '坏名-暂存');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('名字不能以「-暂存」结尾'), findsOneWidget);
    await enterName(tester, '另一个命中音高');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「标准已存」'), findsOneWidget);
    await tapPiano(tester, 'F');
    await enterName(tester, '已有名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('名字已被使用：「已有名」是另一个调弦'), findsOneWidget);
    expect(st.custom.length, 2);

    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    await enterName(tester, 'U11 高音');
    await openQuick(tester);
    await applyQuick(tester, 'E2 A2 D3 G3 B3 G4');
    expect(find.byKey(const Key('high-note-warning')), findsOneWidget);
    expect(find.textContaining('第 1 弦'), findsOneWidget);

    // 高音确认取消：回到草稿，不提交
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('取消')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'G4']);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        'U11 高音');
    expect(st.custom.length, 2);
    expect(session.results, isEmpty);

    // 确认保存但写入失败：留在弹窗并保留草稿
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('仍要保存')));
    await tester.pumpAndSettle();
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'G4']);
    expect(st.custom.length, 2);
    expect(session.results, isEmpty);

    // 重试：确认后只成功提交一次
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('仍要保存')));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(session.results.length, 1);
    expect(session.results.single, isNotNull);
    expect(st.custom.length, 3);
    expect(st.custom.last.name, 'U11 高音');
  });

  // U12 窄屏 / 平板 / 放大文字 / 旋转 / 主题
  testWidgetsWithSemantics('U12 320/360/平板热区≥48且不重叠，旋转与切主题保留状态',
      (tester) async {
    const keyIds = [
      'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
    ];
    void checkNoOverlap(List<Rect> rects, String label) {
      for (var i = 0; i < rects.length; i++) {
        for (var j = i + 1; j < rects.length; j++) {
          expect(rects[i].overlaps(rects[j]), isFalse,
              reason: '$label 热区 $i 与 $j 不重叠');
        }
      }
    }

    final cases = [
      (const Size(320, 700), 1.0, false),
      (const Size(360, 700), 1.4, true),
      (const Size(420, 700), 1.0, false),
      (const Size(744, 1133), 1.0, false),
      (const Size(1150, 800), 1.0, true),
    ];
    for (final (size, scale, dark) in cases) {
      final session = await pumpEditor(tester,
          size: size, textScale: scale, dark: dark);
      expect(tester.takeException(), isNull, reason: '尺寸 $size 无溢出');
      final narrow = size.width <= 460;
      final dialogRect = tester.getRect(find.byType(PresetEditor));
      final labelRect = tester.getRect(find.text('名称'));
      expect(labelRect.left - dialogRect.left, closeTo(narrow ? 12 : 24, 0.5),
          reason: '$size 内边距');
      expect(tester.widget<Text>(find.text('新建调弦')).style!.fontSize,
          narrow ? 18 : 19,
          reason: '$size 标题字号');
      final noteLetter = tester.widget<Text>(find.descendant(
          of: find.byKey(const ValueKey('string-6')),
          matching: find.text('E')));
      expect(noteLetter.style!.fontSize, narrow ? 22 : 27,
          reason: '$size 六弦音名字号');

      final stringRects = <Rect>[];
      for (var n = 6; n >= 1; n--) {
        final r = tester.getRect(find.byKey(ValueKey('string-$n')));
        expect(r.width, greaterThanOrEqualTo(48.0),
            reason: '$size 第 $n 弦宽');
        expect(r.height, greaterThanOrEqualTo(48.0),
            reason: '$size 第 $n 弦高');
        stringRects.add(r);
      }
      checkNoOverlap(stringRects, '$size 弦格');

      final keyRects = <Rect>[];
      for (final id in keyIds) {
        final r = tester.getRect(find.byKey(ValueKey('piano-$id')));
        expect(r.width, greaterThanOrEqualTo(48.0), reason: '$size $id 宽');
        expect(r.height, greaterThanOrEqualTo(48.0), reason: '$size $id 高');
        keyRects.add(r);
      }
      checkNoOverlap(keyRects, '$size 音名键');
      // 顶排五个变化音居中压在下排相邻自然音的热区间隙中线上
      const gapPairs = [
        ('C', 'C#', 'D'),
        ('D', 'D#', 'E'),
        ('F', 'F#', 'G'),
        ('G', 'G#', 'A'),
        ('A', 'A#', 'B'),
      ];
      for (final (left, sharp, right) in gapPairs) {
        final lr = tester.getRect(find.byKey(ValueKey('piano-$left')));
        final rr = tester.getRect(find.byKey(ValueKey('piano-$right')));
        final sr = tester.getRect(find.byKey(ValueKey('piano-$sharp')));
        final mid = (lr.right + rr.left) / 2;
        expect((sr.center.dx - mid).abs(), lessThanOrEqualTo(0.5),
            reason: '$size $sharp 对齐 $left/$right 间隙中心');
      }

      final headerRects = [
        headerRect(tester, '重置'),
        headerRect(tester, '快捷输入'),
        headerRect(tester, '关闭'),
      ];
      for (final r in headerRects) {
        expect(r.width, greaterThanOrEqualTo(48.0));
        expect(r.height, greaterThanOrEqualTo(48.0));
      }
      checkNoOverlap(headerRects, '$size 顶栏');

      final notation = tester.getRect(find.byKey(const Key('notation-toggle')));
      final sound = tester.getRect(find.byKey(const Key('sound-toggle')));
      final cancel = tester.getRect(find.widgetWithText(TextButton, '取消'));
      final save = tester.getRect(find.widgetWithText(FilledButton, '保存'));
      for (final r in [notation, sound]) {
        expect(r.width, greaterThanOrEqualTo(48.0), reason: '$size 底栏开关宽');
        expect(r.height, greaterThanOrEqualTo(48.0), reason: '$size 底栏开关高');
      }
      expect(cancel.height, greaterThanOrEqualTo(48.0));
      expect(save.width, greaterThanOrEqualTo(48.0));
      expect(save.height, greaterThanOrEqualTo(48.0));
      checkNoOverlap([notation, sound, cancel, save], '$size 底栏');
      expect(tester.getSize(find.byKey(const Key('preset-name'))).height,
          greaterThanOrEqualTo(48.0));

      // 八度候选热区（且读屏可点击）
      await tapString(tester, 6);
      final octaveRects = <Rect>[];
      for (final n in ['E1', 'E2', 'E3', 'E4', 'E5', 'E6']) {
        final r = tester.getRect(find.byKey(ValueKey('octave-$n')));
        expect(r.width, greaterThanOrEqualTo(48.0), reason: '$size $n 宽');
        expect(r.height, greaterThanOrEqualTo(48.0), reason: '$size $n 高');
        expectTapAction(tester, ValueKey('octave-$n'));
        octaveRects.add(r);
      }
      checkNoOverlap(octaveRects, '$size 八度');
      // 选回当前八度收起候选
      await tester.tap(find.byKey(const ValueKey('octave-E2')));
      await tester.pumpAndSettle();
      expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);

      // 窄屏可滚动触达最右音名键
      if (size.width <= 360) {
        await tester.ensureVisible(find.byKey(const ValueKey('piano-B')));
        await tester.pumpAndSettle();
        await tapPiano(tester, 'B');
        expect(stringName(tester, 6), 'B1');
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(session.results, [null]);
    }

    // 旋转 / 切主题保留名称、六音、选中弦与开关状态
    final notifier = ValueNotifier<bool>(false);
    addTearDown(notifier.dispose);
    final env = await pumpAudioEditor(tester,
        size: const Size(360, 800), themeNotifier: notifier);
    await enterName(tester, 'U12 状态');
    await tapPiano(tester, 'D'); // 6 弦 D2，选中 5 弦
    await tapString(tester, 4);
    await tester.tap(find.byKey(const Key('notation-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sound-toggle')));
    await flushAudio(tester);
    await openQuick(tester);
    await tester.enterText(
        find.byKey(const Key('quick-input-field')), 'DADGB');
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(800, 360);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        'U12 状态');
    expect(allDisplays(tester), ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 4);
    expect(selectedSemantics(tester, const Key('notation-toggle')), isTrue);
    expect(selectedSemantics(tester, const Key('sound-toggle')), isTrue);
    expect(quickDraft(tester), 'DADGB', reason: '旋转保留展开状态与草稿');

    notifier.value = true;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        tester
            .widget<TextField>(find.byKey(const Key('preset-name')))
            .controller!
            .text,
        'U12 状态');
    expect(allDisplays(tester), ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(selectedString(tester), 4);
    expect(selectedSemantics(tester, const Key('notation-toggle')), isTrue);
    expect(selectedSemantics(tester, const Key('sound-toggle')), isTrue);
    expect(quickDraft(tester), 'DADGB', reason: '切主题保留展开状态与草稿');

    // 快捷输入展开时取消先收子层，再取消关闭
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(env.session.results, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(env.session.results, [null]);
    await settleAudio(tester, env.audition);
  });

  // U13 800×420 + 键盘 285：整层可滚动、无溢出、收起恢复布局与草稿
  testWidgetsWithSemantics('U13 极低高度+软键盘时整层可滚动且可达，收起恢复布局与草稿',
      (tester) async {
    tester.view.physicalSize = const Size(800, 420);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final results = <TuningPreset?>[];
    final markerKey = GlobalKey();
    await tester.pumpWidget(MaterialApp(
      theme: GuitarBarTheme.light(),
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Stack(children: [
            Positioned(
                left: 20,
                top: 20,
                child: SizedBox(key: markerKey, width: 80, height: 30)),
            Center(
              child: TextButton(
                key: const Key('open-editor'),
                onPressed: () async {
                  results.add(await showPresetEditor(ctx, state));
                },
                child: const Text('open'),
              ),
            ),
          ]),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final markerBefore = tester.getRect(find.byKey(markerKey));
    await tester.tap(find.byKey(const Key('open-editor')));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);

    // 快捷输入展开并制造错误
    await openQuick(tester);
    await tester.enterText(
        find.byKey(const Key('quick-input-field')), 'DADGB');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    expect(saveEnabled(tester), isFalse);

    // 系统键盘占 285：弹窗高度 ≤ 可用高度 90%，整层滚动可达
    expect(tester.testTextInput.isVisible, isTrue,
        reason: '快捷输入聚焦时软键盘保持可见');
    tester.view.viewInsets = const FakeViewPadding(bottom: 285);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.testTextInput.isVisible, isTrue,
        reason: '整层切换布局后焦点与软键盘保持');
    expect(tester.getSize(find.byType(PresetEditor)).height,
        lessThanOrEqualTo(0.9 * (420 - 285) + 0.5));
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('quick-apply')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-apply')).hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('quick-error')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-error')).hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('保存').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byKey(markerKey)), markerBefore,
        reason: '弹窗与键盘不挤压底层页面');

    // 收起键盘：恢复布局与草稿
    FocusManager.instance.primaryFocus?.unfocus();
    tester.view.viewInsets = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('quick-error')), findsOneWidget);
    expect(quickDraft(tester), 'DADGB');
    expect(allNames(tester), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(find.text('保存').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byKey(markerKey)), markerBefore);

    // 聚焦名称 + 键盘
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    await tester.tap(find.byKey(const Key('preset-name')));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 285);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.testTextInput.isVisible, isTrue,
        reason: '名称聚焦时整层切换后软键盘保持');
    expect(tester.getSize(find.byType(PresetEditor)).height,
        lessThanOrEqualTo(0.9 * (420 - 285) + 0.5));
    await tester.ensureVisible(find.byKey(const Key('preset-name')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preset-name')).hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('取消').hitTestable(), findsOneWidget);

    FocusManager.instance.primaryFocus?.unfocus();
    tester.view.viewInsets = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(results, [null]);
    expect(tester.getRect(find.byKey(markerKey)), markerBefore);
  });

  // U14 暂存改名只读布局与接口基线
  testWidgetsWithSemantics('U14 暂存改名只读：无重置/快捷/试听/升降号/音高键盘，取消不污染',
      (tester) async {
    await state.applyScoreTuning('曲名', ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4']);
    final staged = state.staging!;
    final session = await pumpEditor(tester,
        editing: staged, lockNotes: true, initialName: '曲名');
    expect(find.byTooltip('重置'), findsNothing);
    expect(find.byTooltip('快捷输入'), findsNothing);
    expect(find.byKey(const Key('notation-toggle')), findsNothing);
    expect(find.byKey(const Key('sound-toggle')), findsNothing);
    expect(find.byKey(const ValueKey('piano-C')), findsNothing);
    expect(find.byKey(const ValueKey('string-6')), findsNothing);
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('F#3'), findsOneWidget);
    await enterName(tester, '临时名');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.results, [null]);
    expect(state.staging?.id, staged.id);
    expect(state.staging!.name, '曲名-暂存');
    expect(state.staging!.strings.map((n) => n.midi).toList(),
        [38, 45, 50, 54, 59, 62]);
    expect(state.custom.length, 1);
  });

  // Esc 全局快捷键：任意一次失焦后仍生效
  testWidgetsWithSemantics('Esc 失焦后仍生效：点音名后、收起快捷输入后按 Esc 关闭弹窗',
      (tester) async {
    final s1 = await pumpEditor(tester);
    await tapPiano(tester, 'D'); // _pressNote 内 unfocus，焦点回到路由
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(s1.results, [null]);

    final s2 = await pumpEditor(tester);
    await openQuick(tester);
    await tester.tap(find.byTooltip('快捷输入')); // 收起并失焦
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-input-field')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(s2.results, [null]);
  });

  // 八度子层优先：取消 / 关闭 / 系统返回 / Esc 先收八度
  testWidgetsWithSemantics('八度展开时取消/关闭/系统返回/Esc 优先收起八度', (tester) async {
    final session = await pumpEditor(tester);
    Future<void> openOctave() async {
      await tapString(tester, 6);
      expect(find.byKey(const ValueKey('octave-E1')), findsOneWidget);
    }

    await openOctave();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const ValueKey('octave-E1')), findsNothing);
    expect(session.results, isEmpty);

    await openOctave();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const ValueKey('octave-E1')), findsNothing);
    expect(session.results, isEmpty);

    await openOctave();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const ValueKey('octave-E1')), findsNothing);
    expect(session.results, isEmpty);

    await openOctave();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsOneWidget);
    expect(find.byKey(const ValueKey('octave-E1')), findsNothing);
    expect(session.results, isEmpty);

    // 八度已收起，再按 Esc 退出弹窗
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(session.results, [null]);
  });

  // 窄屏键盘边缘渐隐
  testWidgetsWithSemantics('边缘渐隐：窄屏键盘按滚动位置显示左右渐隐，滚到末尾右渐隐消失并点到 B',
      (tester) async {
    await pumpEditor(tester, size: const Size(360, 700));
    expect(find.byKey(const ValueKey('piano-fade-left')), findsNothing);
    expect(find.byKey(const ValueKey('piano-fade-right')), findsOneWidget);
    expect(
        tester
            .widget<IgnorePointer>(
                find.byKey(const ValueKey('piano-fade-right')))
            .ignoring,
        isTrue,
        reason: '渐隐层不拦截点击热区');
    final scroll = find.descendant(
        of: find.byKey(const Key('piano-keys')),
        matching: find.byType(SingleChildScrollView));
    await tester.drag(scroll, const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('piano-fade-right')), findsNothing);
    expect(find.byKey(const ValueKey('piano-fade-left')), findsOneWidget);
    await tapPiano(tester, 'B');
    expect(stringName(tester, 6), 'B1');
    await tester.drag(scroll, const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('piano-fade-left')), findsNothing);
    expect(find.byKey(const ValueKey('piano-fade-right')), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgetsWithSemantics('宽屏键盘不滚动时无边缘渐隐', (tester) async {
    await pumpEditor(tester);
    expect(find.byKey(const ValueKey('piano-fade-left')), findsNothing);
    expect(find.byKey(const ValueKey('piano-fade-right')), findsNothing);
  });

  // 首次点弦提示
  testWidgetsWithSemantics('首次提示「再点选中弦可换八度」：展开八度后消失，重置恢复',
      (tester) async {
    await pumpEditor(tester);
    expect(find.byKey(const Key('octave-hint')), findsOneWidget);
    expect(find.text('再点选中弦可换八度'), findsOneWidget);
    // 点别的弦只选中，不展开八度：提示仍在。
    await tapString(tester, 3);
    expect(find.byKey(const Key('octave-hint')), findsOneWidget);
    // 点当前弦展开八度：提示消失。
    await tapString(tester, 3);
    expect(find.byKey(const ValueKey('octave-G3')), findsOneWidget);
    expect(find.byKey(const Key('octave-hint')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('octave-G3')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('octave-hint')), findsNothing);
    // 重置按首次处理：提示恢复。
    await tester.tap(find.byTooltip('重置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('octave-hint')), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  // 非 lockNotes 编辑态保存中拦截关闭 / 取消 / 返回 / 遮罩 / 连点
  testWidgetsWithSemantics('编辑态保存中拦截关闭/取消/返回/遮罩，连点只写一次',
      (tester) async {
    final db2 = AppDatabase(NativeDatabase.memory());
    addTearDown(db2.close);
    final st = _TestState(db2);
    await st.load();
    final orig = await st.addCustom(
        '编辑保护', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await st.select(orig);
    st.updateGate = Completer<void>();
    final session = await pumpEditor(tester, tuning: st, editing: orig);
    await enterName(tester, '编辑保护改');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(st.updateCalls, 1);
    expectTapAction(tester, const Key('header-close'), enabled: false);

    await tester.tap(find.byTooltip('关闭'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中关闭无效');

    await tester.tap(find.text('取消'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中取消无效');

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中系统返回无效');

    await tester.tapAt(const Offset(4, 4));
    await tester.pump();
    expect(find.byType(PresetEditor), findsOneWidget, reason: '保存中遮罩不关闭');

    await tester.tap(find.text('保存'), warnIfMissed: false);
    await tester.pump();
    await tester.tap(find.text('保存'), warnIfMissed: false);
    await tester.pump();
    expect(st.updateCalls, 1, reason: '连点只写一次');
    expect(session.results, isEmpty);

    st.updateGate!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(PresetEditor), findsNothing);
    expect(session.results.length, 1);
    expect(session.results.single!.id, orig.id);
    expect(st.updateCalls, 1);
    expect(st.custom.single.name, '编辑保护改');
  });
}
