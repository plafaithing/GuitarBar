import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../data/database.dart';
import '../music/builtin_tunings.dart';
import '../music/note.dart';
import '../music/tuning.dart' show stagingTuningSuffix;
import 'gp34_parser.dart';
import 'practice_state.dart';
import 'score_ir.dart';
import 'gp5_parser.dart';
import 'gtp12_parser.dart';
import 'gtp_parser.dart';
import 'image_normalize.dart';
import 'ocr_text.dart';
import 'pdf_meta_parser.dart';
import 'pdf_raster.dart';
import 'score_files.dart';

/// 导入被拒（RC01）：目标音轨已确认不是六弦吉他，或调弦数据损坏。
/// toString 只给中文原因——单文件提示与批量清单直接显示它。
class ScoreRejectedException implements Exception {
  const ScoreRejectedException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 解析结果能否按六弦吉他入库（RC01）；返回拒绝原因（null = 可入库）：
/// - 目标音轨声明的弦数不是 6 → 已确认非六弦，报实际弦数；
/// - 声明 6 弦但有效音高不足 6 个（部分损坏）→ 解析失败，不说成别的乐器；
/// - 没声明弦数 / 调弦整体缺失 → 未识别到调弦，不拒绝。
String? _rejectReason(ScoreIr ir) {
  final declared = ir.stringCount;
  if (declared == null || declared <= 0) return null;
  if (declared != 6) {
    return '检测到 $declared 弦曲谱，目前仅支持六弦吉他，未导入';
  }
  if (ir.tuning.isNotEmpty && ir.tuning.length != 6) {
    return '调弦数据损坏：声明 6 弦但只有 ${ir.tuning.length} 根有有效音高，解析失败，未导入';
  }
  return null;
}

/// 曲谱库门面：DB 行 + 文件层的组合操作。UI 只经此访问曲谱。
class ScoreRepository {
  ScoreRepository(this._db, this.files,
      {PdfRasterizer? rasterizer, OcrBackend? ocr})
      : rasterizer = rasterizer ?? const PdfRasterizer(),
        ocr = ocr ?? createOcrBackend();

  final AppDatabase _db;
  final ScoreFiles files;
  final PdfRasterizer rasterizer;

  /// 页面文字识别后端（分平台：Windows 系统 OCR；其他平台暂不可用，
  /// 见 lib/core/score/ocr_text.dart）。测试注入假实现。
  final OcrBackend ocr;

  /// 测试注入用：非空时 [createDefault] 改用它（产品路由"返回曲谱"重新
  /// 创建的详情页靠它读到同一份测试库和曲谱文件）。产品代码不设置它。
  static Future<ScoreRepository> Function(AppDatabase db)?
      defaultFactoryForTest;

  /// 默认路径工厂：曲谱根 = `<数据根>/scores`（2026-11-03 迁移，与
  /// SQLite 共用 resolveDataRoot 的候选链与兜底——Defender 对无签名
  /// exe 封锁 C:\Users 全域写，exe 旁 data 目录兜底）。历史
  /// AppData\...\scores 存在则一次性迁入（保曲谱文件）。
  static Future<ScoreRepository> createDefault(AppDatabase db) async {
    // 测试注入用（测试环境没有 path_provider）：非空时替代默认路径。
    final forTest = defaultFactoryForTest;
    if (forTest != null) return forTest(db);
    final root = await resolveDataRoot();
    final scoresRoot = Directory(p.join(root.path, 'scores'));
    // 一次性迁移历史曲谱文件（AppData → 数据根）。**跨盘迁移用复制**
    ///（C:→D: 的 renameSync 会抛跨卷异常）。
    final legacyDir = await getApplicationSupportDirectory();
    final legacyRoot = Directory(p.join(legacyDir.path, 'scores'));
    try {
      if (legacyRoot.existsSync()) {
        for (final e in legacyRoot.listSync()) {
          if (e is! Directory) continue;
          final name = p.basename(e.path);
          final dest = Directory(p.join(scoresRoot.path, name));
          if (dest.existsSync()) continue; // 已迁过
          for (final f in e.listSync(recursive: true)) {
            if (f is! File) continue;
            final rel = p.relative(f.path, from: e.path);
            final df = File(p.join(dest.path, rel));
            df.parent.createSync(recursive: true);
            f.copySync(df.path);
          }
        }
      }
    } catch (_) {} // 迁移失败（源不可读）：新库照常工作
    return ScoreRepository(db, ScoreFiles(scoresRoot));
  }

  /// 支持的曲谱图片扩展名（小写、无点）：repository 校验与 UI 文件夹过滤共用。
  static const imageExts = ['png', 'jpg', 'jpeg', 'webp'];

