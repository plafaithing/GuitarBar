import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/practice_state.dart';
import 'package:guitarbar/ui/scores/ab_record_session.dart';
import 'package:guitarbar/ui/scores/rec_panel.dart';
import 'package:guitarbar/ui/theme.dart';

// 面板回调的记录袋：每个回调一个计数 / 最近一次收到的参数。
class _Callbacks {
  int start = 0;
  int stop = 0;
  int overlay = 0;
  bool? overlayValue;
  final played = <PracticeRecording>[];
  final deleted = <PracticeRecording>[];

  RecPanel panel({
    AbRecordPhase phase = AbRecordPhase.idle,
    bool canStart = true,
    List<PracticeRecording> recordings = const [],
    bool overlayTick = false,
    String? error,
  }) =>
      RecPanel(
        phase: phase,
        canStart: canStart,
        recordings: recordings,
        overlayTick: overlayTick,
        error: error,
        onStart: () => start++,
        onStop: () => stop++,
        onPlay: played.add,
        onDelete: deleted.add,
        onOverlayTickChanged: (v) {
          overlay++;
          overlayValue = v;
        },
      );
}

Future<void> _pump(
  WidgetTester tester,
  Widget panel, {
  ThemeData? theme,
  double width = 400,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: theme ?? GuitarBarTheme.light(),
    home: Scaffold(
      body: Center(
        child: SizedBox(width: width, child: panel),
      ),
    ),
  ));
  await tester.pump();
}

PracticeRecording rec(String name, int durationMs) => PracticeRecording(
    file: 'recordings/$name', durationMs: durationMs);

void main() {
  final cb = _Callbacks();

  setUp(() {
    // 每个用例从头计数。
    cb.start = 0;
    cb.stop = 0;
    cb.overlay = 0;
    cb.overlayValue = null;
    cb.played.clear();
    cb.deleted.clear();
  });

  testWidgets('空闲且 AB 有效：标题、主按钮与提示正确，不显示回放区',
      (tester) async {
    await _pump(tester, cb.panel());
    expect(find.text('AB 段自检'), findsOneWidget);
    expect(find.text('开始干录 AB 段'), findsOneWidget);
    expect(find.text('录前先打 1 小节预备拍，谱声静音'), findsOneWidget);
    // 静音 / 耳机提示：录制时谱声静音，想跟着原曲练要戴耳机。
    expect(find.textContaining('想跟着原曲练请戴耳机'), findsOneWidget);
    expect(find.text('先设好 A、B 两点'), findsNothing);
    expect(find.text('停止录制'), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(find.text('听我弹的'), findsNothing);
  });

  testWidgets('AB 无效：提示先设 A、B，主按钮点不动', (tester) async {
    await _pump(tester, cb.panel(canStart: false));
    expect(find.text('先设好 A、B 两点'), findsOneWidget);
    expect(find.text('录前先打 1 小节预备拍，谱声静音'), findsNothing);
    expect(find.textContaining('想跟着原曲练请戴耳机'), findsNothing);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump();
    expect(cb.start, 0); // 置灰按钮不触发开始
  });

  testWidgets('预备拍与录音中：主按钮变"停止录制"，状态文字随阶段变化',
      (tester) async {
    await _pump(tester, cb.panel(phase: AbRecordPhase.countIn));
    expect(find.text('停止录制'), findsOneWidget);
    expect(find.text('预备拍中…'), findsOneWidget);
    expect(find.text('开始干录 AB 段'), findsNothing);

    await _pump(tester, cb.panel(phase: AbRecordPhase.recording));
    expect(find.text('停止录制'), findsOneWidget);
    expect(find.text('录音中…'), findsOneWidget);
  });

  testWidgets('出错信息优先显示在状态位', (tester) async {
    await _pump(tester,
        cb.panel(phase: AbRecordPhase.recording, error: '录音出错：设备拔出'));
    expect(find.text('录音出错：设备拔出'), findsOneWidget);
    expect(find.text('录音中…'), findsNothing);
  });

  testWidgets('点击主按钮触发对应回调', (tester) async {
    await _pump(tester, cb.panel());
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump();
    expect(cb.start, 1);

    await _pump(tester, cb.panel(phase: AbRecordPhase.recording));
    await tester.tap(find.text('停止录制'));
    await tester.pump();
    expect(cb.stop, 1);
  });

  testWidgets('录音列表：序号与时长，回放、删除回调带上对应条目',
      (tester) async {
    final r1 = rec('ab_a.wav', 11000); // 最新
    final r2 = rec('ab_b.wav', 62000);
    await _pump(tester, cb.panel(recordings: [r1, r2]));
    expect(find.text('第 1 条 · 0:11'), findsOneWidget);
    expect(find.text('第 2 条 · 1:02'), findsOneWidget);
    expect(find.text('回放叠轻打点校验拍子'), findsOneWidget);
    expect(find.byType(Switch), findsOneWidget);

    await tester.tap(find.text('听我弹的').first);
    await tester.pump();
    expect(cb.played.single, same(r1));

    await tester.tap(find.byTooltip('删除这条录音').first);
    await tester.pump();
    expect(cb.deleted.single, same(r1));
  });

  testWidgets('回放叠打点开关：变化上报，面板只展示传入的值',
      (tester) async {
    final r = rec('ab_a.wav', 1000);
    await _pump(tester, cb.panel(recordings: [r]));
    var sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.value, isFalse);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(cb.overlay, 1);
    expect(cb.overlayValue, isTrue);

    // 调用方保存后的值传回来展示。
    await _pump(tester, cb.panel(recordings: [r], overlayTick: true));
    sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.value, isTrue);
  });

  testWidgets('744 宽与 360 宽、浅色与深色主题都渲染完整不溢出',
      (tester) async {
    final recordings = [
      rec('ab_a.wav', 11000),
      rec('ab_b.wav', 62000),
      rec('ab_c.wav', 60000),
    ];
    for (final theme in [GuitarBarTheme.light(), GuitarBarTheme.dark()]) {
      for (final width in [744.0, 360.0]) {
        await _pump(tester, cb.panel(recordings: recordings),
            theme: theme, width: width);
        expect(tester.takeException(), isNull,
            reason: 'width=$width theme=${theme.brightness}');
        expect(find.text('第 3 条 · 1:00'), findsOneWidget);
      }
    }
  });
}
