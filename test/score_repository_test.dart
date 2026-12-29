import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/ocr_text.dart';
import 'package:guitarbar/core/score/pdf_raster.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:image/image.dart' as imgpkg;
import 'package:path/path.dart' as p;

/// 系统 OCR 的测试替身：固定返回注入的文字（null = 识别失败/无文字）。
/// [onRecognize] 在识别时先跑（模拟"识别进行中用户手改了参数"的竞态）。
class FakeOcr implements OcrBackend {
  FakeOcr({this.available = true, this.text, this.onRecognize});
  final bool available;
  final String? text;
  final Future<void> Function()? onRecognize;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;

  @override
  Future<String?> recognizePng(Uint8List png) async {
    if (onRecognize != null) await onRecognize!();
    return available ? text : null;
  }
}

/// PdfRasterizer 的测试替身：固定返回两页假 PNG。firstPage = 注入的首页
/// 文字（null = 无文字层的扫描件）；failText = firstPageText 抛错（预填
/// 失败不影响导入的守卫路径）。
class FakeRasterizer implements PdfRasterizer {
  const FakeRasterizer({this.firstPage, this.failText = false});
  final String? firstPage;
  final bool failText;

  @override
  final double dpi = 200;

  @override
  Future<List<Uint8List>> renderPages(File pdf) async =>
      [Uint8List.fromList([1]), Uint8List.fromList([2])];

  @override
  Future<String?> firstPageText(File pdf) async {
    if (failText) throw StateError('boom');
    return firstPage;
  }
}

/// PdfRasterizer 替身：记录 renderPages 收到的路径（验证导入改用落盘副本）。
class RecordingRasterizer implements PdfRasterizer {
  String? seenPath;
  @override
  final double dpi = 200;

  @override
  Future<List<Uint8List>> renderPages(File pdf) async {
    seenPath = pdf.path;
    return [Uint8List.fromList([1])];
  }

  @override
  Future<String?> firstPageText(File pdf) async => null;
}

/// PdfRasterizer 的测试替身：renderPages 直接抛错（触发导入失败清理路径）。
class ThrowingRasterizer implements PdfRasterizer {
  @override
  final double dpi = 200;
  @override
  Future<List<Uint8List>> renderPages(File pdf) async => throw StateError('boom');
  @override
  Future<String?> firstPageText(File pdf) async => null;
}

/// 生成合法 1×1 PNG 字节（normalizeImage 需要可解码图片）。
Uint8List tinyPng() {
  final img = imgpkg.Image(width: 1, height: 1);
  return Uint8List.fromList(imgpkg.encodePng(img));
}