  // createdAt 默认值是秒级 CURRENT_TIMESTAMP，同秒导入需按 id 倒序稳定裁决。
  // 回收站（deletedAt 软删）条目不出现在主列表。
  Future<List<Score>> listScores() =>
      (_db.select(_db.scores)
            ..where((s) => s.deletedAt.isNull())
            ..orderBy([
              (s) => OrderingTerm.desc(s.createdAt),
              (s) => OrderingTerm.desc(s.id),
            ]))
          .get();

  /// 单行读取（详情页用）。
  Future<Score?> getScore(int id) =>
      (_db.select(_db.scores)..where((s) => s.id.equals(id)))
          .getSingleOrNull();

  /// 唯一化标题（2026-11-05 用户需求：同名文件重复导入不覆盖，自动
  /// 改名——Windows 新建同名文件夹同款）：`名` 已存在 → `名 (2)`、
  /// `名 (3)`… 找第一个空位。**同类型内查重**（2026-11-12 用户反馈：
  /// 不同类型的同名文件不应连加——`a.gpx` 与 `a.pdf` 共存各保留原名，
  /// 与 scores_page 重命名同款语义）；回收站条目不占名
  ///（Windows 回收站独立于命名空间）。
  Future<String> _uniqueTitle(String base, String type) async {
    final existing = (await (_db.select(_db.scores)
              ..where((s) => s.deletedAt.isNull() & s.sourceType.equals(type)))
            .get())
        .map((s) => s.title)
        .toSet();
    if (!existing.contains(base)) return base;
    // 递增从 (1) 起（2026-11-07 用户统一口径：名 → 名 (1) → 名 (2)）。
    var i = 1;
    while (existing.contains('$base ($i)')) {
      i++;
    }
    return '$base ($i)';
  }

  /// GP 二进制魔数判定：读头 31 字节（1 长度 + 30 定长版本串）。
  /// 返回 'gtp12' / 'gp34' / 'gp5' / 'gpx'；null = 版本串不认识（坏文件）。
  String? _gpBinaryFlavor(List<int> bytes) {
    if (bytes.length < 31) return null;
    final head4 = latin1.decode(bytes.sublist(0, 4));
    if (head4 == 'BCFZ' || head4.startsWith('PK')) return 'gpx';
    final size = bytes[0];
    final raw = latin1.decode(bytes.sublist(1, 31));
    final version = (size < 1 ? '' : raw.substring(0, size < 30 ? size : 30)).trim();
    if (version.contains('GUITARE') ||
        version.contains('GUITAR PRO v1') ||
        version.contains('v2.20') ||
        version.contains('v2.21')) {
      return 'gtp12';
    }
    if (version.contains('v3.') ||
        version.contains('v4.') ||
        version.contains('L4.')) {
      return 'gp34';
    }
    if (version.contains('v5.')) return 'gp5';
    return null;
  }

  /// 导入：插行拿 id → 原图落盘 → 生成页图（PDF 逐页转 PNG / 图片规范化单页）。
  Future<Score> importScore({required String title, required File source}) async {
    final ext = p.extension(source.path).replaceFirst('.', '').toLowerCase();
    final isPdf = ext == 'pdf';
    // GTP 系：gpx（GP6/7 容器）、gp5（GP5 二进制）、gp3/gp4（GP3/GP4
    // 二进制）、gtp（GP1/GP2 老格式，444 份曲库实测）。
    final isGtp =
        ext == 'gpx' || ext == 'gp5' || ext == 'gp3' || ext == 'gp4' ||
            ext == 'gtp';
    if (!isPdf && !isGtp && !imageExts.contains(ext)) {
      throw ArgumentError('不支持的曲谱文件类型: .$ext');
    }
    final type = isPdf ? 'pdf' : isGtp ? 'gtp' : 'image';
    final uniqueTitle = await _uniqueTitle(title, type);
    final id = await _db.into(_db.scores).insert(ScoresCompanion.insert(
        title: uniqueTitle,
        sourceType: type,
        sourcePath: ''));
    try {
      final saved = await files.saveSourceImage(id, source, ext);
      final rel = 'scores/$id/${p.basename(saved.path)}';
      if (isGtp) {
        // GTP 精确导入（设计 §13.3）：解析即入库，confidence 全 null
        // （确定性数据无 AI 置信度）；无页图（谱面就是数据本身）。
        final bytes = await saved.readAsBytes();
        // 魔数路由（158 曲库实测 46 个 gp3/gp4 扩展名 + 73 个 .gtp 扩展
        // 名是错标的）：版本串判 GP1/2、GP3/4、GP5（错标自愈——.gtp 实为
        // GP3/4 走 gp34 通道）；BCFZ/zip 头判 gpx 容器。
        final ir = switch (_gpBinaryFlavor(bytes)) {
          'gtp12' => parseGtp12Bytes(bytes),
          'gp34' => parseGp34Bytes(bytes),
          'gp5' => parseGp5Bytes(bytes),
          'gpx' => parseGpxBytes(bytes, sourceName: p.basename(source.path)),
          _ => throw const FormatException(
              '不支持的 Guitar Pro 版本串（文件头无法识别）'),
        };
        // 统一校验目标音轨的弦数（RC01）：不通过就抛，走下面的失败清理。
        final reason = _rejectReason(ir);
        if (reason != null) throw ScoreRejectedException(reason);
        await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
            ScoresCompanion(
                irJson: Value(jsonEncode(ir.toJson())),
                tuning: Value(ir.tuning.join(',')),
                sourcePath: Value(rel)));
        return await (_db.select(_db.scores)..where((s) => s.id.equals(id)))
            .getSingle();
      }
      await (_db.update(_db.scores)..where((s) => s.id.equals(id)))
          .write(ScoresCompanion(sourcePath: Value(rel)));
      if (isPdf) {
        // 已落盘的副本：iOS 选择器给的是临时目录路径，耗时久可能被系统清理。
        await files.savePagePngs(id, await rasterizer.renderPages(saved));
        // PDF 首页文字离线预填（V1.4 规格 3.3 第 2 条）：先读文字层，
        // 文字层为空 / 认不出（转曲、扫描件）再用系统 OCR 兜底。
        // 识别不到、读取失败都静默留空，不影响导入本身。
        await _prefillSheetMeta(id, pdfSource: saved);
      } else {
        await files.savePagePngs(
            id, [await normalizeImage(await saved.readAsBytes())]);
        // 图片谱同样自动预填（2026-12-15 用户定：图片谱与 PDF 一致，
        // 只走 OCR；识别不到不填）。
        await _prefillSheetMeta(id);
      }
      return await (_db.select(_db.scores)..where((s) => s.id.equals(id)))
          .getSingle();
    } catch (_) {
      // 导入失败不留半成品：行与文件都要清，防孤儿文件累积。
      await (_db.delete(_db.scores)..where((s) => s.id.equals(id))).go();
      await files.delete(id);
      rethrow;
    }
  }

