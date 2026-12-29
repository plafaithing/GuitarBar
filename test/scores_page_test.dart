import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/main.dart' show applyUiScale;
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/scores/image_order_dialog.dart';
import 'package:guitarbar/ui/scores/scores_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

/// 写入抛错的仓库替身（round2 1.5 弹窗异常保护用例）。
class _ThrowingRepo extends ScoreRepository {
  _ThrowingRepo(super.db, super.files);
  @override
  Future<void> addScoresToCollection(int cid, Iterable<int> scoreIds) async =>
      throw StateError('模拟写入失败');
}

void main() {
  // 每用例独立环境：内存库 + 临时曲谱目录。
  (AppDatabase, Directory) makeEnv() {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scorespage');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    return (db, tmp);
  }

  // 页面自带 Scaffold 壳（MaterialApp home 直挂，测试壳分叉会掩盖缺壳问题）。
  Future<void> pumpPage(WidgetTester tester, AppDatabase db, Directory tmp,
          {ScoreRepository Function()? repoFactory}) =>
      tester.pumpWidget(MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: db),
          // 页面按当前调弦预设匹配曲谱的调弦（副标题、筛选项）。
          ChangeNotifierProvider<TuningState>.value(value: TuningState(db)),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoresPage(
                repoFactory:
                    repoFactory ?? () => ScoreRepository(db, ScoreFiles(tmp)))),
      ));

  TuningState tuningOf(WidgetTester tester) =>
      Provider.of<TuningState>(tester.element(find.byType(ScoresPage)),
          listen: false);

  /// 直接插一行曲谱。默认是可播放的 GTP、标准调弦。
  Future<int> seed(AppDatabase db, String title,
          {String type = 'gtp',
          String? tuning = 'E2,A2,D3,G3,B3,E4',
          bool pinned = false,
          DateTime? opened,
          String? irJson = '{"measures":[]}'}) =>
      db.into(db.scores).insert(ScoresCompanion.insert(
          title: title,
          sourceType: type,
          sourcePath: '',
          tuning: Value(tuning),
          irJson: Value(irJson),
          pinned: Value(pinned),
          lastOpenedAt: Value(opened)));

  /// 工作台卡片（键以 wb-pinned- / wb-recent- 开头）。
  Finder wbCards(String section) => find.byWidgetPredicate((w) =>
      w is Container &&
      w.key is ValueKey<String> &&
      (w.key as ValueKey<String>).value.startsWith('wb-$section-'));

  Future<void> typeQuery(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField).first, text);
    await tester.pump();
  }

  testWidgets('空态显示导入引导', (tester) async {
    final (db, tmp) = makeEnv();
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.text('Guitar Pro 可播放，图片和 PDF 可阅读'), findsOneWidget);
    expect(find.text('导入第一份曲谱'), findsOneWidget);
    // 点空态导入按钮会直接进入导入流程（不抛异常；测试环境没有文件选择器
    // 插件，由 _pickFiles 兜底成提示）。
    await tester.tap(find.byKey(const Key('scores-empty-import')));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.takeException(), isNull);
    expect(find.text('导入第一份曲谱'), findsOneWidget, reason: '取消后空态仍在');
  });

  testWidgets('搜索框短提示；聚焦后给出组合查询示例', (tester) async {
    final (db, tmp) = makeEnv();
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.decoration!.hintText, '搜索曲谱、拼音或调弦');
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField).first).decoration!.hintText,
        contains('空格组合多条件'));
  });

  testWidgets('列表行显示标题与查看器状态', (tester) async {
    final (db, tmp) = makeEnv();
    // 直接插行 + 同步造一张页图；不走 importScore——真实异步文件 IO
    // 在 FakeAsync 测试区会挂死。
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '测试曲', sourceType: 'image', sourcePath: 'scores/1/source.png'));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync([0]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.text('测试曲'), findsOneWidget);
    expect(find.textContaining('查看器'), findsOneWidget);
  });

  // 重命名（2026-11-03 用户需求）：保存时校验非空/无空格/同类型唯一。
  // 对话框输入框要限定在 AlertDialog 内——页面背后还有搜索框 TextField。
  Finder dialogField(WidgetTester tester) => find.descendant(
      of: find.byType(AlertDialog), matching: find.byType(TextField));

  Future<void> seedTwo(WidgetTester tester, AppDatabase db) async {
    await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '甲曲', sourceType: 'image', sourcePath: ''));
    await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '乙曲', sourceType: 'image', sourcePath: ''));
  }

  // 重命名入口（三点菜单已删）：长按行 → 卡片浮层 → 卡内编辑钮。
  // 固定帧 pump（页面内持续动画会让 pumpAndSettle 超时）。
  Future<void> openRenameViaCard(WidgetTester tester, String title) async {
    await tester.longPress(find.text(title).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('重命名'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('重命名：同类型重名自动递增（2026-11-07 语义）', (tester) async {
    final (db, tmp) = makeEnv();
    await seedTwo(tester, db);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    // 列表按拼音首字母分组排序：第一行是甲曲（jia → J 组）。改成乙曲
    //（撞名）→ 自动递增保存为「乙曲 (1)」。
    await openRenameViaCard(tester, '甲曲');
    await tester.enterText(dialogField(tester), '乙曲');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('乙曲 (1)'), findsOneWidget);
    final rows = await db.select(db.scores).get();
    expect(rows.where((r) => r.title == '乙曲 (1)'), hasLength(1));
    expect(rows.where((r) => r.title == '乙曲'), hasLength(1)); // 原名仍在
  });

  testWidgets('重命名：内部空格允许、两侧空格 trim 后保存', (tester) async {
    final (db, tmp) = makeEnv();
    await seedTwo(tester, db);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    // 乙曲行：内部空格合法；两侧空格 trim 掉。
    await openRenameViaCard(tester, '乙曲');
    await tester.enterText(dialogField(tester), '  乙 曲  ');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('乙 曲'), findsOneWidget); // trim 后显示，无错误拦截
  });

  testWidgets('重命名：合法名字保存生效', (tester) async {
    final (db, tmp) = makeEnv();
    await seedTwo(tester, db);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await openRenameViaCard(tester, '甲曲');
    await tester.enterText(dialogField(tester), '甲曲_v2');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('甲曲_v2'), findsOneWidget);
    final rows = await db.select(db.scores).get();
    expect(rows.firstWhere((r) => r.title == '甲曲_v2').title, '甲曲_v2');
  });

  // —— 练琴工作台（2026-12-11 规格书 2.2）——
  testWidgets('工作台：置顶区稳固显示，最近打开只列 5 首且不含已置顶的曲谱', (tester) async {
    final (db, tmp) = makeEnv();
    final base = DateTime(2026, 12, 11, 10);
    for (var i = 0; i < 3; i++) {
      // 置顶曲也有打开时间，但只出现在置顶区。
      await seed(db, '热手曲 $i', pinned: true, opened: base.add(Duration(minutes: i)));
    }
    final recentIds = <int>[];
    for (var i = 0; i < 6; i++) {
      recentIds.add(await seed(db, '新谱 $i', opened: base.add(Duration(hours: i + 1))));
    }
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.text('置顶常练（热手 / 保留曲目 · 3 首）'), findsOneWidget);
    expect(wbCards('pinned'), findsNWidgets(3));
    expect(find.text('最近打开（自动去重 · 固定最多 5 首）'), findsOneWidget);
    expect(wbCards('recent'), findsNWidgets(5));
    // 最近打开的 5 首：最早打开的"新谱 0"被挤出，最新的"新谱 5"在列。
    expect(find.byKey(ValueKey('wb-recent-${recentIds.first}')), findsNothing);
    expect(find.byKey(ValueKey('wb-recent-${recentIds.last}')), findsOneWidget);

    // 一旦输入搜索词，工作台收起，直接给出精确列表。
    await typeQuery(tester, '新谱');
    expect(wbCards('pinned'), findsNothing);
    expect(wbCards('recent'), findsNothing);
    expect(find.text('新谱 0'), findsOneWidget);
  });

  testWidgets('调弦实时重匹配：新增自定义调弦后，副标题从原始音名变成预设名', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '流行云', tuning: 'C#2,G#2,E3,G#3,B3,E4');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.textContaining('C#2-G#2-E3-G#3-B3-E4'), findsOneWidget);

    await tuningOf(tester)
        .addCustom('押尾特殊调弦', ['C#2', 'G#2', 'E3', 'G#3', 'B3', 'E4']);
    await tester.pumpAndSettle();
    expect(find.textContaining('押尾特殊调弦'), findsOneWidget);
    expect(find.textContaining('C#2-G#2'), findsNothing);
  });

  testWidgets('M01 曲谱库副标题与筛选项：降号六音记录命中升号预设「夜航调弦」', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '夜航曲', tuning: 'D2,A2,D3,Gb3,B3,D4');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.textContaining('D2-A2-D3-Gb3-B3-D4'), findsOneWidget);

    await tuningOf(tester)
        .addCustom('夜航调弦', ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
    await tester.pumpAndSettle();
    // 副标题显示预设名（曲谱自己的降号记录不改写）。
    expect(find.textContaining('夜航调弦'), findsOneWidget);
    expect(find.textContaining('D2-A2-D3-Gb3'), findsNothing);
    // 筛选项里出现预设名，勾选后仍留下该曲。
    await tester.tap(find.text('调弦: 全部'));
    await tester.pumpAndSettle();
    expect(find.text('夜航调弦'), findsOneWidget);
    await tester.tap(find.text('夜航调弦'));
    await tester.pumpAndSettle();
    expect(find.text('夜航曲'), findsOneWidget);
    expect(find.text('调弦: 夜航调弦'), findsOneWidget);
    // 曲谱六音记录原样保留。
    final row = await (db.select(db.scores)
          ..where((s) => s.title.equals('夜航曲')))
        .getSingle();
    expect(row.tuning, 'D2,A2,D3,Gb3,B3,D4');
  });

  testWidgets('没设置调弦的 PDF 谱：副标题只写类型和页数，不误标成标准调弦', (tester) async {
    final (db, tmp) = makeEnv();
    final id = await seed(db, '卡农', type: 'pdf', tuning: null, irJson: null);
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync([0]);
    File(p.join(tmp.path, '$id', 'page-002.png')).writeAsBytesSync([0]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.textContaining('PDF · 2 页 · 查看器'), findsOneWidget);
    expect(find.textContaining('Standard'), findsNothing);
  });

  testWidgets('设置过调弦/变调夹/速度的 PDF 谱：副标题与工作台卡片只读展示（无编辑入口）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '带参数 PDF',
        sourceType: 'pdf',
        sourcePath: '',
        irJson: const Value(null),
        tuning: const Value('D2,A2,D3,G3,A3,D4'),
        capo: const Value(2),
        bpm: const Value(96),
        pinned: const Value(true)));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync([0]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    // 列表副标题：类型 页数 · 调弦 · Capo · BPM · 查看器。
    expect(find.textContaining('PDF · 1 页 · DADGAD · Capo 2 · 96 BPM'),
        findsOneWidget);
    // 置顶曲进工作台：卡片同一套只读展示（琥珀调弦名 + 淡色 Capo/BPM）。
    expect(
        find.descendant(
            of: wbCards('pinned'),
            matching: find.textContaining('DADGAD · Capo 2 · 96 BPM')),
        findsOneWidget);
    // 只读：列表行内没有任何编辑按钮。
    expect(find.byTooltip('设置调弦'), findsNothing);
  });

  testWidgets('自动预填的 PDF 谱：调弦下拉筛得出、按调弦名搜索搜得到', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '预填 PDF',
        type: 'pdf', tuning: 'D2,A2,D3,G3,A3,D4', irJson: null);
    await seed(db, '标准 GTP');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    // 下拉里出现 DADGAD，勾选后只剩这份 PDF 谱。
    await tester.tap(find.text('调弦: 全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('DADGAD'));
    await tester.pumpAndSettle();
    expect(find.text('预填 PDF'), findsOneWidget);
    expect(find.text('标准 GTP'), findsNothing);

    // 清掉筛选（菜单底部「显示全部」），收起菜单后按调弦名搜索同样能命中。
    await tester.tap(find.byKey(const ValueKey('tuning-show-all')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('调弦: 全部'), findsOneWidget);
    await typeQuery(tester, 'dadgad');
    expect(find.text('预填 PDF'), findsOneWidget);
    expect(find.text('标准 GTP'), findsNothing);
  });

  // —— 搜索（拼音、分词、高亮）——
  bool hasHighlight(WidgetTester tester) =>
      tester.widgetList<RichText>(find.byType(RichText)).any((r) {
        bool span(InlineSpan s) => switch (s) {
              TextSpan(:final style, :final children) =>
                style?.backgroundColor != null ||
                    (children?.any(span) ?? false),
              _ => false,
            };
        return span(r.text);
      });

  testWidgets('搜索：拼音首字母能搜到曲名，命中的片段高亮', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '风之诗 (押尾光太郎)');
    await seed(db, 'Twilight');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await typeQuery(tester, 'fzs');
    expect(find.text('风之诗 (押尾光太郎)'), findsOneWidget);
    expect(find.text('Twilight'), findsNothing);
    // 拼音命中在曲名上没有对应的字，不高亮。
    expect(hasHighlight(tester), isFalse);

    // 空格分词取交集：曲名片段 + 调弦名。曲名里的"风之"被高亮。
    await typeQuery(tester, '风之 standard');
    expect(find.text('风之诗 (押尾光太郎)'), findsOneWidget);
    expect(hasHighlight(tester), isTrue);
    // 搜索框尾部的一键清空。
    await tester.tap(find.byTooltip('清空全部条件'));
    await tester.pumpAndSettle();
    expect(find.text('Twilight'), findsOneWidget);
  });

  // —— 类型与调弦筛选胶囊 ——
  testWidgets('调弦筛选：选具体调弦时排除未设置调弦的曲谱，选"未设置"只留未设置的', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '标准调弦曲');
    await seed(db, 'PDF 谱', type: 'pdf', tuning: null, irJson: null);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    await tester.tap(find.text('调弦: 全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Standard'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('调弦: Standard'), findsOneWidget);
    expect(find.text('标准调弦曲'), findsOneWidget);
    expect(find.text('PDF 谱'), findsNothing);

    // 菜单底部「显示全部」清空调弦维度，再勾未设置调弦。
    await tester.tap(find.text('调弦: Standard'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuning-show-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('未设置调弦 (PDF/图片)'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('调弦: 未设置调弦'), findsOneWidget);
    expect(find.text('PDF 谱'), findsOneWidget);
    expect(find.text('标准调弦曲'), findsNothing);
    expect(find.text('共 1 首'), findsOneWidget);

    // 类型胶囊与调弦胶囊取交集。
    await tester.tap(find.text('类型: 全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GTP').last);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('PDF 谱'), findsNothing);
    expect(find.text('当前筛选条件下无匹配曲谱'), findsOneWidget);
    expect(find.textContaining('类型「GTP」'), findsOneWidget);
    expect(find.textContaining('调弦「未设置调弦」'), findsOneWidget);

    // 空结果页的一键清空。
    await tester.tap(find.text('清空全部筛选'));
    await tester.pumpAndSettle();
    expect(find.text('标准调弦曲'), findsOneWidget);
    expect(find.text('PDF 谱'), findsOneWidget);
    expect(find.text('类型: 全部'), findsOneWidget);
    expect(find.text('调弦: 全部'), findsOneWidget);
  });

  testWidgets('调弦下拉：特殊调弦超过 5 种时折叠，条目多时出现过滤框', (tester) async {
    final (db, tmp) = makeEnv();
    const presets = [
      'E2,A2,D3,G3,B3,E4',
      'D2,A2,D3,G3,B3,E4',
      'D2,A2,D3,G3,A3,D4',
      'D2,A2,D3,F#3,A3,D4',
    ];
    for (final (i, t) in presets.indexed) {
      await seed(db, '预设曲 $i', tuning: t);
    }
    await seed(db, 'PDF 谱', type: 'pdf', tuning: null, irJson: null);
    // 7 种没命中预设的调弦：前 5 种单列，后 2 种折叠进"其他特殊调弦"。
    const rares = [
      'A1,A2,A3,A4,A5,A6',
      'B1,B2,B3,B4,B5,B6',
      '31,32,33,34,35,36',
      '41,42,43,44,45,46',
      '51,52,53,54,55,56',
      '61,62,63,64,65,66',
      '71,72,73,74,75,76',
    ];
    for (final (i, t) in rares.indexed) {
      await seed(db, '特调曲 $i', tuning: t);
    }
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    await tester.tap(find.text('调弦: 全部'));
    await tester.pumpAndSettle();
    expect(find.text('其他特殊调弦（2 种）'), findsOneWidget);
    expect(find.text('展开全部 7 种特殊调弦'), findsOneWidget);
    // 条目超过 12 项：顶部出现过滤框。
    expect(find.text('过滤调弦名称或音名…'), findsOneWidget);

    // 选"其他特殊调弦"：只留下被折叠的那两种调弦的曲谱。7 种曲数相同，
    // 按名称排序后 A1、B1 两种排在最后被折叠。下拉限高可滚动，先把它
    // 滚进可视区再点。
    await tester.ensureVisible(find.text('其他特殊调弦（2 种）'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '下拉限高，不应溢出');
    await tester.tap(find.text('其他特殊调弦（2 种）'));
    await tester.pumpAndSettle();
    expect(find.text('特调曲 0'), findsOneWidget);
    expect(find.text('特调曲 1'), findsOneWidget);
    expect(find.text('特调曲 5'), findsNothing);
    expect(find.text('调弦: 其他特殊调弦'), findsOneWidget);
  });

  // —— 多选安全：全选只选筛选结果 ——
  testWidgets('多选模式下 Ctrl+A 只全选当前筛选结果，不波及被筛掉的曲谱', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '甲曲');
    final yi = await seed(db, '乙曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await typeQuery(tester, '乙');
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // 删除所选：只删乙曲，甲曲还在。
    await tester.tap(find.text('删除 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    final rows = await db.select(db.scores).get();
    expect(rows.where((r) => r.deletedAt != null).map((r) => r.id), [yi]);
    expect(rows.where((r) => r.deletedAt == null).map((r) => r.title), ['甲曲']);
  });

  testWidgets('之前勾选、后来被筛掉的曲谱不会进入批量删除队列', (tester) async {
    final (db, tmp) = makeEnv();
    final jia = await seed(db, '甲曲');
    await seed(db, '乙曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    // 先勾上甲曲，再搜出乙曲并全选：全选只认当前筛选结果，甲曲被取消。
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('甲曲'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await typeQuery(tester, '乙');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // 不全选的情形：只勾着甲曲，然后把它筛掉再点删除——被筛掉的甲曲
    // 不删，并退出多选。
    await typeQuery(tester, '');
    await tester.pumpAndSettle();
    await tester.tap(find.text('甲曲')); // 勾上甲曲 → {乙, 甲}
    await tester.pumpAndSettle();
    await tester.tap(find.text('乙曲')); // 取消乙曲 → {甲}
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await typeQuery(tester, '乙');
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除 1'));
    await tester.pumpAndSettle();
    final rows = await db.select(db.scores).get();
    expect(rows.where((r) => r.deletedAt != null), isEmpty,
        reason: '选中的曲谱已被筛掉，不能删除');
    expect(rows.firstWhere((r) => r.id == jia).deletedAt, isNull);
    // 没有可删的：直接退出多选，删除按钮消失。
    expect(find.text('曲谱库'), findsOneWidget);
    expect(find.text('删除 1'), findsNothing);
  });

  testWidgets('列表行没有三点按钮；左滑露出 置顶 / 重命名 / 删除，置顶后行上带标记', (tester) async {
    final (db, tmp) = makeEnv();
    final jia = await seed(db, '甲曲');
    await seed(db, '乙曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.more_vert), findsNothing);

    await tester.drag(find.text('甲曲'), const Offset(-260, 0));
    await tester.pumpAndSettle();
    // 每一行的左滑层里都有一枚"置顶常练"，甲曲排在第一行。
    await tester.tap(find.text('置顶常练').first);
    await tester.pumpAndSettle();
    expect((await db.select(db.scores).get()).firstWhere((r) => r.id == jia).pinned, isTrue);
    // 列表行上的"常练置顶"标记，以及工作台的置顶区。
    expect(find.text('常练置顶'), findsOneWidget);
    expect(wbCards('pinned'), findsOneWidget);
  });

  testWidgets('窄屏（宽 360）不溢出：搜索、导入、筛选胶囊折行显示', (tester) async {
    final (db, tmp) = makeEnv();
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (var i = 0; i < 3; i++) {
      await seed(db, '曲谱 $i', tuning: i == 1 ? null : 'E2,A2,D3,G3,B3,E4', pinned: i == 0);
    }
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('类型: 全部'), findsOneWidget);
    expect(find.text('调弦: 全部'), findsOneWidget);
    await tester.tap(find.text('调弦: 全部'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('未设置调弦 (PDF/图片)'), findsOneWidget);
  });

  testWidgets('删除确认：说明是移入回收站、7 天内可恢复', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '甲曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.drag(find.text('甲曲'), const Offset(-260, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('将曲谱移入回收站？'), findsOneWidget);
    expect(find.textContaining('7 天内可以在右上角的回收站里恢复'), findsOneWidget);
    expect(find.textContaining('不可恢复'), findsNothing);
    expect(find.textContaining('识谱结果'), findsNothing);
  });

  testWidgets('批量删除的确认：同样说明移入回收站、7 天内可恢复', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '甲曲');
    await seed(db, '乙曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('甲曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('乙曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除 2'));
    await tester.pumpAndSettle();
    expect(find.text('将 2 份曲谱移入回收站？'), findsOneWidget);
    expect(find.textContaining('7 天内可以在右上角的回收站里恢复'), findsOneWidget);
    expect(find.textContaining('不可恢复'), findsNothing);
  });

  testWidgets('左滑后点"重命名"再取消：展开的行自动弹回', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '甲曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(find.text('甲曲')).dx;
    await tester.drag(find.text('甲曲'), const Offset(-260, 0));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('甲曲')).dx, lessThan(before - 100),
        reason: '左滑后行向左让出操作按钮');

    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('甲曲')).dx, closeTo(before, 1),
        reason: '对话框取消后，行已经回到原位');
  });

  testWidgets('工作台卡片：长按和鼠标右键都能打开预览卡片', (tester) async {
    final (db, tmp) = makeEnv();
    final id = await seed(db, '甲曲', pinned: true);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    final card = find.byKey(ValueKey('wb-pinned-$id'));
    // 预览卡片里会渲染谱面，有持续动画：用固定帧推进。
    Future<void> pumpCard() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await tester.longPress(card);
    await pumpCard();
    expect(find.textContaining('导入于'), findsOneWidget, reason: '长按打开预览');
    // 列表行的左滑层里也有一枚"取消置顶"，这里只要求预览卡片的按钮在。
    expect(find.text('取消置顶'), findsWidgets);
    await tester.tapAt(const Offset(4, 300)); // 点浮层外关闭
    await pumpCard();
    expect(find.textContaining('导入于'), findsNothing);

    final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
    await mouse.addPointer(location: tester.getCenter(card));
    await pumpCard();
    await mouse.down(tester.getCenter(card));
    await pumpCard();
    await mouse.up();
    await pumpCard();
    expect(find.textContaining('导入于'), findsOneWidget, reason: '右键打开预览');
  });

  // —— 合集分类、三胶囊多选与批量操作（2026-12-16 规格 2.1–2.4）——
  testWidgets('三胶囊多选：连勾不关菜单，维度内 OR、跨维度 AND', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final b = await seed(db, '乙曲',
        type: 'pdf', tuning: 'D2,A2,D3,G3,A3,D4', irJson: null);
    await seed(db, '丙曲', type: 'image', irJson: null);
    final c1 = await repo.createCollection('热手');
    final c2 = await repo.createCollection('专练');
    await repo.addScoresToCollection(c1.id, [a]);
    await repo.addScoresToCollection(c2.id, [b]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    // 合集菜单连勾两项：菜单保持打开
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${c1.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('col-opt-${c2.id}')), findsOneWidget,
        reason: '连勾不自动关闭菜单');
    await tester.tap(find.byKey(ValueKey('col-opt-${c2.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('col-opt-unclassified')), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('合集: 热手 +1'), findsOneWidget);
    expect(find.text('甲曲'), findsOneWidget);
    expect(find.text('乙曲'), findsOneWidget);
    expect(find.text('丙曲'), findsNothing);

    // 类型菜单连勾 PDF + 图片，跨维度 AND：只剩乙曲
    await tester.tap(find.byKey(const ValueKey('filter-type')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('type-opt-pdf')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('type-opt-image')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('type-opt-image')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('类型: PDF +1'), findsOneWidget);
    expect(find.text('乙曲'), findsOneWidget);
    expect(find.text('甲曲'), findsNothing);
    expect(find.text('丙曲'), findsNothing);

    // 空态摘要列出各维度多项名称（顿号分隔）
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('col-opt-unclassified')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await typeQuery(tester, '不存在的词');
    expect(find.textContaining('合集「热手、专练、未归类曲谱」'), findsOneWidget);
    expect(find.textContaining('类型「PDF、图片」'), findsOneWidget);
  });

  testWidgets('多选操作条：全选 / 取消全选按当前筛选结果切换', (tester) async {
    final (db, tmp) = makeEnv();
    await seed(db, '甲曲');
    await seed(db, '乙曲');
    await seed(db, '丙曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('取消全选'), findsNothing);
    expect(find.text('删除 1'), findsNothing);

    await typeQuery(tester, '甲');
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('选择曲谱'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);

    await typeQuery(tester, '');
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选 3 项'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('选择曲谱'), findsOneWidget);
  });

  testWidgets('单一合集筛选下：批量移出「合集」快捷钮', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final b = await seed(db, '乙曲');
    final c = await seed(db, '丙曲');
    final hot = await repo.createCollection('热手');
    final focus = await repo.createCollection('专练');
    await repo.addScoresToCollection(hot.id, [a, b]);
    await repo.addScoresToCollection(focus.id, [a, c]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${hot.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('甲曲'), findsOneWidget);
    expect(find.text('乙曲'), findsOneWidget);
    expect(find.text('丙曲'), findsNothing);

    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('移出「热手」'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-remove-current')));
    await tester.pumpAndSettle();

    expect(find.text('曲谱库'), findsOneWidget, reason: '移出后退出多选');
    expect(find.text('「热手」还没有曲谱'), findsOneWidget,
        reason: '空合集专属引导态（round2 1.2）');
    expect(await repo.scoreIdsInCollection(hot.id), isEmpty);
    expect((await repo.scoreIdsInCollection(focus.id)).toSet(), {a, c});
  });

  testWidgets('单一合集筛选：移出当前与归入/移出并存、添加钮可加曲（round2 1.1）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final b = await seed(db, '乙曲');
    final c = await seed(db, '丙曲');
    final hot = await repo.createCollection('热手');
    await repo.addScoresToCollection(hot.id, [a]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${hot.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    // 导入按钮下方出现添加钮。
    expect(find.byKey(const ValueKey('add-to-collection')), findsOneWidget);
    // 多选下：单一合集 → 移出快捷钮与归入/移出主钮并存（round2 1.1）。
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-remove-current')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-collections')), findsOneWidget);
    await tester.tap(find.byTooltip('完成')); // 退出多选
    await tester.pumpAndSettle();
    // 添加弹窗：只列未加入的乙/丙，全选后提交。
    await tester.tap(find.byKey(const ValueKey('add-to-collection')));
    await tester.pumpAndSettle();
    final inDlg = find.byType(AlertDialog);
    expect(find.descendant(of: inDlg, matching: find.text('乙曲')), findsOneWidget);
    expect(find.descendant(of: inDlg, matching: find.text('丙曲')), findsOneWidget);
    expect(find.descendant(of: inDlg, matching: find.text('甲曲')), findsNothing);
    await tester.tap(find.descendant(of: inDlg, matching: find.text('全选')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加进「热手」'));
    await tester.pumpAndSettle();
    expect((await repo.scoreIdsInCollection(hot.id)).toSet(), {a, b, c});
  });

  testWidgets('单选空合集：专属引导态+添加按钮（round2 1.2）', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    await seed(db, '甲曲');
    final empty = await repo.createCollection('空合集');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${empty.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('「空合集」还没有曲谱'), findsOneWidget);
    expect(find.text('当前筛选条件下无匹配曲谱'), findsNothing);
    expect(find.text('+ 添加曲谱到「空合集」'), findsOneWidget);
    // 点引导按钮打开选曲弹窗，添加后列表立即展示。
    await tester.tap(find.text('+ 添加曲谱到「空合集」'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加进「空合集」'));
    await tester.pumpAndSettle();
    expect(find.text('甲曲'), findsOneWidget);
    expect(await repo.scoreIdsInCollection(empty.id), isNotEmpty);
  });

  testWidgets('空合集叠加不命中搜索：退回通用无匹配态（round2 1.2）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    await seed(db, '甲曲');
    final empty = await repo.createCollection('空合集');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${empty.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '不存在的词');
    await tester.pumpAndSettle();
    expect(find.text('当前筛选条件下无匹配曲谱'), findsOneWidget);
    expect(find.text('「空合集」还没有曲谱'), findsNothing);
  });

  testWidgets('添加弹窗：搜索过滤后全选只作用可见项、隐藏已勾保留（round2 1.3）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    await seed(db, '甲曲');
    await seed(db, '乙曲');
    await seed(db, '丙曲');
    final col = await repo.createCollection('目标');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${col.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+ 添加曲谱到「目标」'));
    await tester.pumpAndSettle();
    final dlg = find.byType(AlertDialog);
    // 搜索"甲"→ 可见 1 项；全选只勾它。
    await tester.enterText(
        find.descendant(of: dlg, matching: find.byType(TextField)), '甲');
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: dlg, matching: find.text('全选')));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 首（当前显示 1 / 3）'), findsOneWidget);
    // 清空搜索：隐藏项未被误勾，已勾保留。
    await tester.enterText(
        find.descendant(of: dlg, matching: find.byType(TextField)), '');
    await tester.pumpAndSettle();
    expect(find.text('已选 1 / 3'), findsOneWidget);
    // 再全选 → 3 项全勾；提交写入 3 首。
    await tester.tap(find.descendant(of: dlg, matching: find.text('全选')));
    await tester.pumpAndSettle();
    expect(find.text('已选 3 / 3'), findsOneWidget);
    await tester.tap(find.text('添加进「目标」'));
    await tester.pumpAndSettle();
    expect((await repo.scoreIdsInCollection(col.id)).length, 3);
  });

  testWidgets('添加弹窗保存抛错：恢复可点不卡死（round2 1.5）', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    await seed(db, '甲曲');
    final col = await repo.createCollection('目标');
    await pumpPage(tester, db, tmp,
        repoFactory: () => _ThrowingRepo(db, ScoreFiles(tmp)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${col.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+ 添加曲谱到「目标」'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加进「目标」'));
    await tester.pumpAndSettle();
    // 抛错后弹窗仍在、确认按钮恢复可点（非永久禁用）。
    expect(find.byType(AlertDialog), findsOneWidget);
    final btn = tester.widget<FilledButton>(
        find.ancestor(of: find.text('添加进「目标」'), matching: find.byType(FilledButton)));
    expect(btn.onPressed, isNotNull);
    expect(find.textContaining('添加失败'), findsOneWidget);
  });

  testWidgets('添加曲谱钮：非空合集显文案、全满置灰不可点（polish 一/二.4）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final b = await seed(db, '乙曲');
    final partial = await repo.createCollection('部分');
    final full = await repo.createCollection('全满');
    await repo.addScoresToCollection(partial.id, [a]);
    await repo.addScoresToCollection(full.id, [a, b]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    // 部分合集：可点。
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${partial.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('添加曲谱'), findsOneWidget);
    expect(
        tester
            .widget<InkWell>(find.byKey(const ValueKey('add-to-collection')))
            .onTap,
        isNotNull);
    // 重置后选全满合集：置灰不可点、点了不开弹窗。
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${full.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    final ink = tester.widget<InkWell>(
        find.byKey(const ValueKey('add-to-collection')));
    expect(ink.onTap, isNull, reason: '全满置灰');
    await tester.tap(find.byKey(const ValueKey('add-to-collection')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('新建弹窗：创建并继续不关弹窗、完成保留筛选；创建并加曲接选曲（polish 二.3）',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    await seed(db, '甲曲');
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('col-new')));
    await tester.pumpAndSettle();
    // 创建并继续 ×2：弹窗保持、输入清空、成功提示、左钮变完成。
    await tester.enterText(find.byType(TextField).last, '合集一');
    await tester.tap(find.text('创建并继续'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('已创建「合集一」'), findsOneWidget);
    expect(find.text('完成'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '合集二');
    await tester.tap(find.text('创建并继续'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本次共新建 2 个'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect((await repo.listCollections()).map((c) => c.name),
        containsAll(['合集一', '合集二']));
    // 创建并加曲：关新建弹窗、直接开针对新合集的选曲弹窗。
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('col-new')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '合集三');
    await tester.tap(find.text('创建并加曲'));
    await tester.pumpAndSettle();
    expect(find.text('添加曲谱到「合集三」'), findsOneWidget);
    // 勾 1 首保存 → SnackBar 具体首数（polish 二.4）。
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加进「合集三」'));
    await tester.pumpAndSettle();
    expect(find.text('已添加 1 首曲谱进「合集三」'), findsOneWidget);
  });

  testWidgets('非单一合集筛选：归入/移出主钮显示、移出快捷钮隐藏', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final hot = await repo.createCollection('热手');
    await repo.addScoresToCollection(hot.id, [a]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('add-to-collection')), findsNothing);
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-collections')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-remove-current')), findsNothing);
  });

  testWidgets('多选作用域：筛选外旧选中不进入快捷移出，操作条全选只选可见',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final a = await seed(db, '甲曲');
    final b = await seed(db, '乙曲');
    final hot = await repo.createCollection('热手');
    await repo.addScoresToCollection(hot.id, [a, b]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${hot.id}')));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('甲曲'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    // 筛选到只可见乙曲：甲曲仍勾着但已被筛掉。
    await typeQuery(tester, '乙');
    await tester.pumpAndSettle();
    expect(find.text('乙曲'), findsOneWidget);
    expect(find.text('甲曲'), findsNothing);
    // 快捷「移出」只作用可见选中：此时可见选中有 0 首，不能把甲曲移出合集。
    await tester.tap(find.byKey(const ValueKey('batch-remove-current')));
    await tester.pumpAndSettle();
    expect((await repo.scoreIdsInCollection(hot.id)).toSet(), {a, b},
        reason: '筛选外的甲曲不能被快捷移出');
    // 操作条「全选」只选当前筛选结果，清掉筛选外的旧选中。
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-remove-current')));
    await tester.pumpAndSettle();
    expect(await repo.scoreIdsInCollection(hot.id), [a],
        reason: '只移出可见选中的乙曲，甲曲保留在合集里');
    expect(find.text('当前筛选条件下无匹配曲谱'), findsOneWidget);
  });

  testWidgets('三态批量弹窗：部分在列默认不动、不破坏其他合集，可新建并全部加入',
      (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final s1 = await seed(db, '甲曲');
    final s2 = await seed(db, '乙曲');
    final s3 = await seed(db, '丙曲');
    final all = await repo.createCollection('全部在列');
    final some = await repo.createCollection('部分在列');
    await repo.addScoresToCollection(all.id, [s1, s2]);
    await repo.addScoresToCollection(some.id, [s1, s3]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    // 合集筛选保持"全部"（单一合集筛选下按新规则不显示归入/移出钮），
    // 手动勾选甲、乙两首：all=全部加入、some=部分在列。
    await tester.tap(find.byTooltip('选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('甲曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('乙曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-collections')));
    await tester.pumpAndSettle();

    expect(find.text('全部加入'), findsOneWidget);
    expect(find.text('部分在列（保留各自状态）'), findsOneWidget);
    expect(find.text('未加入'), findsNothing);

    // 循环：—→✓→✕→—
    final someRow = find.byKey(ValueKey('batch-col-${some.id}'));
    await tester.tap(someRow);
    await tester.pumpAndSettle();
    expect(find.text('部分在列（保留各自状态）'), findsNothing);
    expect(find.text('全部加入'), findsNWidgets(2));
    await tester.tap(someRow);
    await tester.pumpAndSettle();
    expect(find.text('从该合集移出'), findsOneWidget);
    await tester.tap(someRow);
    await tester.pumpAndSettle();
    expect(find.text('部分在列（保留各自状态）'), findsOneWidget);

    // 新建合集并设为全部加入
    await tester.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '新合集');
    await tester.tap(find.text('新建并加入'));
    await tester.pumpAndSettle();
    expect(find.text('新合集'), findsOneWidget);
    expect(find.text('全部加入'), findsNWidgets(2));

    // 取消「全部在列」（✓→✕）：甲乙都移出该合集；「部分在列」保持不动
    await tester.tap(find.byKey(ValueKey('batch-col-${all.id}')));
    await tester.pumpAndSettle();
    expect(find.text('从该合集移出'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('曲谱库'), findsOneWidget);
    expect(find.textContaining('已更新 2 首曲谱的合集归属'), findsOneWidget);
    expect(await repo.scoreIdsInCollection(all.id), isEmpty);
    expect((await repo.scoreIdsInCollection(some.id)).toSet(), {s1, s3});
    final created = (await repo.listCollections())
        .firstWhere((c) => c.name == '新合集');
    expect((await repo.scoreIdsInCollection(created.id)).toSet(), {s1, s2});
  });

  testWidgets('管理合集：删除合集仅删分组，曲谱保留且筛选项剔除', (tester) async {
    final (db, tmp) = makeEnv();
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final s1 = await seed(db, '甲曲');
    final other = await seed(db, '乙曲');
    final hot = await repo.createCollection('热手');
    await repo.addScoresToCollection(hot.id, [s1]);
    await pumpPage(tester, db, tmp);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('filter-collection')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('col-opt-${hot.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('col-manage')));
    await tester.pumpAndSettle();
    expect(find.text('热手'), findsWidgets);
    expect(find.text('1 首'), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('manage-delete-${hot.id}')));
    await tester.pumpAndSettle();
    expect(
        find.text('删除合集『热手』？仅删除合集分组，里面的 1 首曲谱会保留在曲谱库中。'),
        findsOneWidget);
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(find.text('暂无自定义合集'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    expect(await repo.listCollections(), isEmpty);
    final rows = await db.select(db.scores).get();
    expect(rows.map((r) => r.id).toSet(), {s1, other});
    expect(rows.every((r) => r.deletedAt == null), isTrue);
    expect(find.text('合集: 全部'), findsOneWidget);
    expect(find.text('甲曲'), findsOneWidget);
    expect(find.text('乙曲'), findsOneWidget);
  });

  testWidgets('图片排序对话框：点击缩略图弹出预览，可切换上一张/下一张并关闭',
      (tester) async {
    final (_, tmp) = makeEnv();
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
        '2mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    final a = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(png);
    final b = File(p.join(tmp.path, 'b.png'))..writeAsBytesSync(png);
    await tester.pumpWidget(MaterialApp(
      theme: GuitarBarTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDialog<List<File>>(
                context: ctx,
                builder: (_) => ImageOrderDialog(files: [a, b])),
            child: const Text('打开排序'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开排序'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('image-order-thumb-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('image-preview-close')), findsOneWidget);
    expect(find.textContaining('1 / 2'), findsOneWidget);

    await tester.tap(find.byKey(const Key('image-preview-next')));
    await tester.pump();
    expect(find.textContaining('2 / 2'), findsOneWidget);

    await tester.tap(find.byKey(const Key('image-preview-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('image-preview-close')), findsNothing);
    expect(find.text('调整图片顺序'), findsOneWidget);
  });

  testWidgets('图片排序对话框：按住行右侧拖拽柄上下拖调序（与 Windows 同一方案）',
      (tester) async {
    final (_, tmp) = makeEnv();
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
        '2mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    final a = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(png);
    final b = File(p.join(tmp.path, 'b.png'))..writeAsBytesSync(png);
    List<File>? result;
    await tester.pumpWidget(MaterialApp(
      theme: GuitarBarTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () async {
              result = await showDialog<List<File>>(
                  context: ctx,
                  builder: (_) => ImageOrderDialog(files: [a, b]));
            },
            child: const Text('打开排序'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开排序'));
    await tester.pumpAndSettle();
    // 没有上/下移按钮：调序靠行右侧的拖拽柄。
    expect(find.byIcon(Icons.keyboard_arrow_up), findsNothing);
    expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
    expect(find.byIcon(Icons.drag_indicator), findsNWidgets(2));

    // 按住第一行的拖拽柄往下拖一行（分小步移动并逐帧推进）。
    final g = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('image-order-handle-0'))));
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(0, 20));
      await tester.pump();
    }
    await g.up();
    await tester.pumpAndSettle();
    final first = tester.getTopLeft(find.text('a.png')).dy;
    final second = tester.getTopLeft(find.text('b.png')).dy;
    expect(second, lessThan(first), reason: 'b 应排到 a 前面');

    await tester.tap(find.text('以此顺序导入（2 张）'));
    await tester.pumpAndSettle();
    expect(result, [b, a]);
  });

  testWidgets('界面缩放 115% 下拖拽：替身与未拖动的行横向对齐（不错位）',
      (tester) async {
    // iPad 默认 115%：框架的拖拽替身把"指针全局坐标"与"列表项本地坐标"
    // 直接相减，缩放下替身会整体偏出（2026-12-23 真机截图：右移约 120pt）。
    tester.view.physicalSize = const Size(1038, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final (_, tmp) = makeEnv();
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
        '2mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    final files = [
      for (final n in ['a', 'b', 'c'])
        File(p.join(tmp.path, '$n.png'))..writeAsBytesSync(png)
    ];
    await tester.pumpWidget(MaterialApp(
      theme: GuitarBarTheme.light(),
      builder: (context, child) => applyUiScale(context, child, 1.15),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDialog<void>(
                context: ctx, builder: (_) => ImageOrderDialog(files: files)),
            child: const Text('打开排序'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开排序'));
    await tester.pumpAndSettle();

    final g = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('image-order-handle-0'))));
    for (var i = 0; i < 3; i++) {
      await g.moveBy(const Offset(0, 20));
      await tester.pump();
    }
    // 被拖的那一行（替身）与未拖动的行横向对齐。
    final dragged =
        tester.getRect(find.byKey(const ValueKey('image-order-thumb-0')).last);
    final other = tester.getRect(find.byKey(const ValueKey('image-order-thumb-2')));
    expect(dragged.left, closeTo(other.left, 1.0));
    await g.up();
    await tester.pumpAndSettle();
  });

  test('批量导入失败原因翻译成人话', () {
    expect(friendlyImportError('PdfException: Password required'), contains('加密'));
    expect(friendlyImportError('Bad state: PDF 第 3 页渲染失败'),
        'PDF 第 3 页渲染失败');
    expect(
        friendlyImportError('FileSystemException: Cannot open file, path = x '
            '(OS Error: The system cannot find the file specified., errno = 2)'),
        contains('无法读取'));
    expect(friendlyImportError('OSError: No space left on device, errno = 28'),
        contains('磁盘空间不足'));
    expect(friendlyImportError('boom'), 'boom');
  });
}
