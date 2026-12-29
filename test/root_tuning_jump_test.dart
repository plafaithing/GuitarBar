import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart' hide TuningPreset;
import 'package:guitarbar/state/practice_timer.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/root.dart';
import 'package:guitarbar/ui/scores/score_detail_page.dart';
import 'package:guitarbar/ui/scores/scores_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/tuner/tuner_page.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

// RootPage 层的调弦直达编排（2026-12-01）：真实 RootPage 走
// "曲谱 → 点调弦 → 自动切调音器页签 → 切去别的页签 → 暂存清掉"。
const _odd = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];

void main() {
  late AppDatabase db;
  late Directory tmp;
  late TuningState tuning;
  late TuningJump jump;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    tmp = Directory.systemTemp.createTempSync('rootjump');
    tuning = TuningState(db);
    await tuning.load();
    jump = TuningJump();
    PracticeTimer.init(db); // RootPage 顶栏读 PracticeTimer.I
    // window_manager / record 插件通道（RootPage 与调音器页启动时调用）。
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in const [
      'window_manager',
      'com.llfbandit.record/messages',
    ]) {
      m.setMockMethodCallHandler(MethodChannel(ch), (call) async => null);
    }
    addTearDown(() {
      for (final ch in const [
        'window_manager',
        'com.llfbandit.record/messages',
      ]) {
        m.setMockMethodCallHandler(MethodChannel(ch), null);
      }
    });
  });
  tearDown(() async {
    tmp.deleteSync(recursive: true);
    // 必须 await：db.close() 异步关闭流查询（StreamQueryStore.markAsClosed
    // 排零时长 Timer），不等它完成则 flutter_test 报 Timer 残留。
    await db.close();
  });

  Future<int> insertScore() async {
    final ir = ScoreIr(
        version: 1,
        title: '我的曲子',
        tempo: 90,
        timeSignature: '4/4',
        tuning: _odd,
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            const MeasureIr(index: 0, confidence: 0, failed: false, notes: [
              NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
                  technique: null, confidence: null),
            ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '我的曲子',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    return id;
  }

  /// 交替"等真实时间 + pump"直到 [ready] 为真（页面含真实异步 IO）。
  Future<void> settle(WidgetTester tester,
      {bool Function()? ready, int rounds = 30}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      if (ready != null && ready()) break;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
    }
    await tester.pump();
  }

  /// 真实 RootPage 为 home，曲谱详情页 push 其上（等同曲谱库打开）。
  Future<void> pumpRoot(WidgetTester tester) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: tuning),
        ChangeNotifierProvider<TuningJump>.value(value: jump),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
        ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const RootPage(),
      ),
    ));
    await settle(tester);
  }

  /// 测试体末尾**在测试体内**卸载 widget 树（不能放 tearDown：那时
  /// tester.pump 不再推进 fake async 的定时器队列）。卸载会让 drift 流
  /// 查询关闭并排一个零时长 Timer（个人中心页的练习记录 watch）、调音器
  /// 页取消 2s 轮询——随后推进时间把它们消费掉，否则 flutter_test 报
  /// "Timer is still pending"。
  Future<void> teardownTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
  }

  /// 点底栏页签（窄屏 NavigationBar 的 label）。
  Future<void> tapTab(WidgetTester tester, String label) async {
    // 只点底栏 NavigationBar 内的 label（页面正文里也有同名文字，如
    // 工具箱里的入口——点那个不会切页签）。
    await tester.tap(find.descendant(
        of: find.byType(NavigationBar), matching: find.text(label)));
    await settle(tester);
  }

  testWidgets('点曲谱调弦 → 自动切到调音器页签；切去别的页签 → 暂存清掉、按钮消失',
      (tester) async {
    // 窄屏布局（<900：底栏切页签、无侧栏）。侧栏头部在测试字体 Ahem 下
    // 会溢出（每个字都是方块，比真实字体宽）——与本功能无关，走窄屏避开。
    tester.view.physicalSize = const Size(820, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final id = await insertScore();
    await pumpRoot(tester);
    // 初始在调音器页签 → 先切到工具箱（曲谱库所在）。
    await tapTab(tester, '工具箱');

    // 还原真实路由栈：[主界面, 曲谱库, 详情页]——曲谱库是工具箱页签里
    // push 进来的（Navigator.push），详情页再从曲谱库 push。
    // （首版测试直接从根 push 详情页、漏了曲谱库这一层，所以没抓到
    // "点调弦只回到曲谱库"的 bug——2026-12-01 用户实测。）
    final ctx = tester.element(find.byType(RootPage));
    Navigator.of(ctx).push(MaterialPageRoute(
        builder: (_) => ScoresPage(
            repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)))));
    await settle(tester, rounds: 8);
    expect(find.byType(ScoresPage), findsOneWidget);
    Navigator.of(ctx).push(MaterialPageRoute(
        builder: (_) => Scaffold(
              body: ScoreDetailPage(
                  scoreId: id,
                  repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
            )));
    await settle(tester,
        ready: () => find.textContaining('E2 - A2 - D3').evaluate().isNotEmpty);
    expect(find.textContaining('E2 - A2 - D3'), findsOneWidget);

    // 点左上角调弦 → 详情页关闭、RootPage 自动切回调音器页签。
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    // 就绪条件要含曲谱库：popUntil 后两层路由都退场，widget 在退场动画
    // 期间仍在树上——只等详情页消失会在曲谱库还没卸载时提前断言。
    await settle(tester,
        ready: () =>
            find.byType(ScoreDetailPage).evaluate().isEmpty &&
            find.byType(ScoresPage).evaluate().isEmpty,
        rounds: 30);
    expect(find.byType(ScoreDetailPage), findsNothing, reason: '详情页已关闭');
    expect(find.byType(ScoresPage), findsNothing,
        reason: '曲谱库那层也必须 pop 掉——否则它盖在主界面上，切了页签也看不见');
    expect(jump.active, isTrue);
    expect(tuning.staging?.name, '我的曲子-暂存');
    // 调音器页在前台（可见且可交互）：保存/返回按钮可点。
    expect(find.text('返回曲谱'), findsOneWidget);
    // 调音器页签须被自动切到前台：调音器页上层所有 IgnorePointer 都不忽略。
    // （不能只取 .first：调音器页内部还有别的 IgnorePointer。）
    final ignoring = [
      for (final e in find.ancestor(
              of: find.byType(TunerPage),
              matching: find.byType(IgnorePointer))
              .evaluate())
        (e.widget as IgnorePointer).ignoring
    ];
    expect(ignoring, isNotEmpty);
    expect(ignoring.every((g) => g == false), isTrue,
        reason: '调音器页签须被自动切到前台（非 IgnorePointer）');

    // ---- 返回曲谱：路由栈还原为 [主界面, 曲谱库, 详情页] ----
    // （只 push 详情页的话，用户在曲谱里按返回会直接回主界面、跳过曲谱库。）
    await tester.tap(find.text('返回曲谱'));
    await settle(tester,
        ready: () => find.byType(ScoreDetailPage).evaluate().isNotEmpty,
        rounds: 20);
    expect(find.byType(ScoreDetailPage), findsOneWidget);
    expect(jump.active, isFalse, reason: '返回即结束会话');
    expect(tuning.staging, isNull, reason: '没保存 → 暂存删除');
    expect(find.text('返回曲谱'), findsNothing);
    final nav = Navigator.of(tester.element(find.byType(RootPage)));
    expect(nav.canPop(), isTrue, reason: '曲谱库那层要还原在栈里');
    // 在曲谱里按返回 → 回到曲谱库（不是直接回主界面）。
    nav.pop();
    await settle(tester,
        ready: () => find.byType(ScoreDetailPage).evaluate().isEmpty,
        rounds: 20);
    expect(find.byType(ScoresPage), findsOneWidget,
        reason: '详情页返回后应回到曲谱库');

    // 切去别的页签 → 会话结束、暂存清掉、按钮消失。
    // （重新发起一次直达以回到调音器页并建立会话。）
    nav.popUntil((r) => r.isFirst);
    await settle(tester,
        ready: () => find.byType(ScoresPage).evaluate().isEmpty, rounds: 20);
    await tapTab(tester, '工具箱');
    await tuning.applyScoreTuning('我的曲子', _odd);
    jump.begin(1);
    await settle(tester);
    expect(find.text('返回曲谱'), findsOneWidget);
    await tapTab(tester, '个人中心');
    expect(jump.active, isFalse, reason: '离开调音器 = 会话结束');
    expect(tuning.staging, isNull, reason: '没点保存 → 暂存删除');
    expect(tuning.custom, isEmpty);
    expect(find.text('返回曲谱'), findsNothing);
    expect(find.text('保存调弦'), findsNothing);
    await teardownTree(tester);
  });

  testWidgets('已在调音器页签时发起直达：不重复切页、不误清暂存', (tester) async {
    // 窄屏布局（<900：底栏切页签、无侧栏）。侧栏头部在测试字体 Ahem 下
    // 会溢出（每个字都是方块，比真实字体宽）——与本功能无关，走窄屏避开。
    tester.view.physicalSize = const Size(820, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpRoot(tester); // 停在调音器页签
    // 直接发起会话（等同从别处进入直达，而当前已在调音器页）。
    await tuning.applyScoreTuning('我的曲子', _odd);
    jump.begin(1);
    await settle(tester);

    expect(find.text('返回曲谱'), findsOneWidget);
    expect(tuning.staging, isNotNull);
    // 会话开始这一下不能触发"离开调音器"的清理。
    expect(jump.active, isTrue);
    await teardownTree(tester);
  });

  testWidgets('R04 切页签清理暂存失败：会话保留，故障撤销后再切页即清理', (tester) async {
    tester.view.physicalSize = const Size(820, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpRoot(tester);
    await tuning.applyScoreTuning('我的曲子', _odd);
    jump.begin(1);
    await settle(tester);
    final stagedId = int.parse(tuning.staging!.id.substring('custom-'.length));
    await db.customStatement(
        "CREATE TRIGGER fail_del BEFORE DELETE ON tuning_presets "
        "WHEN OLD.id = $stagedId BEGIN SELECT RAISE(ABORT, '模拟删除失败'); END");

    await tapTab(tester, '个人中心');
    expect(jump.active, isTrue, reason: '清理失败：会话保留');
    expect(tuning.staging, isNotNull);
    expect(find.textContaining('清理失败'), findsOneWidget);

    await db.customStatement('DROP TRIGGER fail_del');
    await tapTab(tester, '调音器');
    expect(find.text('返回曲谱'), findsOneWidget, reason: '回到调音器仍可重试');
    await tapTab(tester, '工具箱');
    expect(jump.active, isFalse, reason: '清理成功后会话结束');
    expect(tuning.staging, isNull);
    await teardownTree(tester);
  });
}