  /// 解析 PDF 首页文字用的已知调弦表（预设名 → 音名序列，低音弦到高音
  /// 弦）：内置 + 用户自定义（TuningPresets 表）。音名统一走 Note.name
  ///（升号写法）——与 findPreset 的匹配口径一致，预填后曲谱库才能直接
  /// 显示预设名。单个脏行跳过，不打断（TuningState.load 同款容错）。
  ///
  /// 同名冲突时**内置优先**（与 findPreset 一致；2026-12-28 评审：此前
  /// 自定义同名会覆盖内置值）；暂存（`-暂存`）不参与——它是调音器的临时
  /// 调弦，不代表正式预设名。
  Future<Map<String, String>> _knownTunings() async {
    final rows = await _db.select(_db.tuningPresets).get();
    final map = <String, String>{
      for (final t in builtinTunings)
        t.name: t.strings.map((n) => n.name).join(','),
    };
    for (final r in rows) {
      if (r.name.endsWith(stagingTuningSuffix)) continue;
      try {
        final names = r.notes.split(',').map(Note.parse).map((n) => n.name).toList();
        if (names.length == 6) map.putIfAbsent(r.name, () => names.join(','));
      } on ArgumentError {
        // 非法音名行：跳过。
      } on FormatException {
        // 八度数字超出整数范围：同样按脏行跳过。
      }
    }
    return map;
  }

