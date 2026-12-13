import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/scores/scores_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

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
  Future<void> pumpPage(WidgetTester tester, AppDatabase db, Directory tmp) =>
      tester.pumpWidget(MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: db),
          // 页面按当前调弦预设匹配曲谱的调弦（副标题、筛选项）。
          ChangeNotifierProvider<TuningState>.value(value: TuningState(db)),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoresPage(
                repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)))),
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
    expect(find.text('还没有曲谱，点右上角导入图片或 PDF'), findsOneWidget);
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
    expect(find.text('调弦: Standard'), findsOneWidget);
    expect(find.text('标准调弦曲'), findsOneWidget);
    expect(find.text('PDF 谱'), findsNothing);

    await tester.tap(find.text('调弦: Standard'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('未设置调弦 (PDF/图片)'));
    await tester.pumpAndSettle();
    expect(find.text('PDF 谱'), findsOneWidget);
    expect(find.text('标准调弦曲'), findsNothing);
    expect(find.text('共 1 首'), findsOneWidget);

    // 类型胶囊与调弦胶囊取交集。
    await tester.tap(find.text('类型: 全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GTP').last);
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
    expect(find.text('展开全部 7 种特殊调弦 ▾'), findsOneWidget);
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
}
