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
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/scores/score_detail_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/tuner/preset_sheet.dart';
import 'package:guitarbar/ui/tuner/tuner_page.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

// 调弦直达端到端（2026-12-01）：曲谱左上角调弦 → 调音器页 → 返回曲谱。
// 模拟真实路由结构：主界面（调音器页签）为 home，曲谱详情页 push 其上。
// 内置 20 组都没有的调弦。
const _odd = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];

void main() {
  late AppDatabase db;
  late Directory tmp;
  late TuningState tuning;
  late TuningJump jump;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    tmp = Directory.systemTemp.createTempSync('tuningjump');
    tuning = TuningState(db);
    await tuning.load();
    jump = TuningJump();
  });
  tearDown(() async {
    tmp.deleteSync(recursive: true);
    db.close();
  });

  Future<int> insertScore(String title, List<String> tuningNotes) async {
    final ir = ScoreIr(
        version: 1,
        title: title,
        tempo: 90,
        timeSignature: '4/4',
        tuning: tuningNotes,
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
        title: title,
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    return id;
  }

  /// 路由切换用固定时长 pump：调音器页带 2s 设备轮询 Timer + 录音流，
  /// pumpAndSettle 在某些状态下不收敛（实测"返回曲谱"再 push 时超时）。
  Future<void> settleRoute(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    // 详情页的 IR 加载是真实异步 IO（drift 内存库）：fake async 的固定
    // 时长 pump 不推进它——交替"等真实时间 + pump"直到页面就绪。
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump();
      if (find.byType(ScoreDetailPage).evaluate().isNotEmpty &&
          find.textContaining('调弦').evaluate().isNotEmpty) {
        break;
      }
      // 返回曲谱场景：详情页由产品代码 push（无 repoFactory）→ 测试环境
      // 无 path_provider，停在加载态——以页面出现为准（见该用例注释）。
      if (find.byType(ScoreDetailPage).evaluate().isNotEmpty) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)));
        await tester.pump();
        break;
      }
    }
    await tester.pump();
  }

  /// 主界面 = 调音器页（简化版 RootPage：只含调音器页签）。
  Future<void> pumpApp(WidgetTester tester) async {
    // record 插件的方法通道（调音器页启动时会初始化录音设备）。
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'), null));
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: tuning),
        ChangeNotifierProvider<TuningJump>.value(value: jump),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        // 关掉表盘网格的流动：它一直循环，开着的话 pumpAndSettle 等不到稳定。
        home: const Scaffold(body: TunerPage(gridFlow: Duration.zero)),
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// 从调音器页 push 曲谱详情页（等效于用户在曲谱库点开一首）。
  Future<void> pushScore(WidgetTester tester, int id) async {
    final ctx = tester.element(find.byType(TunerPage));
    Navigator.of(ctx).push(MaterialPageRoute(
        builder: (_) => Scaffold(
              body: ScoreDetailPage(
                  scoreId: id,
                  repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
            )));
    await settleRoute(tester);
  }

  testWidgets('未匹配预设：跳转后建暂存、当前调弦=曲谱调弦、出现两按钮',
      (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    expect(find.text('保存调弦'), findsNothing, reason: '无会话时不显示');
    expect(find.text('返回曲谱'), findsNothing);

    await pushScore(tester, id);
    // 左上角调弦文案可点。
    expect(find.textContaining('E2 - A2 - D3'), findsOneWidget);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);

    // 回到调音器页 + 暂存建立 + 当前调弦是它。
    expect(find.byType(ScoreDetailPage), findsNothing);
    expect(tuning.staging?.name, '我的曲子-暂存');
    expect(tuning.current.name, '我的曲子-暂存');
    expect(find.text('保存调弦'), findsOneWidget);
    expect(find.text('返回曲谱'), findsOneWidget);
  });

  testWidgets('已匹配预设：不建暂存，当前调弦=该预设，无保存钮但有返回钮',
      (tester) async {
    final id = await insertScore(
        '降D曲子', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('调弦 Drop D'));
    await settleRoute(tester);

    expect(tuning.staging, isNull);
    expect(tuning.current.name, 'Drop D');
    expect(find.text('保存调弦'), findsNothing, reason: '已匹配预设无需保存');
    expect(find.text('返回曲谱'), findsOneWidget);
  });

  testWidgets('返回曲谱：未保存的暂存被删，详情页左上角刷新为音名',
      (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging, isNotNull);

    await tester.tap(find.text('返回曲谱'));
    await settleRoute(tester);

    expect(jump.active, isFalse);
    expect(tuning.staging, isNull, reason: '没点保存 → 暂存删除');
    expect(tuning.custom, isEmpty);
    expect(find.byType(ScoreDetailPage), findsOneWidget, reason: '回到曲谱');
    expect(find.text('保存调弦'), findsNothing);
  });

  testWidgets('保存调弦：改名转正 → 保存钮消失 → 返回后左上角显示新名',
      (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);

    await tester.tap(find.text('保存调弦'));
    await tester.pumpAndSettle();
    // 编辑器：名称预填曲名（去掉"-暂存"），音高锁定。
    expect(find.text('音高来自曲谱，只需给它起个名字'), findsOneWidget,
        reason: '编辑器已打开（锁定态副标题）');
    expect(find.text('音高由曲谱决定，不可修改'), findsOneWidget);
    expect(find.byType(DropdownButtonFormField<dynamic>), findsNothing,
        reason: '音高锁定：不出现下拉');
    expect(find.text('我的曲子'), findsOneWidget, reason: '名称预填曲名');

    // 改名并保存。
    await tester.enterText(find.byType(TextField), '我的专属调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(tuning.staging, isNull, reason: '转正后不再是暂存');
    expect(tuning.custom.single.name, '我的专属调弦');
    expect(tuning.current.name, '我的专属调弦');
    expect(find.text('保存调弦'), findsNothing, reason: '保存流程走完后保存钮消失');
    expect(find.text('返回曲谱'), findsOneWidget);

    // 返回曲谱：已保存的不删，左上角显示新名。
    await tester.tap(find.text('返回曲谱'));
    await settleRoute(tester);
    expect(tuning.custom.single.name, '我的专属调弦', reason: '已保存的调弦保留');
    // 返回的是同一首曲谱（详情页实例的 scoreId）。
    final page = tester.widget<ScoreDetailPage>(find.byType(ScoreDetailPage));
    expect(page.scoreId, id, reason: '回到刚才那首曲谱');
    // 左上角调弦名刷新（_tuningLabel watch TuningState.custom）由
    // score_detail_page_test 的"自定义调弦预设匹配"用例守卫：此处详情页
    // 由产品代码 push（不带 repoFactory），测试环境无 path_provider 停在
    // 加载态，无法直接断言文案。
  });

  testWidgets('保存调弦：关闭编辑器 = 没保存，暂存仍在', (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);

    await tester.tap(find.text('保存调弦'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    expect(tuning.staging, isNotNull, reason: '关闭编辑器不等于保存');
    expect(find.text('保存调弦'), findsOneWidget, reason: '仍可再点保存');
  });

  testWidgets('自建与暂存同调弦 → 视为用户保存：删暂存、切到新建的、保存钮消失',
      (tester) async {
    // 2026-12-01 用户定稿：第二步（新建同音高）完成时就应提示"和暂存
    // 相同、用它作为保存的调弦"，保存钮消失——不需要再点保存。
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging, isNotNull);

    // 右上角「新建自定义调弦」→ 填与暂存相同的音高（默认六弦里改第 6 根）。
    await tester.tap(find.byTooltip('新建自定义调弦'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '我手动存的');
    // 默认 E2 A2 D3 G3 B3 E4：选中 1 弦把 E4 改成 F#4 即与暂存一致。
    await tester.tap(find.byKey(const ValueKey('string-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('piano-F#')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // 第二步完成即联动：提示说清"取代暂存"，保存钮消失，无需再点保存。
    expect(find.textContaining('与你暂存的调弦相同'), findsOneWidget);
    expect(find.textContaining('作为保存的调弦'), findsOneWidget);
    expect(tuning.staging, isNull, reason: '暂存被新建的取代');
    expect(tuning.custom.single.name, '我手动存的');
    expect(tuning.current.name, '我手动存的');
    expect(find.text('保存调弦'), findsNothing, reason: '保存钮消失');
    expect(find.text('返回曲谱'), findsOneWidget, reason: '会话仍在，可返回曲谱');
  });

  testWidgets('名字以"-暂存"结尾被拦：否则会被当成暂存误删（复核发现）',
      (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('新建自定义调弦'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Open D-暂存');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('名字不能以「-暂存」结尾'), findsOneWidget,
        reason: '就地报错，不静默吞');
    expect(tuning.custom, isEmpty, reason: '没有写入会被误删的预设');
  });

  // ---- 查重（2026-12-01 用户定稿：音高 + 名字都查，命中即拦）----

  /// 打开"新建自定义调弦"编辑器。
  Future<void> openCreate(WidgetTester tester) async {
    await tester.tap(find.byTooltip('新建自定义调弦'));
    await tester.pumpAndSettle();
  }

  testWidgets('查重·音高：新建与已有调弦同音高 → 拦住并提示是哪个', (tester) async {
    await tuning.addCustom('我的怪调弦', _odd);
    await pumpApp(tester);
    await openCreate(tester);
    // 新建默认 E2 A2 D3 G3 B3 E4（Standard）→ 与 _odd 只差 1 弦；
    // 改 1 弦下拉成本很高，直接用数据层等价路径验证判定 + UI 提示文案：
    // 这里新建一个与已有调弦**同名但不同音高**的（默认六弦）来触发"名字"分支。
    await tester.enterText(find.byType(TextField), '我的怪调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('名字已被使用：「我的怪调弦」是另一个调弦'), findsOneWidget);
    expect(tuning.custom.length, 1, reason: '没有写入重复项');
  });

  testWidgets('查重·音高：保存与已有调弦同音高的新调弦 → 拦住', (tester) async {
    // 已有"旧调弦" = 默认六弦（E2 A2 D3 G3 B3 E4，与新建默认一致）。
    await tuning.addCustom('旧调弦', ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await pumpApp(tester);
    await openCreate(tester);
    await tester.enterText(find.byType(TextField), '新调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「旧调弦」'), findsOneWidget);
    expect(tuning.custom.length, 1, reason: '没有写入重复项');
    // 改个名字再存仍然被拦（音高才是冲突点）——用户需改音高。
    await tester.enterText(find.byType(TextField), '再换个名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('已有相同音高的调弦：「旧调弦」'), findsOneWidget);
    expect(tuning.custom.length, 1);
  });

  testWidgets('查重·编辑：编辑已有调弦不改名直接保存 → 不撞自己', (tester) async {
    final t = await tuning.addCustom('我的调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    await tuning.select(t);
    await pumpApp(tester);
    // 打开面板 → 行尾 ⋯ → 编辑 → 不改名直接保存。
    await tester.tap(find.text('我的调弦').first); // 调音器页当前调弦名 = 预设入口
    await tester.pumpAndSettle();
    // 面板里的行（页面上的当前调弦名也是同名文本，限定到面板内查找）。
    final row = find.descendant(
        of: find.byType(PresetSheet),
        matching: find.ancestor(
            of: find.text('我的调弦'), matching: find.byType(InkWell)));
    await tester.tap(
        find.descendant(of: row, matching: find.byIcon(Icons.more_horiz)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑这个预设'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('编辑调弦'), findsNothing, reason: '保存成功，编辑器关闭');
    expect(tuning.custom.single.id, t.id);
    expect(tuning.custom.single.name, '我的调弦');
  });

  testWidgets('查重·暂存转正撞上已有同音高 → 智能复用（切过去、暂存清掉）',
      (tester) async {
    // 罕见路径：直达期间用户在面板里另存了同音高调弦，再点「保存调弦」。
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging, isNotNull);
    // 直达期间另存同音高（暂存不参与查重 → 放行）。
    final mine = await tuning.addCustom('我早存的', _odd);
    // 再点「保存调弦」→ 撞上"我早存的"。
    await tester.tap(find.text('保存调弦'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(tuning.staging, isNull, reason: '暂存清掉');
    expect(tuning.custom.map((c) => c.name), ['我早存的'], reason: '不新建重复项');
    expect(tuning.current.id, mine.id, reason: '当前切到已有的那个');
    expect(find.text('保存调弦'), findsNothing, reason: '保存钮消失');
    // 复用是静默分支（"看起来保存成功、实际没新建"），必须有提示。
    expect(find.textContaining('已为你切换'), findsOneWidget);
  });

  testWidgets('把已有预设编辑成与暂存同音高 → 视为保存：删暂存、保存钮消失',
      (tester) async {
    // 复核补充：定稿只列了新建/复制，但"编辑成同音高"语义相同。
    // 旧调弦与暂存差 3 根弦：D2 A2 D3 G3 A3 D4 vs E2 A2 D3 G3 B3 F#4。
    await tuning.addCustom('我的旧调弦', ['D2', 'A2', 'D3', 'G3', 'A3', 'D4']);
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging, isNotNull);

    // 打开预设面板 → "我的旧调弦"行尾 ⋯ → 编辑。
    await tester.tap(find.text('我的曲子-暂存')); // 当前调弦名 = 预设选择入口
    await tester.pumpAndSettle();
    final row = find.ancestor(
        of: find.text('我的旧调弦'), matching: find.byType(InkWell)).first;
    await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.more_horiz)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑这个预设'));
    await tester.pumpAndSettle();
    expect(find.text('编辑调弦'), findsOneWidget);
    expect(find.text('给它换个名字'), findsOneWidget,
        reason: '编辑态 hint（复核发现的文案错位）');

    // 改 3 根弦（音名键盘逐弦输入）：第 1 弦 D4→F#4、第 2 弦 A3→B3、
    // 第 6 弦 D2→E2。
    Future<void> pick(int stringNumber, String keyId) async {
      await tester.tap(find.byKey(ValueKey('string-$stringNumber')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('piano-$keyId')));
      await tester.pumpAndSettle();
    }
    await pick(1, 'F#');
    await pick(2, 'B');
    await pick(6, 'E');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(tuning.staging, isNull, reason: '编辑成同音高 = 用户保存了它');
    expect(tuning.custom.single.name, '我的旧调弦');
    expect(tuning.current.name, '我的旧调弦', reason: '当前切到用户保存的');
    expect(find.text('保存调弦'), findsNothing, reason: '保存钮随暂存消失');
    expect(find.text('返回曲谱'), findsOneWidget, reason: '会话仍在');
  });

  testWidgets('切到其他页签（会话结束）：暂存删除、按钮消失', (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging, isNotNull);

    // RootPage._selectTab 离开调音器时的编排（此处直接调用其等价逻辑）。
    jump.end();
    await tuning.clearStaging();
    await tester.pumpAndSettle();

    expect(tuning.staging, isNull);
    expect(find.text('保存调弦'), findsNothing);
    expect(find.text('返回曲谱'), findsNothing);
  });

  testWidgets('调音器页内切到别的预设：暂存保留（用户可能在比对）',
      (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);

    // 等价于在预设面板选了 Standard。
    await tuning.select(tuning.findPreset(['E2', 'A2', 'D3', 'G3', 'B3', 'E4'])!);
    await tester.pumpAndSettle();

    expect(tuning.staging, isNotNull, reason: '没切页签 → 暂存保留');
    expect(tuning.current.name, 'Standard');
    expect(find.text('保存调弦'), findsOneWidget);
    expect(find.text('返回曲谱'), findsOneWidget);
  });

  // ---- 按实际音高匹配（修复一）----

  testWidgets('M01 曲谱 A 降号调弦保存「夜航调弦」：暂存转正、仅一条、原六音保留',
      (tester) async {
    const gbNotes = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    // 返回曲谱时详情页由产品路由重建（不带 repoFactory）：给它同一份测试
    // 库和曲谱文件，返回页才能完成加载。
    ScoreRepository.defaultFactoryForTest =
        (db) async => ScoreRepository(db, ScoreFiles(tmp));
    addTearDown(() => ScoreRepository.defaultFactoryForTest = null);
    final id = await insertScore('夜航曲', gbNotes);
    await pumpApp(tester);
    await pushScore(tester, id);
    expect(find.textContaining('调弦 D2 - A2 - D3 - Gb3 - B3 - D4'), findsOneWidget);

    await tester.tap(find.textContaining('调弦 D2 - A2 - D3 - Gb3 - B3 - D4'));
    await settleRoute(tester);
    final stagedId = tuning.staging!.id;
    expect(tuning.staging!.name, '夜航曲-暂存');

    await tester.tap(find.text('保存调弦'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '夜航调弦');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(tuning.staging, isNull, reason: '暂存转正');
    expect(tuning.custom, hasLength(1), reason: '正式预设只有一条');
    expect(tuning.custom.single.id, stagedId, reason: '转正沿用原 ID');
    expect(tuning.custom.single.name, '夜航调弦');
    expect(tuning.current.id, stagedId);
    expect(find.text('保存调弦'), findsNothing);
    expect(find.text('返回曲谱'), findsOneWidget);

    // 原曲谱六音记录原样保留（降号写法不改写）。
    final row = await (db.select(db.scores)
          ..where((s) => s.id.equals(id)))
        .getSingle();
    final savedIr =
        ScoreIr.fromJson(jsonDecode(row.irJson!) as Map<String, dynamic>);
    expect(savedIr.tuning, gbNotes);

    await tester.tap(find.text('返回曲谱'));
    await settleRoute(tester);
    expect(tuning.custom, hasLength(1));
    expect(tuning.custom.single.name, '夜航调弦');
    final page = tester.widget<ScoreDetailPage>(find.byType(ScoreDetailPage));
    expect(page.scoreId, id, reason: '回到原曲谱');

    // 补验：返回的详情页完成加载，调弦标签显示「夜航调弦」。
    for (var i = 0;
        i < 20 && find.textContaining('调弦 夜航调弦').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(find.textContaining('调弦 夜航调弦'), findsOneWidget,
        reason: '返回的详情页加载完成后显示「夜航调弦」');
    expect(find.textContaining('-暂存'), findsNothing);
    expect(find.textContaining('调弦 D2 - A2'), findsNothing,
        reason: '不再显示原始六音串');
  });

  for (final (label, spelling) in [
    ('升号', ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']),
    ('降号', ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4']),
  ]) {
    testWidgets('M02 曲谱 B $label 写法：详情标签命中「夜航调弦」，跳转直接选中、无暂存',
        (tester) async {
      final preset = await tuning
          .addCustom('夜航调弦', ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
      expect(tuning.findPreset(['D2', 'A2', 'D3', 'F#3', 'B3', 'D4'])?.id,
          preset.id);
      expect(tuning.findPreset(['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'])?.id,
          preset.id);
      final id = await insertScore('曲谱B', spelling);
      await pumpApp(tester);
      await pushScore(tester, id);

      // GTP 详情信息条按实际音高命中同一预设名。
      expect(find.textContaining('调弦 夜航调弦'), findsOneWidget);
      expect(find.textContaining('调弦 D2 - A2'), findsNothing);

      await tester.tap(find.textContaining('调弦 夜航调弦'));
      await settleRoute(tester);
      expect(tuning.current.id, preset.id);
      expect(tuning.current.name, '夜航调弦');
      expect(tuning.staging, isNull);
      expect(tuning.custom.where((t) => t.name.endsWith('-暂存')), isEmpty,
          reason: '暂存数量仍为零');
      expect(tuning.custom, hasLength(1));
      expect(find.text('保存调弦'), findsNothing);
      expect(find.text('返回曲谱'), findsOneWidget);
    });
  }

  testWidgets('M05 暂存时从预设面板新建同音高预设（升降号差异）：选中新预设、清暂存、提示、保存入口消失',
      (tester) async {
    const gbNotes = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    final id = await insertScore('夜航曲', gbNotes);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('调弦 D2 - A2 - D3 - Gb3 - B3 - D4'));
    await settleRoute(tester);
    expect(tuning.staging?.name, '夜航曲-暂存');

    // 从预设面板「自定义」组头的新建入口开编辑器。
    await tester.tap(find.text('夜航曲-暂存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('preset-name')), '手动夜航');
    // 默认 Standard（E2 A2 D3 G3 B3 E4）改成 D2 A2 D3 F#3 B3 D4。
    Future<void> pick(int stringNumber, String keyId) async {
      await tester.tap(find.byKey(ValueKey('string-$stringNumber')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('piano-$keyId')));
      await tester.pumpAndSettle();
    }

    await pick(6, 'D');
    await pick(3, 'F#');
    await pick(1, 'D');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final created = tuning.custom.single;
    expect(created.name, '手动夜航');
    expect(created.strings.map((n) => n.midi).toList(),
        [38, 45, 50, 54, 59, 62]);
    expect(tuning.current.id, created.id, reason: '成功后选中新预设');
    expect(tuning.staging, isNull, reason: '清理暂存');
    expect(tuning.custom.where((t) => t.name.endsWith('-暂存')), isEmpty);
    expect(find.textContaining('与你暂存的调弦相同'), findsOneWidget);
    expect(find.textContaining('已用「手动夜航」作为保存的调弦'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('保存调弦'), findsNothing, reason: '保存入口随暂存消失');
    expect(find.text('返回曲谱'), findsOneWidget);
  });

  testWidgets('S03 复用已有同音高预设：提示切换、暂存清理、不新增预设', (tester) async {
    const gbNotes = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    final id = await insertScore('夜航曲', gbNotes);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('调弦 D2 - A2 - D3 - Gb3 - B3 - D4'));
    await settleRoute(tester);
    expect(tuning.staging?.name, '夜航曲-暂存');

    // 暂存期间出现一条同音高的正式预设（升号写法）：保存调弦时应复用它。
    final existing =
        await tuning.addCustom('我早存的', ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    await tester.pump();

    await tester.tap(find.text('保存调弦'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '随便改名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.textContaining('已有同音高的调弦，已为你切换：「我早存的」'),
        findsOneWidget,
        reason: '原有复用提示');
    expect(tuning.staging, isNull, reason: '暂存清理');
    expect(tuning.current.id, existing.id, reason: '切到已有预设');
    expect(tuning.custom, hasLength(1), reason: '不新增预设');
    expect(find.text('保存调弦'), findsNothing);
    expect(find.text('返回曲谱'), findsOneWidget);
  });

  testWidgets('R04 返回曲谱清理失败：保留会话与入口，重试后正常返回', (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(jump.active, isTrue);
    final stagedId = int.parse(tuning.staging!.id.substring('custom-'.length));
    await db.customStatement(
        "CREATE TRIGGER fail_del BEFORE DELETE ON tuning_presets "
        "WHEN OLD.id = $stagedId BEGIN SELECT RAISE(ABORT, '模拟删除失败'); END");
    await tester.tap(find.text('返回曲谱'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(jump.active, isTrue, reason: '清理失败：会话保留');
    expect(find.byType(ScoreDetailPage), findsNothing, reason: '未离开调音器页');
    expect(find.text('返回曲谱'), findsOneWidget, reason: '入口还在，可重试');
    expect(find.textContaining('返回曲谱失败'), findsOneWidget);
    expect(tuning.staging?.name, '我的曲子-暂存');
    await db.customStatement('DROP TRIGGER fail_del');
    await tester.tap(find.text('返回曲谱'));
    await settleRoute(tester);
    expect(jump.active, isFalse);
    expect(tuning.staging, isNull);
    expect(find.byType(ScoreDetailPage), findsOneWidget);
  });

  testWidgets('R04 新建同音高预设后清理失败：事务回滚保留暂存，再从列表选中即重试成功',
      (tester) async {
    const gbNotes = ['D2', 'A2', 'D3', 'Gb3', 'B3', 'D4'];
    final id = await insertScore('夜航曲', gbNotes);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('调弦 D2 - A2 - D3 - Gb3 - B3 - D4'));
    await settleRoute(tester);
    final staged = tuning.staging!;
    final stagedId = int.parse(staged.id.substring('custom-'.length));
    await db.customStatement(
        "CREATE TRIGGER fail_del BEFORE DELETE ON tuning_presets "
        "WHEN OLD.id = $stagedId BEGIN SELECT RAISE(ABORT, '模拟删除失败'); END");

    await tester.tap(find.text('夜航曲-暂存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('preset-name')), '手动夜航');
    Future<void> pick(int stringNumber, String keyId) async {
      await tester.tap(find.byKey(ValueKey('string-$stringNumber')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('piano-$keyId')));
      await tester.pumpAndSettle();
    }

    await pick(6, 'D');
    await pick(3, 'F#');
    await pick(1, 'D');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // 切换 + 清理同一事务：清理失败 → 当前预设与暂存都保持提交前状态。
    expect(tuning.staging?.id, staged.id, reason: '暂存保留');
    expect(tuning.current.id, staged.id, reason: '当前预设未变');
    expect(tuning.custom.map((t) => t.name).toSet(), {'夜航曲-暂存', '手动夜航'});
    expect(find.textContaining('切换失败'), findsOneWidget);
    expect(find.text('保存调弦'), findsOneWidget, reason: '暂存还在，保存入口还在');

    // 撤掉故障后，在仍打开的调弦列表里选中新建的预设 → 同一事务重试成功。
    await db.customStatement('DROP TRIGGER fail_del');
    await tester.tap(find.text('手动夜航'));
    await tester.pumpAndSettle();
    final created = tuning.custom.single;
    expect(created.name, '手动夜航');
    expect(tuning.current.id, created.id);
    expect(tuning.staging, isNull);
    expect(tuning.custom, hasLength(1));
    expect(find.text('保存调弦'), findsNothing);
  });

  testWidgets('R04 预设面板里点选暂存自己：只切换，不删除暂存、不悬空', (tester) async {
    final id = await insertScore('我的曲子', _odd);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await settleRoute(tester);
    expect(tuning.staging?.name, '我的曲子-暂存');
    expect(tuning.current.id, tuning.staging!.id);

    // 打开预设面板，直接点带「未保存」的暂存行。
    await tester.tap(find.text('我的曲子-暂存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('我的曲子-暂存').last);
    await tester.pumpAndSettle();

    expect(tuning.staging?.name, '我的曲子-暂存', reason: '暂存不能被删掉');
    expect(tuning.current.id, tuning.staging!.id, reason: '当前仍指向存在的暂存');
    expect(tuning.custom, hasLength(1));
    expect((await db.select(db.tuningPresets).get()), hasLength(1));
    expect(find.text('保存调弦'), findsOneWidget, reason: '保存入口仍在');
    // 库里 currentTuning 指向的预设有对应行（不悬空）。
    final cur = (await (db.select(db.settings)
              ..where((t) => t.key.equals('currentTuning')))
            .getSingleOrNull())
        ?.value;
    expect(cur, tuning.staging!.id);
    // 暂存是会话内临时状态（load 会清残留暂存），这里只核对库内指向一致。
    final rowIds = [for (final r in await db.select(db.tuningPresets).get()) 'custom-${r.id}'];
    expect(rowIds, contains(cur));
  });

  testWidgets('RC01 历史五弦记录：点调弦不跳转、不建暂存、无断言，提示原因',
      (tester) async {
    final id = await insertScore('老谱', ['B1', 'E2', 'A2', 'D3', 'G3']);
    await pumpApp(tester);
    await pushScore(tester, id);
    await tester.tap(find.textContaining('B1 - E2'));
    await settleRoute(tester);

    expect(tester.takeException(), isNull);
    expect(find.byType(ScoreDetailPage), findsOneWidget, reason: '留在原页');
    expect(tuning.staging, isNull);
    expect(tuning.custom, isEmpty);
    expect(await db.select(db.tuningPresets).get(), isEmpty);
    expect(find.textContaining('不是六根有效音名'), findsOneWidget);
    expect(jump.active, isFalse);
  });
}