  /// 识别 [id] 曲谱首页的调弦 / 变调夹 / 速度并写回那一行（没识别到的项
  /// 不动）。两条通道依次尝试（2026-12-15 用户定）：
  /// 1. PDF 文字层（[pdfSource] 非空时）：电子排版 PDF 直接读文字；
  /// 2. 系统 OCR：文字层缺项（为空 / 只认到一部分）或图片谱时，把首页
  ///    页图放大后交给平台 OCR（Windows 系统 OCR；其他平台暂不可用），
  ///    **逐字段补缺**（2026-12-15 走查 D6：文字层只命中一个预设名时
  ///    不能再整体跳过 OCR，否则缺失项永远补不上）。
  /// 写入前重读该行、只写仍为空的字段（走查 D9：OCR 要跑几秒，期间
  /// 用户可能在参数卡里手改，不能被识别结果覆盖）。任何失败返回 false，
  /// 不抛错。
  Future<bool> _prefillSheetMeta(int id, {File? pdfSource}) async {
    try {
      final known = await _knownTunings();
      PdfMeta? meta;
      if (pdfSource != null) {
        final text = await rasterizer.firstPageText(pdfSource);
        if (text != null) meta = parsePdfMeta(text, knownTunings: known);
      }
      if (meta == null ||
          meta.tuning == null ||
          meta.capo == null ||
          meta.bpm == null) {
        // 能力不可用就直接跳过 OCR——不读页图、不起识别（也避免纯 Dart
        // 测试环境里异步文件 IO 与清理竞争）。
        if (await ocr.isAvailable()) {
          final page = await _firstPagePng(id);
          if (page != null) {
            final ocrText = await recognizePageText(ocr, page);
            if (ocrText != null) {
              final ocrMeta = parsePdfMeta(ocrText, knownTunings: known);
              if (ocrMeta != null) {
                meta = PdfMeta(
                  tuning: meta?.tuning ?? ocrMeta.tuning,
                  capo: meta?.capo ?? ocrMeta.capo,
                  bpm: meta?.bpm ?? ocrMeta.bpm,
                );
              }
            }
          }
        }
      }
      if (meta == null) return false;
      // 重读：只补仍为空的字段（不覆盖用户在识别期间的手动设置）。
      final row = await getScore(id);
      if (row == null) return false;
      final tuning = (row.tuning == null || row.tuning!.isEmpty)
          ? meta.tuning
          : null;
      final capo = row.capo == null ? meta.capo : null;
      final bpm = row.bpm == null ? meta.bpm : null;
      if (tuning == null && capo == null && bpm == null) return false;
      await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
          ScoresCompanion(
              tuning: tuning == null ? const Value.absent() : Value(tuning),
              capo: capo == null ? const Value.absent() : Value(capo),
              bpm: bpm == null ? const Value.absent() : Value(bpm)));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 首页页图字节（页图不存在 / 读取失败返回 null）。异步读：页图有
  /// 几 MB，同步读会在界面线程上卡一下（2026-12-15 走查 D12）。
  Future<Uint8List?> _firstPagePng(int id) async {
    final pages = files.pagePngs(id);
    if (pages.isEmpty) return null;
    try {
      return await pages.first.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 曲谱当前的自动识别结果提示（导入后给用户看的核对文案）：
  /// - 识别到至少一项 → "已自动识别：调弦 X · Capo N · 120 BPM（请核对）"；
  /// - PDF / 图片谱一项都没识别到 → 未识别到（区分"本机没有 OCR 能力"
  ///   与"识别了但没认出来"，2026-12-15 走查 Q8）；
  /// - GTP 谱（无需识别）返回 null；曲谱不存在/读失败也返回 null。
  Future<String?> prefillHint(int id) async {
    try {
      final s = await getScore(id);
      if (s == null) return null;
      if (s.sourceType != 'pdf' && s.sourceType != 'image') return null;
      final parts = <String>[];
      final tuning = s.tuning;
      if (tuning != null && tuning.isNotEmpty) {
        var label = tuning.split(',').join('-');
        final known = await _knownTunings();
        for (final e in known.entries) {
          if (e.value == tuning) {
            label = e.key;
            break;
          }
        }
        parts.add('调弦 $label');
      }
      if (s.capo != null && s.capo! > 0) parts.add('Capo ${s.capo}');
      if (s.bpm != null) parts.add('${s.bpm} BPM');
      if (parts.isEmpty) {
        final available = await ocr.isAvailable();
        return available
            ? '未识别到调弦 / 速度，可打开曲谱在参数卡里补充'
            : '本机未启用文字识别，调弦 / 速度可在曲谱参数卡里补充';
      }
      return '已自动识别：${parts.join(' · ')}（请核对）';
    } catch (_) {
      return null;
    }
  }

  /// 对尚未设置调弦和速度的 PDF / 图片曲谱尝试一次首页识别与预填
  /// （V1.4 规格 3.3 第 2 条：详情页打开"首次打开且无调弦记录"的谱时
  /// 兜底调用；2026-12-15 扩展到图片谱——图片谱导入识别失败后也要有
  /// 补漏入口，与 PDF 对等，见走查 D8）。返回是否写入了至少一项；
  /// 曲谱不存在 / 非 PDF 与图片 / 已设置过（tuning 或 bpm 任一非空，
  /// 不覆盖既有设置）/ 源文件缺失 / 识别失败都返回 false，不抛错。
  Future<bool> tryPrefillSheetMeta(int id) async {
    final row = await (_db.select(_db.scores)..where((s) => s.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return false;
    if (row.sourceType != 'pdf' && row.sourceType != 'image') return false;
    if ((row.tuning != null && row.tuning!.isNotEmpty) || row.bpm != null) {
      return false;
    }
    File? source;
    if (row.sourceType == 'pdf') {
      source = files.sourceFile(id, row.sourcePath);
      if (!source.existsSync()) return false;
    }
    return _prefillSheetMeta(id, pdfSource: source);
  }

  /// 解析器版本升级后的重解析（2026-11-25）：GTP 系谱 ir.version 落后
  /// irParserVersion 时打开曲谱自动调用——复用导入的魔数路由，源文件
  /// 按 id 从 scores/`<id>`/ 取，解析结果回写 ir_json/tuning。非 GTP
  /// （pdf/image 无确定性 IR）或源文件缺失返回 null。
  Future<ScoreIr?> reparseGtp(int id) async {
    final row = await (_db.select(_db.scores)..where((s) => s.id.equals(id)))
        .getSingleOrNull();
    if (row == null || row.sourceType != 'gtp') return null;
    final source = files.sourceFile(id, row.sourcePath);
    if (!source.existsSync()) return null;
    final bytes = await source.readAsBytes();
    final ScoreIr? ir;
    try {
      ir = switch (_gpBinaryFlavor(bytes)) {
        'gtp12' => parseGtp12Bytes(bytes),
        'gp34' => parseGp34Bytes(bytes),
        'gp5' => parseGp5Bytes(bytes),
        // sourceName 用 DB 标题而非存储副本名（2026-11-26 地雷排除）：
        // 副本统一叫 source.gpx，不含原始文件名——已知源数据特例修正
        // （如 Like A Star m2 低音 beat 对齐）触发条件靠源文件名匹配，
        // 传副本名会让重解析静默丢掉特例修正（回退错误 beat）。
        'gpx' => parseGpxBytes(bytes, sourceName: row.title),
        _ => null,
      };
    } catch (_) {
      return null; // 源文件异常：保留旧缓存（重解析失败不比旧数据差）
    }
    if (ir == null) return null;
    if (_rejectReason(ir) != null) return null; // 不支持的结果不覆盖旧数据
    await updateIrJson(id, jsonEncode(ir.toJson()));
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(tuning: Value(ir.tuning.join(','))));
    return ir;
  }

  /// 批量导入（2026-11-03 走查三件套）：多文件逐个 importScore（每文件
  /// 独立曲谱条目，标题取文件名去扩展名），返回成功条数。onProgress 参数
  /// =（已完成数, 总数, 当前文件名, 失败信息?）——**开始处理每个文件前
  /// 也回调一次**（dsh 复测 P1：大 PDF 转图期间进度不冻结在上一个文件），
  /// 失败不中断批次（结果汇总由调用方展示）。回调移出 try：回调自身
  /// 抛异常不会被误计成导入失败。
  Future<int> importFiles(
    List<File> sources, {
    void Function(int done, int total, String name, String? error)? onProgress,
  }) async {
    var ok = 0;
    for (var i = 0; i < sources.length; i++) {
      final f = sources[i];
      final name = p.basename(f.path).replaceFirst(RegExp(r'\.[^.]+$'), '');
      onProgress?.call(i, sources.length, name, null); // 开始前
      String? error;
      try {
        await importScore(title: name, source: f);
        ok++;
      } catch (e) {
        error = e.toString();
      }
      onProgress?.call(i + 1, sources.length, name, error); // 结束后
    }
    return ok;
  }

  /// 自然排序比较：数字段按数值、文本段按字典序（大小写不敏感）。
  /// 用于多图文件名排序（谱例-2 应在谱例-10 前）。
  static int naturalCompare(String a, String b) {
    var i = 0, j = 0;
    while (i < a.length && j < b.length) {
      final ca = a[i], cb = b[j];
      final da = _isDigit(ca), db = _isDigit(cb);
      if (da && db) {
        var si = i;
        while (i < a.length && _isDigit(a[i])) {
          i++;
        }
        var sj = j;
        while (j < b.length && _isDigit(b[j])) {
          j++;
        }
        // 不用 int.parse：20+ 位数字段会抛 FormatException 且调用方（UI 排序）
        // 无兜底。等价方案：去前导零后先比长度、再逐位字典序——无前导零的
        // 等长数字串字典序即数值序；去零时至少保留一位（'007'=='7'）。
        String strip(String s, int from, int to) {
          var start = from;
          while (start < to - 1 && s.codeUnitAt(start) == 0x30) {
            start++;
          }
          return s.substring(start, to);
        }
        final ra = strip(a, si, i), rb = strip(b, sj, j);
        final c = ra.length != rb.length
            ? ra.length.compareTo(rb.length)
            : ra.compareTo(rb);
        if (c != 0) return c;
      } else {
        final c = ca.toLowerCase().compareTo(cb.toLowerCase());
        if (c != 0) return c;
        i++;
        j++;
      }
    }
    return (a.length - i).compareTo(b.length - j);
  }

  static bool _isDigit(String c) =>
      c.codeUnitAt(0) >= 0x30 && c.codeUnitAt(0) <= 0x39;

  /// 导入图片文件夹：多张图片按给定顺序合成一份多页曲谱。
  /// 页图即规范化源（原谱留在用户文件夹，不拷贝）；sourcePath 留空标记
  /// "无单一原谱文件"。
  /// 规模边界：全部页图先入内存再落盘，50+ 张大文件夹留待边规范化边写。
  Future<Score> importImages(
      {required String title, required List<File> images}) async {
    if (images.isEmpty) {
      throw ArgumentError('图片列表为空');
    }
    for (final f in images) {
      final ext = p.extension(f.path).replaceFirst('.', '').toLowerCase();
      if (!imageExts.contains(ext)) {
        throw ArgumentError('不支持的曲谱文件类型: .$ext');
      }
    }
    final id = await _db.into(_db.scores).insert(ScoresCompanion.insert(
        title: await _uniqueTitle(title, 'image'),
        sourceType: 'image',
        sourcePath: ''));
    try {
      final pages = <Uint8List>[];
      for (final f in images) {
        pages.add(await normalizeImage(await f.readAsBytes()));
      }
      await files.savePagePngs(id, pages);
      // 图片合成谱同样自动预填（2026-12-15 走查 D7：这是图片谱最常见的
      // 创建方式，此前只有单文件图片导入会识别）。
      await _prefillSheetMeta(id);
      return await (_db.select(_db.scores)..where((s) => s.id.equals(id)))
          .getSingle();
    } catch (_) {
      // 与 importScore 同款：失败不留半成品。
      await (_db.delete(_db.scores)..where((s) => s.id.equals(id))).go();
      await files.delete(id);
      rethrow;
    }
  }

  /// 重排页图顺序：`newOrder` 为现有页图下标的新排列（0 基）。
  /// 两段式替换：先写临时文件、原页图改名为备份，新页图全部就位后才删
  /// 备份；任一步失败都回滚，避免中途失败丢掉原页图。
  /// 单页 / 无页图直接返回；非法页序抛 [ArgumentError]。
  Future<void> reorderPages(int scoreId, List<int> newOrder) async {
    final pages = files.pagePngs(scoreId);
    if (pages.length <= 1) return;
    if (newOrder.length != pages.length) {
      throw ArgumentError('页序长度不匹配: ${newOrder.length} != ${pages.length}');
    }
    final seen = <int>{};
    for (final i in newOrder) {
      if (i < 0 || i >= pages.length || !seen.add(i)) {
        throw ArgumentError('无效的页序: $newOrder');
      }
    }
    final data = [for (final f in pages) await f.readAsBytes()];
    final dir = pages.first.parent;
    String pageName(int i) => 'page-${(i + 1).toString().padLeft(3, '0')}.png';
    // 临时名与备份名都不以 page- 开头，避免被 pagePngs 扫到。
    final tmps = <File>[];
    final baks = <File>[];
    try {
      for (var i = 0; i < newOrder.length; i++) {
        final tmp = File(p.join(dir.path, '.reorder-$i.tmp'));
        await tmp.writeAsBytes(data[newOrder[i]], flush: true);
        tmps.add(tmp);
      }
      for (var i = 0; i < pages.length; i++) {
        final bak = File(p.join(dir.path, '.reorder-bak-$i.tmp'));
        await pages[i].rename(bak.path);
        baks.add(bak);
      }
      for (var i = 0; i < tmps.length; i++) {
        await tmps[i].rename(p.join(dir.path, pageName(i)));
      }
    } catch (_) {
      // 回滚：删掉已就位的新页图，备份改回原名，剩余临时文件清掉。
      for (var i = 0; i < baks.length; i++) {
        try {
          if (pages[i].existsSync()) await pages[i].delete();
          await baks[i].rename(pages[i].path);
        } catch (_) {}
      }
      for (final t in tmps) {
        try {
          if (t.existsSync()) t.deleteSync();
        } catch (_) {}
      }
      rethrow;
    }
    for (final b in baks) {
      try {
        await b.delete();
      } catch (_) {}
    }
  }

  /// 删除 = 移入回收站（2026-11-05 用户定案；2026-11-08 布局更正）：
  /// 软删（deletedAt 时间戳）+ **文件目录挪到 data\del\<id>\**；
  /// 保留 7 天（recycleTtl），由 purgeExpired 清理。
  Future<void> deleteScore(int id) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(deletedAt: Value(DateTime.now())));
    await files.moveToRecycle(id);
  }

  /// 回收站列表（deletedAt 非空，按删除时间倒序）。
  Future<List<Score>> listRecycleBin() =>
      (_db.select(_db.scores)
            ..where((s) => s.deletedAt.isNotNull())
            ..orderBy([
              (s) => OrderingTerm.desc(s.deletedAt),
              (s) => OrderingTerm.desc(s.id),
            ]))
          .get();

  /// 从回收站恢复（deletedAt 置 null + 文件从 del 挪回主目录）。
  Future<void> restoreScore(int id) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id)))
        .write(const ScoresCompanion(deletedAt: Value(null)));
    await files.restoreFromRecycle(id);
  }

  /// 彻底删除（回收站内真删：行 + 文件 + 合集关联）。
  Future<void> purgeScore(int id) async {
    await _db.transaction(() async {
      await (_db.delete(_db.scoreCollectionItems)
            ..where((t) => t.scoreId.equals(id)))
          .go();
      await (_db.delete(_db.scores)..where((s) => s.id.equals(id))).go();
    });
    await files.delete(id);
  }

  /// 回收站保留期（2026-11-08 用户定案：**7 天**）。
  /// purgeExpired 启动时调用；失败逐条跳过不中断。
  static const recycleTtl = Duration(days: 7);

  Future<int> purgeExpired() async {
    final cutoff = DateTime.now().subtract(recycleTtl);
    final expired = await (_db.select(_db.scores)
          ..where((s) =>
              s.deletedAt.isNotNull() &
              s.deletedAt.isSmallerThanValue(cutoff)))
        .get();
    var n = 0;
    for (final s in expired) {
      try {
        await purgeScore(s.id);
        n++;
      } catch (_) {}
    }
    return n;
  }

  // ---- 合集（2026-12-16 规格 1.1 / 2.x）：多对多分组 ----

  /// 全部合集，按 sortOrder、name 排序（下拉菜单与曲单树顺序同源）。
  Future<List<ScoreCollection>> listCollections() =>
      (_db.select(_db.scoreCollections)
            ..orderBy([
              (c) => OrderingTerm.asc(c.sortOrder),
              (c) => OrderingTerm.asc(c.name),
            ]))
          .get();

  /// 新建合集（去首尾空白、非空、重名报错由 UI 提示）。sortOrder 接在末尾。
  Future<ScoreCollection> createCollection(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('合集名称不能为空');
    final dup = await (_db.select(_db.scoreCollections)
          ..where((c) => c.name.equals(trimmed)))
        .getSingleOrNull();
    if (dup != null) throw ArgumentError('已有同名合集「$trimmed」');
    final maxOrder = await (_db.selectOnly(_db.scoreCollections)
          ..addColumns([_db.scoreCollections.sortOrder.max()]))
        .map((r) => r.read(_db.scoreCollections.sortOrder.max()))
        .getSingleOrNull();
    final id = await _db.into(_db.scoreCollections).insert(
        ScoreCollectionsCompanion.insert(
            name: trimmed, sortOrder: Value((maxOrder ?? 0) + 1)));
    return (_db.select(_db.scoreCollections)
          ..where((c) => c.id.equals(id)))
        .getSingle();
  }

  Future<void> renameCollection(int id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('合集名称不能为空');
    final dup = await (_db.select(_db.scoreCollections)
          ..where((c) => c.name.equals(trimmed) & c.id.equals(id).not()))
        .getSingleOrNull();
    if (dup != null) throw ArgumentError('已有同名合集「$trimmed」');
    await (_db.update(_db.scoreCollections)..where((c) => c.id.equals(id)))
        .write(ScoreCollectionsCompanion(name: Value(trimmed)));
  }

  /// 删除合集：只删分组与关联，曲谱本身保留。
  Future<void> deleteCollection(int id) async {
    await _db.transaction(() async {
      await (_db.delete(_db.scoreCollectionItems)
            ..where((t) => t.collectionId.equals(id)))
          .go();
      await (_db.delete(_db.scoreCollections)..where((c) => c.id.equals(id)))
          .go();
    });
  }

  /// 按给定顺序重排合集 sortOrder（管理弹窗 ↑/↓ 后整体落库）。
  Future<void> setCollectionOrder(List<int> idsInOrder) async {
    await _db.transaction(() async {
      for (var i = 0; i < idsInOrder.length; i++) {
        await (_db.update(_db.scoreCollections)
              ..where((c) => c.id.equals(idsInOrder[i])))
            .write(ScoreCollectionsCompanion(sortOrder: Value(i)));
      }
    });
  }

  /// 在库曲谱 → 所属合集 id 列表（回收站曲谱不计）。
  Future<Map<int, List<int>>> collectionIdsByScore() async {
    final rows = await (_db.select(_db.scoreCollectionItems).join([
      innerJoin(_db.scores, _db.scores.id.equalsExp(_db.scoreCollectionItems.scoreId)),
    ])
          ..where(_db.scores.deletedAt.isNull()))
        .get();
    final map = <int, List<int>>{};
    for (final r in rows) {
      final item = r.readTable(_db.scoreCollectionItems);
      (map[item.scoreId] ??= []).add(item.collectionId);
    }
    return map;
  }

  /// 某合集内的在库曲谱 id（按关联 sortOrder、曲谱 id）。
  Future<List<int>> scoreIdsInCollection(int collectionId) async {
    final rows = await (_db.select(_db.scoreCollectionItems).join([
      innerJoin(_db.scores, _db.scores.id.equalsExp(_db.scoreCollectionItems.scoreId)),
    ])
          ..where(_db.scoreCollectionItems.collectionId.equals(collectionId) &
              _db.scores.deletedAt.isNull())
          ..orderBy([OrderingTerm.asc(_db.scoreCollectionItems.sortOrder)]))
        .get();
    return [for (final r in rows) r.readTable(_db.scoreCollectionItems).scoreId];
  }

  /// 合集内在库曲数（菜单/管理弹窗计数）。
  Future<int> collectionCount(int collectionId) async =>
      (await scoreIdsInCollection(collectionId)).length;

  /// 单曲归属整体替换（勾选弹窗保存）。
  Future<void> setScoreCollections(int scoreId, Set<int> collectionIds) async {
    await _db.transaction(() async {
      await (_db.delete(_db.scoreCollectionItems)
            ..where((t) => t.scoreId.equals(scoreId)))
          .go();
      for (final cid in collectionIds) {
        await _db.into(_db.scoreCollectionItems).insert(
            ScoreCollectionItemsCompanion.insert(
                collectionId: cid, scoreId: scoreId));
      }
    });
  }

  Future<void> addScoresToCollection(
      int collectionId, Iterable<int> scoreIds) async {
    await _db.transaction(() async {
      for (final sid in scoreIds) {
        await _db.into(_db.scoreCollectionItems).insertOnConflictUpdate(
            ScoreCollectionItemsCompanion.insert(
                collectionId: collectionId, scoreId: sid));
      }
    });
  }

  Future<void> removeScoresFromCollection(
      int collectionId, Iterable<int> scoreIds) async {
    await (_db.delete(_db.scoreCollectionItems)
          ..where((t) =>
              t.collectionId.equals(collectionId) & t.scoreId.isIn(scoreIds.toList())))
        .go();
  }

  /// 识谱结果回写（Task 11 用）。
  Future<void> updateRecognition(int id,
      {required String irJson, required String tuning}) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            irJson: Value(irJson),
            tuning: Value(tuning),
            updatedAt: Value(DateTime.now())));
  }

  /// 人工修正后回写 IR（Task 13 用）。
  Future<void> updateIrJson(int id, String irJson) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            irJson: Value(irJson), updatedAt: Value(DateTime.now())));
  }

  /// 链接备注回写（2026-11-03 走查三件套）：null = 清除备注。
  Future<void> updateNoteUrl(int id, String? url) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            noteUrl: Value(url), updatedAt: Value(DateTime.now())));
  }

  /// 重命名回写（2026-11-03 用户需求）：非空/无空格/同类型唯一性校验
  /// 由 UI 层负责（需要全列表上下文，repo 不重复查库）。
  Future<void> updateTitle(int id, String title) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(title: Value(title), updatedAt: Value(DateTime.now())));
  }

  /// 置顶 / 取消置顶（2026-12-11 练琴工作台：置顶常练区）。
  Future<void> setPinned(int id, bool pinned) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id)))
        .write(ScoresCompanion(pinned: Value(pinned)));
  }

  /// 仅更新调弦列（V1.4 PDF/图片谱顶栏参数卡用；GTP 调弦由解析回写）：
  /// 音名序列低音弦在前，逗号分隔；null = 清除（未设置调弦）。
  Future<void> updateTuning(int id, String? tuning) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            tuning: Value(tuning), updatedAt: Value(DateTime.now())));
  }

  /// 变调夹品位回写（V1.4）：null 或 0 = 无变调夹；1..12 由 UI 层限制。
  Future<void> updateCapo(int id, int? capo) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(capo: Value(capo), updatedAt: Value(DateTime.now())));
  }

  /// 节拍器速度回写（非 GTP 曲谱用；30..240 由 UI 层限制）：null = 清除。
  Future<void> updateBpm(int id, int? bpm) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(bpm: Value(bpm), updatedAt: Value(DateTime.now())));
  }

  /// 单曲练琴状态回写（V1.4 规格 2.2：倍速/AB 段/插针变更后防抖调用）。
  /// 读取走 [getScore] 行上的 practiceStateJson + PracticeState.fromJson。
  Future<void> savePracticeState(int id, PracticeState state) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            practiceStateJson: Value(jsonEncode(state.toJson())),
            updatedAt: Value(DateTime.now())));
  }

  /// 记一次打开（进入详情页并加载成功后调用）：曲谱库的"最近打开"区
  /// 按它排序，只列最近打开过的 5 首。
  Future<void> touchOpened(int id) async {
    await (_db.update(_db.scores)..where((s) => s.id.equals(id)))
        .write(ScoresCompanion(lastOpenedAt: Value(DateTime.now())));
  }

  /// 上次导入目录（2026-11-04 用户需求：文件选择器记住上次位置）。
  /// 存 settings 表（key: lastImportDir）；无记录返回 null（走系统默认）。
  Future<String?> lastImportDir() async {
    final row = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('lastImportDir')))
        .getSingleOrNull();
    final v = row?.value;
    return (v == null || v.isEmpty || !Directory(v).existsSync()) ? null : v;
  }

  /// 导入成功后记录目录（文件取所在文件夹 / 文件夹导入取其本身）。
  Future<void> saveLastImportDir(String dir) async {
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'lastImportDir', value: dir));
  }
}