void main() {
  late Directory tmp;
  late AppDatabase db;
  late ScoreRepository repo;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('scorerepo');
    db = AppDatabase(NativeDatabase.memory());
    repo = ScoreRepository(db, ScoreFiles(tmp), rasterizer: FakeRasterizer());
  });
  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  test('导入图片：落库 + 原图 + 单页图', () async {
    final img = File('${tmp.path}/a.png')..writeAsBytesSync(tinyPng());
    final row = await repo.importScore(title: '小星星', source: img);
    expect(row.sourceType, 'image');
    expect(row.irJson, isNull);
    expect(repo.files.pagePngs(row.id).length, 1);
    expect(repo.files.sourceFile(row.id, row.sourcePath).existsSync(), isTrue);
  });

  test('导入 PDF：两页页图', () async {
    final pdf = File('${tmp.path}/b.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await repo.importScore(title: '练习曲', source: pdf);
    expect(row.sourceType, 'pdf');
    expect(repo.files.pagePngs(row.id).length, 2);
  });

  test('导入 PDF：首页文字自动预填调弦/变调夹/速度（V1.4 3.3）', () async {
    final pdf = File('${tmp.path}/meta.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: FakeRasterizer(firstPage: 'Tuning: DADGAD / Capo 2 / BPM 96'))
        .importScore(title: '带参数', source: pdf);
    // 预设名命中内置 DADGAD，按音名序列入库（低音弦到高音弦）。
    expect(row.tuning, 'D2,A2,D3,G3,A3,D4');
    expect(row.capo, 2);
    expect(row.bpm, 96);
  });

  test('导入 PDF：扫描件无文字层或识别不出，三项保持为空', () async {
    final pdf = File('${tmp.path}/scan.pdf')..writeAsBytesSync([1, 2, 3]);
    final scan = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer())
        .importScore(title: '扫描件', source: pdf);
    expect(scan.tuning, isNull);
    expect(scan.capo, isNull);
    expect(scan.bpm, isNull);

    final plain = File('${tmp.path}/plain.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: '第一页只有标题，没有参数'))
        .importScore(title: '无参数', source: plain);
    expect(row.tuning, isNull);
    expect(row.capo, isNull);
    expect(row.bpm, isNull);
    expect(repo.files.pagePngs(row.id), hasLength(2));
  });

  test('导入 PDF：读取首页文字抛错不影响导入本身', () async {
    final pdf = File('${tmp.path}/err.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(failText: true))
        .importScore(title: '出错也导入', source: pdf);
    expect(row.sourceType, 'pdf');
    expect(repo.files.pagePngs(row.id), hasLength(2));
    expect(row.tuning, isNull);
    expect(row.capo, isNull);
    expect(row.bpm, isNull);
  });

  test('导入 PDF：用户自定义调弦也参与预设名匹配（内置+自定义拼表）', () async {
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '押尾特殊调弦', notes: 'C#2,G#2,E3,G#3,B3,E4'));
    final pdf = File('${tmp.path}/custom.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: 'Tuning: 押尾特殊调弦'))
        .importScore(title: '自定义调弦', source: pdf);
    expect(row.tuning, 'C#2,G#2,E3,G#3,B3,E4');
  });

  test('导入 PDF：同名异音的自定义调弦不覆盖内置预设（内置优先），暂存不参与识别', () async {
    // 自定义与内置 Drop D 同名、音高不同（同音高会被查重拦下，同名放行）。
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: 'Drop D', notes: 'D2,A2,D3,G3,B3,F#4'));
    // 暂存调弦（"曲名-暂存"）不是正式预设，不应被识别成调弦。
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '夜航-暂存', notes: 'C#2,G#2,E3,G#3,B3,E4'));
    final pdf = File('${tmp.path}/same.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: 'Tuning: Drop D'))
        .importScore(title: '同名', source: pdf);
    expect(row.tuning, 'D2,A2,D3,G3,B3,E4', reason: '内置优先');

    final pdf2 = File('${tmp.path}/staging.pdf')..writeAsBytesSync([1, 2, 3]);
    final row2 = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: 'Tuning: 夜航-暂存'))
        .importScore(title: '暂存不认', source: pdf2);
    expect(row2.tuning, isNull, reason: '暂存不参与预设名识别');
  });

  test('tryPrefillSheetMeta：未设置过的 PDF 预填，返回写入与否', () async {
    final pdf = File('${tmp.path}/later.pdf')..writeAsBytesSync([1, 2, 3]);
    // 导入时没有文字层（三项留空），详情页首次打开时兜底识别。
    final plain = ScoreRepository(db, ScoreFiles(tmp), rasterizer: const FakeRasterizer());
    final a = await plain.importScore(title: '未设置', source: pdf);
    expect(a.capo, isNull);
    expect(a.bpm, isNull);
    final rich = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer: const FakeRasterizer(firstPage: 'Capo 4 / Tempo 108'));
    expect(await rich.tryPrefillSheetMeta(a.id), isTrue);
    final after = await repo.getScore(a.id);
    expect(after!.capo, 4);
    expect(after.bpm, 108);
    expect(after.tuning, isNull);
  });

  test('tryPrefillSheetMeta：已设置过调弦/速度的不覆盖，非 PDF 返回 false', () async {
    final rich = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer: const FakeRasterizer(firstPage: 'Tuning: Drop C / Capo 1 / BPM 60'));
    // 已设置过（bpm 非空）：不再识别、不覆盖。
    final bId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '已设置', sourceType: 'pdf', sourcePath: ''));
    await repo.updateCapo(bId, 3);
    await repo.updateBpm(bId, 90);
    expect(await rich.tryPrefillSheetMeta(bId), isFalse);
    final row = await repo.getScore(bId);
    expect(row!.capo, 3);
    expect(row.bpm, 90);
    expect(row.tuning, isNull);

    // 只设了调弦（bpm 为空）同样算"已设置过"。
    final cId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '只设了调弦',
        sourceType: 'pdf',
        sourcePath: '',
        tuning: const Value('D2,A2,D3,G3,A3,D4')));
    expect(await rich.tryPrefillSheetMeta(cId), isFalse);

    // 非 PDF（GTP 的调弦来自解析，不参与兜底）与不存在的 id。
    final gId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'GTP 谱', sourceType: 'gtp', sourcePath: ''));
    expect(await rich.tryPrefillSheetMeta(gId), isFalse);
    expect(await rich.tryPrefillSheetMeta(99999), isFalse);
  });

  test('tryPrefillSheetMeta：已手动设置变调夹的不覆盖，调弦和速度照常预填（缺陷 3）',
      () async {
    final pdf = File('${tmp.path}/capo.pdf')..writeAsBytesSync([1, 2, 3]);
    // 导入时无文字层（三项留空），用户手动设置变调夹，调弦和速度仍为空。
    final plain =
        ScoreRepository(db, ScoreFiles(tmp), rasterizer: const FakeRasterizer());
    final a = await plain.importScore(title: '手动变调夹', source: pdf);
    await repo.updateCapo(a.id, 3);
    final rich = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer:
            const FakeRasterizer(firstPage: 'Tuning: DADGAD / Capo 4 / Tempo 108'));
    expect(await rich.tryPrefillSheetMeta(a.id), isTrue);
    final after = await repo.getScore(a.id);
    expect(after!.capo, 3, reason: '识别到的变调夹不覆盖手动设置');
    expect(after.tuning, 'D2,A2,D3,G3,A3,D4', reason: '调弦照常预填');
    expect(after.bpm, 108, reason: '速度照常预填');
  });

  test('导入 PDF：文字层为空时系统 OCR 兜底识别（转曲 / 扫描件）', () async {
    final pdf = File('${tmp.path}/ocred.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(),
            ocr: FakeOcr(text: 'Tuning （ 6 一 1 ） D A D F# B D Capo 3\n= 76'))
        .importScore(title: '转曲谱', source: pdf);
    expect(row.tuning, 'D2,A2,D3,F#3,B3,D4');
    expect(row.capo, 3);
    expect(row.bpm, 76);
  });

  test('导入图片：系统 OCR 自动识别参数（图片谱与 PDF 一致）', () async {
    final img = File('${tmp.path}/pic.png')..writeAsBytesSync(tinyPng());
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(),
            ocr: FakeOcr(text: 'Standard tuning\nCapo 2'))
        .importScore(title: '图片谱', source: img);
    expect(row.sourceType, 'image');
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4');
    expect(row.capo, 2);
  });

  test('OCR 不可用或认不出：三项保持为空，不误填', () async {
    final pdf = File('${tmp.path}/noocr.pdf')..writeAsBytesSync([1, 2, 3]);
    final noOcr = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(),
            ocr: FakeOcr(available: false))
        .importScore(title: '无 OCR', source: pdf);
    expect(noOcr.tuning, isNull);
    expect(noOcr.capo, isNull);
    expect(noOcr.bpm, isNull);

    final gibberish = File('${tmp.path}/gibberish.png')..writeAsBytesSync(tinyPng());
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(),
            ocr: FakeOcr(text: 'Tuning = （ G D G A D ()a po = 2 ）'))
        .importScore(title: '认不全', source: gibberish);
    expect(row.tuning, isNull);
    expect(row.capo, isNull);
    expect(row.bpm, isNull);
  });

  test('文字层只认出变调夹：OCR 补上调弦与速度（逐字段补缺，走查 D6）', () async {
    final pdf = File('${tmp.path}/partial.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: 'Capo 3'),
            ocr: FakeOcr(text: 'Tuning: Standard\n= 88'))
        .importScore(title: '部分命中', source: pdf);
    expect(row.capo, 3, reason: '文字层命中的');
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4', reason: 'OCR 补缺');
    expect(row.bpm, 88, reason: 'OCR 补缺');
  });

  test('识别期间用户手改的参数不被覆盖（写入前重读，走查 D9）', () async {
    final pdf = File('${tmp.path}/race.pdf')..writeAsBytesSync([1, 2, 3]);
    late ScoreRepository r;
    final ocr = FakeOcr(text: 'Tuning: Drop C / BPM 88', onRecognize: () async {
      // 识别进行中，用户在参数卡里手改了速度和调弦。
      final s = await db.select(db.scores).getSingle();
      await r.updateBpm(s.id, 120);
      await r.updateTuning(s.id, 'E2,A2,D3,G3,B3,E4');
    });
    r = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer: const FakeRasterizer(), ocr: ocr);
    final row = await r.importScore(title: '竞态', source: pdf);
    expect(row.bpm, 120, reason: '手改的速度保留');
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4', reason: '手改的调弦保留');
  });

  test('importImages：图片合成谱也自动 OCR 预填（走查 D7）', () async {
    final img1 = File('${tmp.path}/p1.png')..writeAsBytesSync(tinyPng());
    final img2 = File('${tmp.path}/p2.png')..writeAsBytesSync(tinyPng());
    final row = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(),
            ocr: FakeOcr(text: 'Standard tuning'))
        .importImages(title: '图集', images: [img1, img2]);
    expect(row.sourceType, 'image');
    expect(repo.files.pagePngs(row.id), hasLength(2));
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4');
  });

  test('prefillHint：识别到的列出待核对，未识别提示补充，GTP 不提示', () async {
    final pdf = File('${tmp.path}/hint.pdf')..writeAsBytesSync([1, 2, 3]);
    final rich = await ScoreRepository(db, ScoreFiles(tmp),
            rasterizer: const FakeRasterizer(firstPage: 'Tuning: DADGAD / Capo 2 / BPM 96'))
        .importScore(title: '有参数', source: pdf);
    expect(await repo.prefillHint(rich.id),
        '已自动识别：调弦 DADGAD · Capo 2 · 96 BPM（请核对）');

    // 有 OCR 能力但没认出来 vs 本机没有 OCR 能力：文案区分（走查 Q8）。
    // 文案取决于调用方仓库的 OCR 后端，用对应仓库查。
    final plainPdf = File('${tmp.path}/plain2.pdf')..writeAsBytesSync([1, 2, 3]);
    final plainRepo = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer: const FakeRasterizer(), ocr: FakeOcr());
    final plain = await plainRepo.importScore(title: '无参数', source: plainPdf);
    expect(await plainRepo.prefillHint(plain.id),
        '未识别到调弦 / 速度，可打开曲谱在参数卡里补充');

    final noOcrPdf = File('${tmp.path}/plain3.pdf')..writeAsBytesSync([1, 2, 3]);
    final noOcrRepo = ScoreRepository(db, ScoreFiles(tmp),
        rasterizer: const FakeRasterizer(), ocr: FakeOcr(available: false));
    final noOcr = await noOcrRepo.importScore(title: '无能力', source: noOcrPdf);
    expect(await noOcrRepo.prefillHint(noOcr.id),
        '本机未启用文字识别，调弦 / 速度可在曲谱参数卡里补充');

    final gtpId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'GTP 谱', sourceType: 'gtp', sourcePath: ''));
    expect(await repo.prefillHint(gtpId), isNull);
    expect(await repo.prefillHint(99999), isNull);
  });

  test('listScores 过滤回收站、软删保文件、purge 真删（2026-11-05 语义）',
      () async {
    final a = await repo.importScore(
        title: 'A', source: File('${tmp.path}/a.jpg')..writeAsBytesSync(tinyPng()));
    await repo.importScore(
        title: 'B', source: File('${tmp.path}/b.jpg')..writeAsBytesSync(tinyPng()));
    final list = await repo.listScores();
    expect(list.map((e) => e.title), ['B', 'A']);
    // 软删：主列表消失、回收站出现、文件保留（可恢复）。
    // 2026-11-08 布局：文件目录挪入 data/del/<id>/。
    await repo.deleteScore(a.id);
    expect(await repo.listScores().then((l) => l.map((e) => e.id)),
        isNot(contains(a.id)));
    expect(await repo.listRecycleBin().then((l) => l.map((e) => e.id)),
        contains(a.id));
    expect(repo.files.pagePngs(a.id), isNotEmpty);
    expect(
        Directory(p.join(tmp.path, 'del', '${a.id}')).existsSync(), isTrue);
    expect(Directory(p.join(tmp.path, '${a.id}')).existsSync(), isFalse);
    // 恢复：回主列表，文件挪回主目录。
    await repo.restoreScore(a.id);
    expect(
        Directory(p.join(tmp.path, 'del', '${a.id}')).existsSync(), isFalse);
    expect(Directory(p.join(tmp.path, '${a.id}')).existsSync(), isTrue);
    expect(await repo.listScores().then((l) => l.map((e) => e.id)),
        contains(a.id));
    // 彻底删除：行与文件全清。
    await repo.purgeScore(a.id);
    expect(await repo.listScores().then((l) => l.map((e) => e.id)),
        isNot(contains(a.id)));
    expect(repo.files.pagePngs(a.id), isEmpty);
  });

  test('不支持的扩展名抛 ArgumentError', () async {
    final f = File('${tmp.path}/c.txt')..writeAsBytesSync([1]);
    expect(() => repo.importScore(title: 'x', source: f), throwsArgumentError);
  });

  test('importFiles 批量：返回成功数、开始+结束各回调一次、失败不中断', () async {
    // dsh 复测 P1/P3 守卫：开始前也要回调（大 PDF 不冻结进度）、回调
    // 自身异常不进失败计数、失败文件不中断批次、返回值=成功数。
    final ok1 = File('${tmp.path}/f1.png')..writeAsBytesSync(tinyPng());
    final bad = File('${tmp.path}/f2.txt')..writeAsBytesSync([1]);
    final ok2 = File('${tmp.path}/f3.png')..writeAsBytesSync(tinyPng());
    final calls = <(int, int, String, String?)>[];
    final ok = await repo.importFiles([ok1, bad, ok2],
        onProgress: (done, total, name, error) =>
            calls.add((done, total, name, error)));
    expect(ok, 2);
    expect(await repo.listScores(), hasLength(2));
    // 每文件 2 次回调（开始前 + 结束后），共 6 次；顺序与输入一致。
    expect(calls.map((c) => c.$3), ['f1', 'f1', 'f2', 'f2', 'f3', 'f3']);
    // 开始回调 error 恒 null；结束回调仅失败文件带错误。
    expect(calls[0].$4, isNull); // f1 开始
    expect(calls[1].$4, isNull); // f1 结束成功
    expect(calls[2].$4, isNull); // f2 开始
    expect(calls[3].$4, isNotNull); // f2 结束失败
    expect(calls[4].$4, isNull); // f3 开始（失败未中断）
    expect(calls[5].$4, isNull); // f3 结束成功
  });

  test('导入失败：行与文件双清理', () async {
    final failing =
        ScoreRepository(db, ScoreFiles(tmp), rasterizer: ThrowingRasterizer());
    final pdf = File('${tmp.path}/boom.pdf')..writeAsBytesSync([1, 2, 3]);
    await expectLater(
        failing.importScore(title: '坏', source: pdf), throwsStateError);
    // 行已删：库里查无此曲谱。
    expect(await failing.listScores(), isEmpty);
    // 文件已清：base 下无任何曲谱目录（boom.pdf 是用户源文件，不属于清理范围）。
    expect(tmp.listSync().whereType<Directory>(), isEmpty);
  });

  test('导入图片文件夹：多图合成多页、sourcePath 为空标记', () async {
    final d = Directory('${tmp.path}/曲谱文件夹')..createSync();
    File('${d.path}/p2.jpg').writeAsBytesSync(tinyPng());
    File('${d.path}/p1.jpg').writeAsBytesSync(tinyPng());
    final row = await repo.importImages(
        title: 'Like a star',
        images: [File('${d.path}/p1.jpg'), File('${d.path}/p2.jpg')]);
    expect(row.sourceType, 'image');
    expect(row.sourcePath, '');
    expect(repo.files.pagePngs(row.id).length, 2);
    // 混入非图片扩展名：实现按扩展名校验拒绝。
    expect(
        () => repo.importImages(
            title: 'x',
            images: [File('${d.path}/notes.txt')..writeAsBytesSync([1])]),
        throwsArgumentError);
  });

  test('importImages 页序 = images 参数序（2026-11-06 批量合并排序依赖）',
      () async {
    // 不同尺寸区分页：2×2 / 3×3 / 4×4。调用方（排序对话框）按用户
    // 调整后的顺序传 images，页图序必须严格一致。
    Uint8List sizedPng(int n) {
      final image = imgpkg.Image(width: n, height: n);
      return Uint8List.fromList(imgpkg.encodePng(image));
    }

    final c = File('${tmp.path}/c.png')..writeAsBytesSync(sizedPng(4));
    final a = File('${tmp.path}/a.png')..writeAsBytesSync(sizedPng(2));
    final b = File('${tmp.path}/b.png')..writeAsBytesSync(sizedPng(3));
    final row = await repo.importImages(
        title: '排序合成', images: [c, a, b]); // 用户调整后的顺序
    final pages = repo.files.pagePngs(row.id);
    expect(pages, hasLength(3));
    int dimOf(File f) =>
        imgpkg.decodePng(f.readAsBytesSync())!.width;
    expect(dimOf(pages[0]), 4); // c
    expect(dimOf(pages[1]), 2); // a
    expect(dimOf(pages[2]), 3); // b
  });

  test('导入图片失败：行与文件双清理', () async {
    // 合法扩展名 + 坏字节：normalizeImage 抛 FormatException 触发清理路径。
    final good = File('${tmp.path}/good.jpg')..writeAsBytesSync(tinyPng());
    final bad = File('${tmp.path}/bad.jpg')..writeAsBytesSync([1, 2, 3]);
    await expectLater(
        repo.importImages(title: '坏', images: [good, bad]),
        throwsFormatException);
    // 行已删：库里查无此曲谱。
    expect(await repo.listScores(), isEmpty);
    // 文件已清：base 下无任何曲谱目录。
    expect(tmp.listSync().whereType<Directory>(), isEmpty);
  });

  test('导入坏 gpx：FormatException 触发行与文件双清理', () async {
    // 非法字节存成 .gpx：parseGpxBytes 抛 FormatException 触发既有 catch
    // 双清理（坏 gpx 也走 saveSourceImage 归档，目录须一并清掉）。
    final f = File('${tmp.path}/bad.gpx')..writeAsBytesSync([1, 2, 3, 4]);
    await expectLater(
        repo.importScore(title: '坏', source: f), throwsFormatException);
    // 行已删：库里查无此曲谱。
    expect(await repo.listScores(), isEmpty);
    // 文件已清：base 下无任何曲谱目录。
    expect(tmp.listSync().whereType<Directory>(), isEmpty);
  });

  test('导入真实 gpx：解析入库已识谱 + 原文件归档', () async {
    // 好路径用真实文件守卫（与 gtp_parser_test 同款 skip 模式）：
    // 合成最小 gpx fixture 太重，确定性解析已由 gtp_parser_test 覆盖。
    final src = File(r'D:\Guitar\月下之恋.gpx');
    if (!src.existsSync()) {
      markTestSkipped('真实 gpx 文件不存在');
      return;
    }
    final row = await repo.importScore(title: '月下の恋', source: src);
    expect(row.sourceType, 'gtp');
    // 解析即入库：irJson 非空且含 62 小节（与 gtp_parser_test 对账一致）。
    expect(row.irJson, isNotNull);
    final ir = jsonDecode(row.irJson!) as Map<String, dynamic>;
    expect(((ir['tracks'] as List).first as Map<String, dynamic>)['measures'],
        hasLength(62));
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4');
    // 无页图：GTP 行不生成 page-*.png。
    expect(repo.files.pagePngs(row.id), isEmpty);
    // 原文件归档：scores/<id>/source.gpx 落盘。
    final archived = repo.files.sourceFile(row.id, row.sourcePath);
    expect(archived.existsSync(), isTrue);
    expect(row.sourcePath, endsWith('source.gpx'));
  });

  test('同名导入自动改名：递增从 (1) 起（名 → 名 (1) → 名 (2)）', () async {
    final f1 = File('${tmp.path}/a.png')..writeAsBytesSync(tinyPng());
    // 两份同名源文件（不同路径同文件名）。
    final sub = Directory('${tmp.path}/sub')..createSync();
    final f2 = File('${sub.path}/a.png')..writeAsBytesSync(tinyPng());
    final f3 = File('${sub.path}/b.png')..writeAsBytesSync(tinyPng());
    final r1 = await repo.importScore(title: '名', source: f1);
    final r2 = await repo.importScore(title: '名', source: f2);
    final r3 = await repo.importScore(title: '名', source: f3);
    expect(r1.title, '名');
    expect(r2.title, '名 (1)');
    expect(r3.title, '名 (2)');
    // 删掉 (1) 后再导入 → 补空位拿回 (1)。
    final rows = await repo.listScores();
    await repo.deleteScore(rows.firstWhere((r) => r.title == '名 (1)').id);
    final f4 = File('${sub.path}/c.png')..writeAsBytesSync(tinyPng());
    final r4 = await repo.importScore(title: '名', source: f4);
    expect(r4.title, '名 (1)');
  });

  // —— 页序重排（合并/PDF 导入后的补救排序）——

  Future<int> seedPages(List<int> bytes) async {
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '多页谱', sourceType: 'image', sourcePath: ''));
    final dir = Directory(p.join(tmp.path, '$id'))..createSync(recursive: true);
    for (var i = 0; i < bytes.length; i++) {
      File(p.join(dir.path,
              'page-${(i + 1).toString().padLeft(3, '0')}.png'))
          .writeAsBytesSync([bytes[i]]);
    }
    return id;
  }

  test('reorderPages：3 页按新顺序重写，文件名编号保持连续', () async {
    final id = await seedPages([1, 2, 3]);
    await repo.reorderPages(id, [2, 0, 1]);
    final pages = repo.files.pagePngs(id);
    expect(pages.map((f) => p.basename(f.path)),
        ['page-001.png', 'page-002.png', 'page-003.png']);
    expect(pages.map((f) => f.readAsBytesSync().single), [3, 1, 2]);
    // 同一目录下没有残留的临时文件。
    expect(Directory(p.join(tmp.path, '$id')).listSync().length, 3);
  });

  test('reorderPages：单页 / 空页不报错', () async {
    final single = await seedPages([7]);
    await repo.reorderPages(single, [0]);
    expect(repo.files.pagePngs(single).single.readAsBytesSync(), [7]);
    // 无页图的曲谱（如刚建行 / GTP 无页图）直接返回。
    final empty = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '空谱', sourceType: 'gtp', sourcePath: ''));
    await repo.reorderPages(empty, []);
    expect(repo.files.pagePngs(empty), isEmpty);
  });

  test('reorderPages：非法页序抛错且原页图完整、不留临时文件', () async {
    final id = await seedPages([1, 2, 3]);
    await expectLater(repo.reorderPages(id, [0, 0, 1]), throwsArgumentError);
    await expectLater(repo.reorderPages(id, [0, 1]), throwsArgumentError);
    await expectLater(repo.reorderPages(id, [0, 1, 3]), throwsArgumentError);
    final pages = repo.files.pagePngs(id);
    expect(pages.map((f) => f.readAsBytesSync().single), [1, 2, 3]);
    expect(Directory(p.join(tmp.path, '$id')).listSync().length, 3);
  });

  test('导入 PDF/图片使用已落盘的副本，而非选择器原始路径', () async {
    final raster = RecordingRasterizer();
    final r = ScoreRepository(db, ScoreFiles(tmp), rasterizer: raster);
    final pdf = File('${tmp.path}/orig.pdf')..writeAsBytesSync([1, 2, 3]);
    final row = await r.importScore(title: '副本', source: pdf);
    expect(raster.seenPath, isNotNull);
    expect(raster.seenPath, isNot(pdf.path));
    expect(p.basename(raster.seenPath!), 'source.pdf');
    expect(p.isWithin(tmp.path, raster.seenPath!), isTrue);
    expect(repo.files.pagePngs(row.id).length, 1);
  });
}
