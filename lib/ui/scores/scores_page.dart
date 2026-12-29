import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../core/score/ocr_text.dart';
import '../../core/score/ocr_title.dart';
import '../../core/score/photo_picker.dart';
import '../../core/score/score_ir.dart';
import '../../core/score/score_repository.dart';
import '../../data/database.dart';
import '../../state/tuning_state.dart';
import '../gbar_background.dart';
import '../theme.dart';
import '../tip_bar.dart';
import '../top_bar_scroll.dart';
import 'collection_dialogs.dart';
import 'image_order_dialog.dart';
import 'recycle_bin_page.dart';
import 'score_detail_page.dart';
import 'score_filter.dart';
import 'score_sorting.dart';
import 'tab_view.dart';

/// 曲谱库：源文件仓库（导入即归档即查看），识谱/演奏是叠加增强。
class ScoresPage extends StatefulWidget {
  const ScoresPage({super.key, this.repoFactory});
  // widget 测试注入用；null = 走默认 path_provider 路径。
  final ScoreRepository Function()? repoFactory;

  @override
  State<ScoresPage> createState() => _ScoresPageState();
}

class _ScoresPageState extends State<ScoresPage> {
  ScoreRepository? _repo;
  final OcrBackend _ocr = createOcrBackend();
  List<Score>? _scores;
  // 页数缓存：列表行显示用，_reload 时算一次（避免每行每帧同步 IO）。
  Map<int, int>? _pageCounts;
  // 导入进行中：禁用导入按钮，防大 PDF 转图期间重复导入。
  bool _busy = false;
  // 批量导入进度（null = 非批量态；'3/10 文件名' 显示于导入按钮旁）。
  String? _batchProgress;
  // 曲谱库打开失败信息（null = 正常）——转圈态不再静默吞异常。
  String? _initError;
  // 搜索与筛选（2026-11-03 走查三件套；2026-12-11 规格书 2.2 重做）。
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  // 类型 / 调弦 / 合集：三个维度均为多选（2026-12-16 合集规格 2.1），
  // 维内 OR、跨维度 AND。合集键为真实合集 id 或 unclassifiedKey。
  final Set<String> _typeFilters = {};
  final Set<String> _tuningFilters = {};
  final Set<int> _collectionFilters = {};
  List<ScoreCollection> _collections = const [];
  Map<int, List<int>> _scoreCollections = const {};
  // 调弦下拉：冷门调弦默认折叠，点过"展开全部"后全部列出。
  bool _expandSpecial = false;
  // 调弦下拉里的过滤词（条目多时才显示过滤框）。
  final _tuningSearchCtrl = TextEditingController();
  final _tuningMenuCtl = MenuController();
  final _typeMenuCtl = MenuController();
  final _collectionMenuCtl = MenuController();
  // 曲名的拼音检索文本缓存（按曲名）。
  final _pinyin = <String, List<String>>{};
  // 多选模式（2026-11-05 用户定案：双端统一 iOS 信息 app 交互）。
  bool _selecting = false;
  final Set<int> _selected = {};
  // 左滑操作：当前左滑展开的行（全局只允许一行展开，开新行关旧行）。
  int? _swipedId;
  // 字母索引条（2026-11-04 用户需求，iPhone 通讯录式）：点击字母定位
  // 到对应组的第一个文件。各组 header 挂 GlobalKey 供定位；A-Z/# 一次性
  // 预建（dsh P3：不在 build 中做副作用）。
  final _scrollCtrl = ScrollController();
  final _sectionKeys = <String, GlobalKey>{
    for (final l in ['A','B','C','D','E','F','G','H','I','J','K','L','M',
      'N','O','P','Q','R','S','T','U','V','W','X','Y','Z','#']) l: GlobalKey(),
  };

  void _scrollToSection(String letter) {
    final key = _sectionKeys[letter];
    final headerCtx = key?.currentContext;
    if (headerCtx == null) return;
    // 限定只滚本页列表（dsh P3：Scrollable.ensureVisible 会连外层
    // 可滚动祖先一起滚；未来嵌入外层滚动容器时不越权）。
    final ro = headerCtx.findRenderObject();
    if (ro is RenderObject && _scrollCtrl.hasClients) {
      unawaited(_scrollCtrl.position.ensureVisible(ro,
          duration: const Duration(milliseconds: 250), alignment: 0.0));
    }
  }

  @override
  void dispose() {
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _tuningSearchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  /// 搜索框聚焦时把占位提示换成组合查询示例（平时只留一句短提示，窄屏
  /// 不再被截成半句话）。
  bool _searchFocused = false;
  void _onSearchFocusChanged() {
    if (_searchFocused == _searchFocus.hasFocus) return;
    setState(() => _searchFocused = _searchFocus.hasFocus);
  }

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocusChanged);
    _initRepo();
  }

  Future<void> _initRepo() async {
    try {
      // repoFactory 注入时不走 path_provider（测试环境无插件，会抛异常）。
      final factory = widget.repoFactory;
      final ScoreRepository repo;
      if (factory != null) {
        repo = factory();
      } else {
        if (!mounted) return;
        final db = context.read<AppDatabase>();
        repo = await ScoreRepository.createDefault(db);
        // 回收站超期清理（7 天）：后台执行不阻塞首屏。
        unawaited(repo.purgeExpired());
      }
      if (!mounted) return;
      setState(() => _repo = repo);
      await _reload();
    } catch (e) {
      // 数据库打开失败（如启动时被外部进程锁 → 只读降级探测抛错）不再
      // 静默吞——显示明确错误 + 重试入口（2026-11-02 走查：静默转圈迷雾）。
      // 测试环境无 path_provider 插件也会走这里：错误原样展示。
      if (mounted) {
        setState(() => _initError = '曲谱库打开失败：$e');
      }
    }
  }

  Future<void> _reload() async {
    final repo = _repo;
    if (repo == null) return;
    final list = await repo.listScores();
    final counts = <int, int>{
      for (final s in list) s.id: repo.files.pagePngs(s.id).length,
    };
    final collections = await repo.listCollections();
    final scoreCollections = await repo.collectionIdsByScore();
    final valid = {for (final c in collections) c.id};
    if (mounted) {
      setState(() {
        _scores = list;
        _pageCounts = counts;
        _collections = collections;
        _scoreCollections = scoreCollections;
        // 合集已被删除（别处或管理弹窗）时剔除筛选项，避免停在空条件。
        _collectionFilters
            .removeWhere((id) => id != unclassifiedKey && !valid.contains(id));
      });
    }
  }

  /// 导入文件对话框的类型组。iOS 的文件选择器不认扩展名过滤（只给
  /// extensions 会抛 ArgumentError），改用 UTI：public.data = 任意文件，
  /// 选完再按扩展名过滤（2026-12-22 iPad 实测三种导入均无反应）。
  static const _scoreExts = [
    'gpx', 'gp5', 'gp4', 'gp3', 'gtp', 'pdf', 'png', 'jpg', 'jpeg', 'webp',
  ];

  List<XTypeGroup> _scoreTypeGroups() => Platform.isIOS
      ? const [
          // iOS 的"导入文件"只收 GTP/PDF：图片走照片 App（2026-12-23 用户定）。
          XTypeGroup(
              label: '乐谱文件（GTP/PDF）',
              uniformTypeIdentifiers: ['public.data'])
        ]
      : const [
          XTypeGroup(
              label: '乐谱文件（GTP/PDF/图片）', extensions: _scoreExts)
        ];

  List<XTypeGroup> _imageTypeGroups() => Platform.isIOS
      ? const [
          XTypeGroup(label: '曲谱图片', uniformTypeIdentifiers: ['public.image'])
        ]
      : const [
          XTypeGroup(
              label: '曲谱图片', extensions: ['png', 'jpg', 'jpeg', 'webp'])
        ];

  static String _extOf(String path) =>
      p.extension(path).replaceFirst('.', '').toLowerCase();

  /// 只保留指定扩展名的已选文件；被丢掉的给出提示（iOS 的"任意文件"
  /// 选择器会选到不支持的类型）。
  List<XFile> _keepExts(List<XFile> files, List<String> exts, String what) {
    final kept = [
      for (final f in files)
        if (exts.contains(_extOf(f.path))) f
    ];
    if (kept.isEmpty && files.isNotEmpty && mounted) {
      showTip(context,
          Text('所选文件不是支持的$what（${exts.join('/')}）'));
    }
    return kept;
  }

  /// 打开多选文件对话框；失败时给出提示（不再静默无反应）。
  /// [initialDirectory] 桌面端生效（上次导入目录记忆），iOS 忽略。
  Future<List<XFile>> _pickFiles(List<XTypeGroup> groups,
      {String? initialDirectory}) async {
    try {
      return await openFiles(
          initialDirectory: initialDirectory, acceptedTypeGroups: groups);
    } catch (e) {
      if (mounted) {
        showTip(context, Text('无法打开文件选择器：$e'));
      }
      return const [];
    }
  }

  Future<void> _importFile() async {
    final repo = _repo;
    if (repo == null || _busy) return;
    // 上次导入目录记忆（2026-11-04 用户需求）：打开位置 = 上次成功导入处。
    final initialDir = await repo.lastImportDir();
    // 多选批量导入（2026-11-03 走查三件套）：单文件继续走原流程。
    final picked =
        await _pickFiles(_scoreTypeGroups(), initialDirectory: initialDir);
    // iOS：图片走照片 App，这里只收 GTP/PDF。
    final exts = Platform.isIOS
        ? _scoreExts
            .where((e) => !ScoreRepository.imageExts.contains(e))
            .toList()
        : _scoreExts;
    final files = _keepExts(picked, exts, '曲谱格式');
    if (files.isEmpty || !mounted) return;
    // 目录记忆：取第一个文件所在文件夹（多选跨目录时以首个为准）。
    final firstDir = p.dirname(files.first.path);
    if (firstDir.isNotEmpty) unawaited(repo.saveLastImportDir(firstDir));
    if (files.length > 1) {
      await _importBatch(files.map((f) => File(f.path)).toList());
      return;
    }
    final file = files.single;
    final name = file.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final title = await _askTitle(name);
    if (title == null || title.trim().isEmpty || !mounted) return;
    // 等待提示与批量导入同一样式（列表顶部的转圈 + 文案行）：导入含 OCR
    // 识别要几秒，按钮上的小转圈不够看（2026-12-15 用户反馈）。
    setState(() {
      _busy = true;
      _batchProgress = '正在导入「${title.trim()}」…';
    });
    try {
      final score = await repo.importScore(title: title.trim(), source: File(file.path));
      await _reload();
      // 自动识别结果提示（2026-12-15 用户定）：识别到的列出来请用户核对，
      // 一项都没识别到的提示去参数卡补充；GTP 谱无需识别不提示。
      await _showPrefillHint(repo, score.id);
    } catch (e) {
      if (mounted) {
        showTip(context, Text('导入失败：$e'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
  }

  /// 批量导入执行（多选文件）：逐个导入（标题=文件名），失败逐条列出
  /// 原因对话框 + 简短 SnackBar 摘要；整批抛错也兜住提示。
  Future<void> _importBatch(List<File> files) async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    setState(() => _busy = true);
    final failures = <(String, String)>[];
    var okCount = 0;
    String? batchError;
    try {
      okCount = await repo.importFiles(files,
          onProgress: (done, total, name, error) {
        if (error != null) {
          failures.add((name, friendlyImportError(error)));
        }
        if (mounted) {
          setState(() => _batchProgress =
              '${error != null ? '✗ ' : ''}$done/$total $name');
        }
      });
      await _reload();
    } catch (e) {
      batchError = friendlyImportError(e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
    if (!mounted) return;
    if (batchError != null) {
      _tip('批量导入失败：$batchError');
      return;
    }
    showTip(context,
        Text(failures.isEmpty
            ? '批量导入完成（$okCount 个文件）'
            : '批量导入完成：成功 $okCount，失败 ${failures.length}'));
    // 摘要 SnackBar 很快消失：额外弹出可滚动清单逐条显示失败原因。
    if (failures.isNotEmpty) await _showImportFailures(failures);
  }

  Future<void> _showImportFailures(List<(String, String)> failures) {
    final pal = context.palette;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('导入失败（${failures.length} 个文件）'),
        content: SizedBox(
          width: 460,
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.5),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: failures.length,
              separatorBuilder: (_, _) => Divider(height: 14, color: pal.border),
              itemBuilder: (_, i) => Text(
                  '${failures[i].$1}：${failures[i].$2}',
                  style: TextStyle(fontSize: 13, color: pal.ink, height: 1.4)),
            ),
          ),
        ),
        actions: [
          FilledButton(
              key: const Key('import-failures-close'),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了')),
        ],
      ),
    );
  }

  Future<void> _importFolder() async {
    final repo = _repo;
    if (repo == null || _busy) return;
    // iOS 文件选择器不支持选文件夹（getDirectoryPath 未实现）：回退为
    // 多选图片合并成一份曲谱，并提示用户（2026-12-22 iPad 实测）。
    if (Platform.isIOS) {
      if (mounted) {
        showTip(context, const Text('iPad 不支持选文件夹，已改为多选图片合并导入'));
      }
      await _importImageBatch();
      return;
    }
    final initialDir = await repo.lastImportDir();
    final String? dirPath;
    try {
      dirPath = await getDirectoryPath(initialDirectory: initialDir);
    } catch (e) {
      if (mounted) {
        showTip(context, Text('无法打开文件夹选择器：$e'));
      }
      return;
    }
    if (dirPath == null || !mounted) return;
    unawaited(repo.saveLastImportDir(dirPath)); // 文件夹导入：记忆其本身
    final images = Directory(dirPath)
        .listSync()
        .whereType<File>()
        .where((f) => ScoreRepository.imageExts
            .contains(p.extension(f.path).replaceFirst('.', '').toLowerCase()))
        .toList()
      ..sort((a, b) => ScoreRepository.naturalCompare(
          p.basename(a.path), p.basename(b.path)));
    if (images.isEmpty) {
      showTip(context, Text('文件夹里没有图片（png/jpg/jpeg/webp）'));
      return;
    }
    // 排序确认（2026-11-19 用户需求：文件夹导入与批量导入能力一致——
    // 拖拽调整顺序，预填自然排序）。
    final confirmed = await showDialog<List<File>>(
      context: context,
      builder: (ctx) => ImageOrderDialog(files: images),
    );
    if (confirmed == null || confirmed.isEmpty || !mounted) return;
    final title = await _askTitle(p.basename(dirPath));
    if (title == null || title.trim().isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _batchProgress = '正在导入「${title.trim()}」…';
    });
    try {
      final score = await repo.importImages(title: title.trim(), images: confirmed);
      await _reload();
      await _showPrefillHint(repo, score.id);
    } catch (e) {
      if (mounted) {
        showTip(context, Text('导入失败：$e'));
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
  }

  /// 导入完成后的自动识别结果提示（2026-12-15；单文件导入与图片合成
  /// 共用）：识别到的列出来请核对，未识别到提示去参数卡补充。
  Future<void> _showPrefillHint(ScoreRepository repo, int id) async {
    final hint = await repo.prefillHint(id);
    if (mounted && hint != null) {
      showTip(context, Text(hint));
    }
  }

  /// 批量导入图片合并为一个曲谱（2026-11-06 用户需求，iOS 场景：文件
  /// 选择器选不了文件夹）：多选图片 → 拖拽排序对话框（预填文件名自然
  /// 排序）→ 命名 → importImages 合成多页。
  /// iOS：从图片 OCR 曲名（页面上方最大字号一行）；非 iOS / 识别不出返回 null。
  Future<String?> _ocrTitle(File image) async {
    if (!Platform.isIOS) return null;
    try {
      final lines = await _ocr.recognizeLayout(await image.readAsBytes());
      return lines == null ? null : pickScoreTitle(lines);
    } catch (_) {
      return null;
    }
  }

  void _tip(String msg) {
    if (mounted) {
      showTip(context, Text(msg));
    }
  }

  /// iOS：从照片 App 选图片，**一张图一份曲谱**（可多选，2026-12-23 用户
  /// 定：单张入口也要能批量）。曲名逐张 OCR 预填，识别不出的由用户在命名
  /// 对话框里补。
  Future<void> _importImagesAsScores() async {
    final repo = _repo;
    if (repo == null || _busy) return;
    final photos = await pickImagesFromPhotos(multiple: true);
    final List<String> paths;
    if (photos != null) {
      if (photos.isEmpty || !mounted) return;
      paths = photos;
    } else {
      final picked = await _pickFiles(_imageTypeGroups());
      final files = _keepExts(picked, ScoreRepository.imageExts, '图片格式');
      if (files.isEmpty || !mounted) return;
      paths = [for (final f in files) f.path];
    }
    // 逐张识别曲名（每张一两秒）：识别期间给等待提示，按钮置灰。
    setState(() {
      _busy = true;
      _batchProgress = '正在识别曲名…';
    });
    final suggested = <String>[];
    try {
      for (var i = 0; i < paths.length; i++) {
        if (mounted) {
          setState(() =>
              _batchProgress = '正在识别曲名 ${i + 1}/${paths.length}…');
        }
        suggested.add(await _ocrTitle(File(paths[i])) ?? '');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
    if (!mounted) return;
    final titles = await _askImageTitles(paths, suggested);
    if (titles == null || !mounted) return;
    setState(() => _busy = true);
    final failures = <(String, String)>[];
    var okCount = 0;
    try {
      for (var i = 0; i < titles.length; i++) {
        final title = titles[i].trim();
        final name = p.basename(paths[i]);
        if (title.isEmpty) {
          failures.add((name, '未填写曲名'));
          continue;
        }
        if (mounted) setState(() => _batchProgress = '正在导入「$title」…');
        try {
          final score =
              await repo.importScore(title: title, source: File(paths[i]));
          okCount++;
          // 识别结果提示只在一张时给（多张逐条弹太吵）。
          if (titles.length == 1) await _showPrefillHint(repo, score.id);
        } catch (e) {
          failures.add((name, friendlyImportError(e.toString())));
        }
      }
      await _reload();
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
    if (!mounted) return;
    // 单张且成功：上面已给识别结果提示，不再叠一条摘要。
    if (titles.length == 1 && failures.isEmpty) return;
    showTip(context,
        Text(failures.isEmpty
            ? '导入完成（$okCount 张图片）'
            : '导入完成：成功 $okCount，失败 ${failures.length}'));
    if (failures.isNotEmpty) await _showImportFailures(failures);
  }

  /// 一张图一份曲谱的命名确认：每行一张缩略图 + 曲名输入框（OCR 预填，
  /// 识别不出的留空并提示）。取消返回 null。
  Future<List<String>?> _askImageTitles(
      List<String> paths, List<String> suggested) {
    final pal = context.palette;
    return showDialog<List<String>>(
      context: context,
      builder: (ctx) {
        final ctrls = [
          for (var i = 0; i < paths.length; i++)
            TextEditingController(text: suggested[i])
        ];
        return AlertDialog(
          title: Text('导入图片（${paths.length} 张）'),
          content: SizedBox(
            width: 460,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.5),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: paths.length,
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                itemBuilder: (_, i) => Row(children: [
                  // 缩略图太小认不出是哪张：点一下弹大图预览（可左右切换）。
                  GestureDetector(
                    key: ValueKey('image-title-thumb-$i'),
                    onTap: () => showDialog<void>(
                      context: ctx,
                      builder: (_) => ImagePreviewDialog(
                          files: [for (final pth in paths) File(pth)],
                          initialIndex: i),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: Image.file(File(paths[i]),
                          width: 56,
                          height: 56,
                          fit: BoxFit.cover,
                          cacheWidth: 112,
                          errorBuilder: (_, _, _) => Icon(
                              Icons.broken_image_outlined,
                              color: pal.muted)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      key: ValueKey('image-title-$i'),
                      controller: ctrls[i],
                      decoration: InputDecoration(
                        labelText: '曲名',
                        hintText:
                            suggested[i].isEmpty ? '未识别出曲名，请填写' : null,
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
                onPressed: () =>
                    Navigator.pop(ctx, [for (final c in ctrls) c.text]),
                child: Text('导入 ${paths.length} 张')),
          ],
        );
      },
    );
  }

  /// 批量导入图片合并为一个曲谱（2026-11-06 用户需求）。iOS 走照片 App
  /// （保留用户选取顺序），曲名取第一张的 OCR 结果；Windows 仍走文件
  /// 对话框、按文件名自然排序、文件名做默认曲名。
  Future<void> _importImageBatch() async {
    final repo = _repo;
    if (repo == null || _busy) return;
    final photos = await pickImagesFromPhotos(multiple: true);
    final List<File> ordered;
    if (photos != null) {
      if (photos.isEmpty || !mounted) return;
      // 照片选择器返回的顺序就是用户选取顺序，不再按文件名重排。
      ordered = [for (final pth in photos) File(pth)];
    } else {
      final initialDir = await repo.lastImportDir();
      final picked =
          await _pickFiles(_imageTypeGroups(), initialDirectory: initialDir);
      final files = _keepExts(picked, ScoreRepository.imageExts, '图片格式');
      if (files.isEmpty || !mounted) return;
      // 排序确认（预填自然排序——与文件夹导入同款）。
      ordered = files.map((f) => File(f.path)).toList()
        ..sort((a, b) => ScoreRepository.naturalCompare(
            p.basename(a.path), p.basename(b.path)));
    }
    final confirmed = await showDialog<List<File>>(
      context: context,
      builder: (ctx) => ImageOrderDialog(files: ordered),
    );
    if (confirmed == null || confirmed.isEmpty || !mounted) return;
    final firstDir = p.dirname(confirmed.first.path);
    // iOS 选中的图在临时目录，不记忆为导入目录。
    if (!Platform.isIOS && firstDir.isNotEmpty) {
      unawaited(repo.saveLastImportDir(firstDir));
    }
    final String initialTitle;
    if (Platform.isIOS) {
      final suggested = await _ocrTitle(confirmed.first);
      if (!mounted) return;
      if (suggested == null) _tip('未识别出曲名，请填写');
      initialTitle = suggested ?? '';
    } else {
      initialTitle = p.basenameWithoutExtension(confirmed.first.path);
    }
    final title = await _askTitle(initialTitle);
    if (title == null || title.trim().isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _batchProgress = '正在导入「${title.trim()}」（${confirmed.length} 张图片）…';
    });
    try {
      final score = await repo.importImages(title: title.trim(), images: confirmed);
      await _reload();
      await _showPrefillHint(repo, score.id);
    } catch (e) {
      _tip('导入失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _batchProgress = null;
        });
      }
    }
  }

  Future<String?> _askTitle(String initial) => showDialog<String>(
        context: context,
        builder: (ctx) {
          // pop 返回后 dispose 会撞退出动画期间的 used-after-disposed，
          // 故保持对话框自持 controller（一次性，量级可忽略）。
          final ctrl = TextEditingController(text: initial);
          return AlertDialog(
            title: const Text('导入曲谱'),
            content: TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(labelText: '曲名'),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              TextButton(
                  onPressed: () => Navigator.pop(ctx, ctrl.text),
                  child: const Text('导入')),
            ],
          );
        },
      );

  /// 当前搜索词（按空格拆开，大小写不敏感）。
  List<String> get _tokens => splitTokens(_searchCtrl.text);

  /// 有没有筛选条件（搜索词、合集、类型、调弦任一项）。
  bool get _filtering =>
      _searchCtrl.text.trim().isNotEmpty ||
      _collectionFilters.isNotEmpty ||
      _typeFilters.isNotEmpty ||
      _tuningFilters.isNotEmpty;

  /// 合集胶囊/摘要文案：按合集排序列出已勾选名称，"未归类曲谱"在末尾。
  List<String> get _collectionFilterLabels => [
        for (final c in _collections)
          if (_collectionFilters.contains(c.id)) c.name,
        if (_collectionFilters.contains(unclassifiedKey)) '未归类曲谱',
      ];

  /// 类型胶囊/摘要文案。
  List<String> get _typeFilterLabels => [
        for (final t in const ['gtp', 'pdf', 'image'])
          if (_typeFilters.contains(t)) scoreTypeLabel(t),
      ];

  /// 调弦胶囊/摘要文案：按下拉菜单顺序给出已勾选名称。
  List<String> _tuningFilterLabels(
      ({int unsetCount, List<TuningOption> presets, List<TuningOption> raws})
          menu) {
    final out = <String>[];
    void add(String key, String label) {
      if (_tuningFilters.contains(key)) out.add(label);
    }

    add(unsetTuningKey, '未设置调弦');
    for (final o in menu.presets) {
      add(o.key, o.label);
    }
    for (final o in menu.raws) {
      add(o.key, o.label);
    }
    add(otherSpecialTuningKey, '其他特殊调弦');
    if (out.length < _tuningFilters.length) {
      for (final k in _tuningFilters) {
        final known = k == unsetTuningKey ||
            k == otherSpecialTuningKey ||
            menu.presets.any((o) => o.key == k) ||
            menu.raws.any((o) => o.key == k);
        if (!known) out.add('已选');
      }
    }
    return out;
  }

  /// 合集筛选恰为单一真实合集（非未归类）时返回该 id，否则 null。
  int? get _singleRealCollectionFilter {
    if (_collectionFilters.length != 1) return null;
    final id = _collectionFilters.first;
    if (id == unclassifiedKey) return null;
    if (!_collections.any((c) => c.id == id)) return null;
    return id;
  }

  void _scrollTop() {
    if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
  }

  /// 清空搜索词和全部筛选（搜索框尾部的 ×、空结果页的按钮、"重置全部"）。
  void _resetAllFilters() {
    _searchCtrl.clear();
    setState(() {
      _collectionFilters.clear();
      _typeFilters.clear();
      _tuningFilters.clear();
    });
    _scrollTop();
  }

  /// 一份曲谱是否通过当前合集、类型、调弦和搜索词（跨维度取交集，维度内 OR）。
  bool _matches(Score s, TuningRef ref, List<String> tokens,
      Set<String> collapsed, List<int> scoreCols) {
    if (!matchesCollectionFilter(_collectionFilters, scoreCols)) return false;
    if (!matchesAny(_typeFilters, s.sourceType)) return false;
    if (!matchesTuningFilterMulti(ref, _tuningFilters, collapsed)) return false;
    if (tokens.isEmpty) return true;
    return matchesTokens(
        searchHaystack(s, ref, _pinyin[s.title] ??= pinyinKeys(s.title)), tokens);
  }

  /// 当前筛选结果（搜索词、合集、类型、调弦取交集）。删除时按它再筛一遍：
  /// 被筛掉的曲谱即使之前勾过，也不进批量删除队列。
  List<Score> _filteredList(TuningState tuning) {
    final list = _scores ?? const <Score>[];
    final refs = {for (final s in list) s.id: resolveTuning(s.tuning, tuning)};
    final collapsed = collapsedKeys(tuningMenuData(list, refs).raws);
    final tokens = _tokens;
    return [
      for (final s in list)
        if (_matches(s, refs[s.id]!, tokens, collapsed,
            _scoreCollections[s.id] ?? const []))
          s
    ];
  }

  /// 置顶 / 取消置顶（2026-12-11 练琴工作台）。
  Future<void> _togglePin(Score s) async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    final next = !s.pinned;
    try {
      await repo.setPinned(s.id, next);
      await _reload();
      if (mounted) {
        showTip(context, Text(
            next ? '已置顶「${s.title}」至常练区' : '已取消「${s.title}」置顶'));
      }
    } catch (e) {
      if (mounted) {
        showTip(context, Text('操作失败：$e'));
      }
    }
  }

  /// 打开曲谱（列表行、工作台卡片、长按卡片共用）。单一合集筛选时把来源
  /// 合集告知详情页（左侧曲单树优先展开它）。
  Future<void> _openScore(Score s) async {
    _swipedId = null;
    final sourceCollection = _singleRealCollectionFilter;
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => ScoreDetailPage(
                scoreId: s.id, initialCollectionId: sourceCollection)));
    if (mounted) _reload();
  }

  void _toggleCollection(int key) {
    setState(() {
      if (!_collectionFilters.remove(key)) _collectionFilters.add(key);
    });
    _scrollTop();
  }

  void _toggleType(String value) {
    setState(() {
      if (!_typeFilters.remove(value)) _typeFilters.add(value);
    });
    _scrollTop();
  }

  void _toggleTuning(String key) {
    setState(() {
      if (!_tuningFilters.remove(key)) _tuningFilters.add(key);
    });
    _scrollTop();
  }

  void _clearCollectionFilters() {
    setState(_collectionFilters.clear);
    _scrollTop();
  }

  void _clearTypeFilters() {
    setState(_typeFilters.clear);
    _scrollTop();
  }

  void _clearTuningFilters() {
    setState(_tuningFilters.clear);
    _scrollTop();
  }

  /// 合集所属（按合集排序列出该曲所属合集）。
  List<ScoreCollection> _scoreCols(int scoreId) {
    final ids = (_scoreCollections[scoreId] ?? const <int>[]).toSet();
    return [
      for (final c in _collections)
        if (ids.contains(c.id)) c
    ];
  }

  Future<void> _openCreateCollection() async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    _collectionMenuCtl.close();
    final r = await showCreateCollectionDialog(context, repo);
    if (!mounted) return;
    if (r.changed) await _reload();
    // 「创建并加曲」：刷新后直接对新建合集打开选曲弹窗（polish 二.3）。
    final target = r.openAddFor;
    if (target != null && mounted) {
      await _addScoresTo(repo, target);
    }
  }

  /// 打开选曲弹窗并按实际首数提示（polish 二.4）。
  Future<void> _addScoresTo(ScoreRepository repo, ScoreCollection col) async {
    final n = await showAddScoresToCollectionDialog(context, repo, col,
        tuning: context.read<TuningState>());
    if (!mounted) return;
    await _reload();
    if (mounted && n > 0) {
      showTip(context, Text('已添加 $n 首曲谱进「${col.name}」'));
    }
  }

  Future<void> _openManageCollections() async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    _collectionMenuCtl.close();
    await showManageCollectionsDialog(context, repo: repo);
    if (mounted) await _reload();
  }

  Future<void> _openSingleCollections(Score s) async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    await showSingleScoreCollectionsDialog(context, repo: repo, score: s);
    if (mounted) await _reload();
  }

  /// 当前筛选结果内已勾选的曲谱：批量操作只作用这份"可见选中"，筛选外
  /// 旧选中不进入队列（与批量删除口径一致）。
  List<Score> _visibleSelected(List<Score> filtered) => [
        for (final s in filtered)
          if (_selected.contains(s.id)) s
      ];

  Future<void> _openBatchCollections() async {
    final repo = _repo;
    if (repo == null || _scores == null || _selected.isEmpty || !mounted) {
      return;
    }
    final picked = _visibleSelected(_filteredList(context.read<TuningState>()));
    if (picked.isEmpty) return;
    final saved =
        await showBatchCollectionsDialog(context, repo: repo, scores: picked);
    if (!mounted) return;
    if (saved) {
      _exitSelecting();
      await _reload();
      if (mounted) {
        showTip(context, Text('已更新 ${picked.length} 首曲谱的合集归属'));
      }
    } else {
      // 弹窗里新建的合集已落库，取消后也要刷新菜单/行微标。
      await _reload();
    }
  }

  /// 导入按钮下方「添加」：向当前单一合集筛选添加曲谱（2026-12-17 用户
  /// 需求）。弹窗列出尚未加入该合集的在库曲谱，全选/取消全选后提交。
  Future<void> _openAddToCollection() async {
    final repo = _repo;
    final cid = _singleRealCollectionFilter;
    if (repo == null || cid == null || !mounted) return;
    final collection = _collections.firstWhere((c) => c.id == cid);
    await _addScoresTo(repo, collection);
  }

  /// 单一合集筛选下的快捷「移出当前合集」：对所有选中曲谱批量移出并退出多选。
  Future<void> _removeSelectedFromCurrentCollection() async {
    final repo = _repo;
    final cid = _singleRealCollectionFilter;
    if (repo == null || cid == null || _selected.isEmpty || !mounted) return;
    final ids = [
      for (final s in _visibleSelected(_filteredList(context.read<TuningState>())))
        s.id
    ];
    if (ids.isEmpty) return;
    final name = _collections.firstWhere((c) => c.id == cid).name;
    try {
      await repo.removeScoresFromCollection(cid, ids);
      if (!mounted) return;
      _exitSelecting();
      await _reload();
      if (mounted) {
        showTip(context, Text('已从「$name」移出 ${ids.length} 首曲谱'));
      }
    } catch (e) {
      if (mounted) {
        showTip(context, Text('移出失败：$e'));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final scores = _scores;
    final repo = _repo;
    final tuning = context.watch<TuningState>();
    final list = scores ?? const <Score>[];
    // 调弦归属每次构建都按当前预设重新匹配：预设改名或新增后立刻生效。
    final refs = {for (final s in list) s.id: resolveTuning(s.tuning, tuning)};
    final tokens = _tokens;
    final menu = tuningMenuData(list, refs);
    final collapsed = collapsedKeys(menu.raws);
    final filtered = [
      for (final s in list)
        if (_matches(s, refs[s.id]!, tokens, collapsed,
            _scoreCollections[s.id] ?? const []))
          s
    ];
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // 多选模式：右下角毛玻璃悬浮操作条（全选 / 批量合集 / 快捷移出 / 删除）。
        floatingActionButton:
            _selecting ? _batchActionBar(p, filtered) : null,
        appBar: TappableAppBar(
          // 点顶栏（非按钮处）回到列表顶部（iOS 点状态栏回顶的同款能力）。
          onTap: _scrollToTop,
          child: AppBar(
            title: Text(_selecting
                ? (_selected.isEmpty ? '选择曲谱' : '已选 ${_selected.length} 项')
                : '曲谱库'),
          actions: [
            // 回收站入口（2026-11-05 用户定案：删除先进回收站，7 天后自动清）。
            IconButton(
                tooltip: '回收站',
                icon: const Icon(Icons.delete_outline, size: 22),
                onPressed: repo == null
                    ? null
                    : () async {
                        await Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => const RecycleBinPage()));
                        if (mounted) _reload();
                      }),
            // 选择/对勾（双端统一 iOS 信息 app 交互）：进入与退出多选。
            IconButton(
                tooltip: _selecting ? '完成' : '选择',
                icon: Icon(_selecting ? Icons.check : Icons.checklist, size: 22),
                onPressed: () {
                  if (_selecting) {
                    _exitSelecting();
                  } else if (_scores != null && _scores!.isNotEmpty) {
                    setState(() => _selecting = true);
                  }
                }),
          ],
          ),
        ),
        body: LayoutBuilder(builder: (context, c) {
          // 窄屏（< 520）收紧边距、导入按钮缩小，保证搜索框有足够宽度。
          final narrow = c.maxWidth < 520;
          return CallbackShortcuts(
            // 桌面快捷键：Ctrl+F 聚焦搜索；多选态 Ctrl+A 只全选当前筛选
            // 结果（被筛掉的曲谱不能进批量删除队列）；Esc 依次收起左滑行、
            // 退出多选、清空筛选。
            bindings: {
              const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
                _searchFocus.requestFocus();
              },
              const SingleActivator(LogicalKeyboardKey.keyA, control: true): () {
                if (!_selecting) return;
                // 全选 = 只选当前筛选结果：之前勾过、后来被筛掉的曲谱一并
                // 取消，不让它们留在批量删除队列里。
                setState(() => _selected
                  ..clear()
                  ..addAll(filtered.map((s) => s.id)));
              },
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (_swipedId != null) {
                  setState(() => _swipedId = null);
                } else if (_selecting) {
                  _exitSelecting();
                } else if (_filtering) {
                  _resetAllFilters();
                } else {
                  _searchFocus.unfocus();
                }
              },
            },
            // 进入本页即取得焦点，上面的快捷键不用先点一下页面就能用。
            child: Focus(
              autofocus: true,
              child: GestureDetector(
                // 左滑后点其他任意位置收回展开行（2026-11-05 用户需求）：
                // 行内点击被内层消费，只有点空白等非交互区才冒泡到这。
                onTap: () {
                  if (_swipedId != null) setState(() => _swipedId = null);
                },
                child: Padding(
                  padding: EdgeInsets.fromLTRB(narrow ? 14 : 24, 8, narrow ? 14 : 24, 0),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    // 批量导入进度：只在导入进行中占一行，平时不占首屏高度。
                    if (_batchProgress != null) ...[
                      Row(children: [
                        const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2)),
                        const SizedBox(width: 8),
                        // Flexible + 省略号：长文件名窄窗口不溢出（dsh P3）。
                        Flexible(
                            child: Text(_batchProgress!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: p.muted))),
                      ]),
                      const SizedBox(height: 10),
                    ],
                    // 第 1 行：搜索框与「导入」同行。
                    Row(children: [
                      Expanded(
                        child: TextField(
                          controller: _searchCtrl,
                          focusNode: _searchFocus,
                          style: TextStyle(fontSize: 14, color: p.ink),
                          decoration: InputDecoration(
                            // 短提示；聚焦后再给组合查询示例（窄屏不截断）。
                            hintText: _searchFocused
                                ? '空格组合多条件，如：押尾 dadgad'
                                : '搜索曲谱、拼音或调弦',
                            hintStyle: TextStyle(fontSize: 13, color: p.muted),
                            prefixIcon: Icon(Icons.search, size: 18, color: p.muted),
                            isDense: true,
                            // 搜索词非空或有任一筛选时显示：一键重置全部条件。
                            suffixIcon: !_filtering
                                ? null
                                : IconButton(
                                    tooltip: '清空全部条件',
                                    icon: const Icon(Icons.close, size: 18),
                                    onPressed: _resetAllFilters),
                          ),
                          onChanged: (_) {
                            setState(() {});
                            _scrollTop();
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      // 导入进行中置灰禁点（避免"还能继续点"的错觉）；图标
                      // 保留不换成转圈（2026-12-17 用户反馈图标消失）。
                      MenuAnchor(
                        menuChildren: [
                          MenuItemButton(
                              onPressed: repo == null || _busy ? null : _importFile,
                              child: Text(Platform.isIOS
                                  ? '导入文件（gtp/gp3/gp4/gp5/gpx/PDF）'
                                  : '导入文件（gtp/gp3/gp4/gp5/gpx/PDF/图片）')),
                          // iPad 不支持选文件夹：iOS 隐藏该入口，直接多选图片合并。
                          if (!Platform.isIOS)
                            MenuItemButton(
                                onPressed: repo == null || _busy ? null : _importFolder,
                                child: const Text('导入文件夹（多图合成多页）')),
                          // iOS 场景（2026-11-06 用户需求）：文件选择器选不了
                          // 文件夹，多选图片合并为一个曲谱 + 导入前拖拽排序。
                          MenuItemButton(
                              onPressed: repo == null || _busy ? null : _importImageBatch,
                              child: const Text('批量导入图片（合并为一个曲谱）')),
                          // iOS：照片 App 选图，一张图一份曲谱（可多选），
                          // 曲名 OCR 预填。
                          if (Platform.isIOS)
                            MenuItemButton(
                                onPressed: repo == null || _busy
                                    ? null
                                    : _importImagesAsScores,
                                child: const Text('导入图片（一张图一份曲谱）')),
                        ],
                        builder: (ctx, controller, child) => FilledButton.icon(
                          onPressed: _busy
                              ? null
                              : () => controller.isOpen
                                  ? controller.close()
                                  : controller.open(),
                          style: FilledButton.styleFrom(
                              padding: EdgeInsets.symmetric(
                                  horizontal: narrow ? 11 : 16)),
                          icon: child,
                          label: const Text('导入'),
                        ),
                        child: const Icon(Icons.upload_file, size: 18),
                      ),
                    ]),
                    const SizedBox(height: 10),
                    // 第 2 行：类型与调弦筛选胶囊（窄屏自动折行）。
                    _filterStrip(p, list, menu, filtered.length),
                    const SizedBox(height: 14),
                    if (_initError != null)
                      Expanded(
                        child: Center(
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Icon(Icons.error_outline, size: 48, color: p.negative),
                            const SizedBox(height: 12),
                            Text(_initError!,
                                style: TextStyle(fontSize: 13, color: p.ink)),
                            const SizedBox(height: 12),
                            FilledButton.tonal(
                              onPressed: () {
                                setState(() => _initError = null);
                                _initRepo();
                              },
                              child: const Text('重试'),
                            ),
                          ]),
                        ),
                      )
                    else if (repo == null || scores == null)
                      const Expanded(
                          child: Center(
                              child: Padding(
                                  padding: EdgeInsets.all(40),
                                  child: CircularProgressIndicator())))
                    else if (scores.isEmpty)
                      Expanded(child: _emptyLibrary(p))
                    else if (filtered.isEmpty)
                      Expanded(
                        child: Center(
                          // 单选空合集（无其他筛选）→ 专属引导态；叠加了
                          // 搜索/类型/调弦仍走通用无匹配态（round2 1.2）。
                          child: (_singleRealCollectionFilter != null &&
                                  _searchCtrl.text.trim().isEmpty &&
                                  _typeFilters.isEmpty &&
                                  _tuningFilters.isEmpty)
                              ? _emptyCollectionGuide(p)
                              : Column(mainAxisSize: MainAxisSize.min, children: [
                            Icon(Icons.search_off, size: 42, color: p.muted),
                            const SizedBox(height: 10),
                            Text('当前筛选条件下无匹配曲谱',
                                style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w500,
                                    color: p.ink)),
                            const SizedBox(height: 4),
                            // 已激活的条件摘要：让用户知道是哪一条筛没了。
                            Text(
                                '激活条件：${[
                                      if (_searchCtrl.text.trim().isNotEmpty)
                                        '关键词「${_searchCtrl.text.trim()}」',
                                      if (_collectionFilters.isNotEmpty)
                                        '合集「${_collectionFilterLabels.join('、')}」',
                                      if (_typeFilters.isNotEmpty)
                                        '类型「${_typeFilterLabels.join('、')}」',
                                      if (_tuningFilters.isNotEmpty)
                                        '调弦「${_tuningFilterLabels(menu).join('、')}」',
                                    ].join(' · ')}',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 12, color: p.muted)),
                            const SizedBox(height: 14),
                            FilledButton.tonal(
                              onPressed: _resetAllFilters,
                              style: FilledButton.styleFrom(
                                  backgroundColor: p.dataHue.withValues(alpha: 0.14),
                                  foregroundColor: p.ink,
                                  side: BorderSide(
                                      color: p.dataHue.withValues(alpha: 0.36))),
                              child: const Text('清空全部筛选'),
                            ),
                          ]),
                        ),
                      )
                    else
                      Expanded(
                        child: _scoreList(p, list, filtered, refs, tokens),
                      ),
                  ]),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  /// 空曲谱库：说明支持哪些格式 + 一个直接的导入入口（iPad 区分文件和
  /// 照片：文件收 GTP/PDF，图片走照片 App）。
  Widget _emptyLibrary(GuitarBarPalette p) {
    final busy = _busy;
    final ios = Platform.isIOS;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.library_music_outlined, size: 48, color: p.muted),
          const SizedBox(height: 12),
          Text('Guitar Pro 可播放，图片和 PDF 可阅读',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: p.muted)),
          const SizedBox(height: 16),
          if (ios)
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  key: const Key('scores-empty-import-file'),
                  onPressed: busy ? null : _importFile,
                  icon: const Icon(Icons.upload_file, size: 18),
                  label: const Text('导入第一份曲谱（文件）'),
                ),
                OutlinedButton.icon(
                  key: const Key('scores-empty-import-photo'),
                  onPressed: busy ? null : _importImagesAsScores,
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text('从照片导入图片'),
                ),
              ],
            )
          else
            FilledButton.icon(
              key: const Key('scores-empty-import'),
              onPressed: busy ? null : _importFile,
              icon: const Icon(Icons.upload_file, size: 18),
              label: const Text('导入第一份曲谱'),
            ),
        ]),
      ),
    );
  }

  /// 统一单行三胶囊筛选（合集 / 类型 / 调弦），多选菜单连勾不关闭，
  /// 后面跟着命中数量和"重置全部"（有筛选时才显示）。
  /// 单选空合集的专属引导态（round2 1.2）：引导加曲或显示全部。
  Widget _emptyCollectionGuide(GuitarBarPalette p) {
    final cid = _singleRealCollectionFilter!;
    final name = _collections.firstWhere((c) => c.id == cid).name;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.library_music_outlined, size: 42, color: p.muted),
      const SizedBox(height: 10),
      Text('「$name」还没有曲谱',
          style: TextStyle(
              fontSize: 15, fontWeight: FontWeight.w500, color: p.ink)),
      const SizedBox(height: 4),
      Text('从曲库挑几首加进来，或先通过筛选查看其他曲谱',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: p.muted)),
      const SizedBox(height: 14),
      FilledButton.tonal(
        onPressed: _openAddToCollection,
        style: FilledButton.styleFrom(
            backgroundColor: p.dataHue.withValues(alpha: 0.14),
            foregroundColor: p.ink,
            side: BorderSide(color: p.dataHue.withValues(alpha: 0.36))),
        child: Text('+ 添加曲谱到「$name」'),
      ),
      const SizedBox(height: 6),
      TextButton(
        onPressed: _clearCollectionFilters,
        child: Text('显示全部曲谱', style: TextStyle(color: p.dataHue)),
      ),
    ]);
  }

  Widget _filterStrip(GuitarBarPalette p, List<Score> scores,
      ({int unsetCount, List<TuningOption> presets, List<TuningOption> raws}) menu,
      int shown) {
    int typeCount(String t) => scores.where((s) => s.sourceType == t).length;
    final colCounts = <int, int>{};
    var unclassified = 0;
    for (final s in scores) {
      final cids = _scoreCollections[s.id] ?? const <int>[];
      if (cids.isEmpty) unclassified++;
      for (final cid in cids) {
        colCounts[cid] = (colCounts[cid] ?? 0) + 1;
      }
    }
    final colLabels = _collectionFilterLabels;
    final typeLabels = _typeFilterLabels;
    final tuningLabels = _tuningFilterLabels(menu);
    // 左：三胶囊（宽度不足时自身换行）；右：固定区［共N首］［重置］［添加］，
    // 添加钮永远与胶囊同排、最右端与导入钮同列（2026-12-17 用户定）。
    // 右区顶齐第一行胶囊（round2 1.4），不随左侧换行飘浮居中。
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(
          child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
        MenuAnchor(
          controller: _collectionMenuCtl,
          style: const MenuStyle(
            maximumSize: WidgetStatePropertyAll(Size(320, 420)),
            minimumSize: WidgetStatePropertyAll(Size(240, 0)),
          ),
          menuChildren: [
            _groupLabel('自定义合集（支持多选）', p),
            for (final c in _collections)
              _menuItem(p,
                  key: ValueKey('col-opt-${c.id}'),
                  label: c.name,
                  count: colCounts[c.id] ?? 0,
                  selected: _collectionFilters.contains(c.id),
                  onTap: () => _toggleCollection(c.id)),
            _groupLabel('其他', p),
            _menuItem(p,
                key: const ValueKey('col-opt-unclassified'),
                label: '未归类曲谱',
                count: unclassified,
                selected: _collectionFilters.contains(unclassifiedKey),
                onTap: () => _toggleCollection(unclassifiedKey)),
            _menuFooter(p,
                left: [
                  _footerButton(p, '+ 新建', () => _openCreateCollection(),
                      hue: true, key: const ValueKey('col-new')),
                  _footerButton(p, '管理', () => _openManageCollections(),
                      key: const ValueKey('col-manage'), icon: Icons.settings),
                ],
                showAllKey: const ValueKey('col-show-all'),
                onShowAll: _clearCollectionFilters),
          ],
          builder: (ctx, controller, _) => _pill(
              p,
              key: const ValueKey('filter-collection'),
              label: multiCapsuleLabel('合集', colLabels),
              active: colLabels.isNotEmpty,
              onTap: () =>
                  controller.isOpen ? controller.close() : controller.open(),
              onClear:
                  colLabels.isNotEmpty ? _clearCollectionFilters : null),
        ),
        MenuAnchor(
          controller: _typeMenuCtl,
          style: const MenuStyle(
            maximumSize: WidgetStatePropertyAll(Size(300, 360)),
            minimumSize: WidgetStatePropertyAll(Size(240, 0)),
          ),
          menuChildren: [
            _groupLabel('文件类型（支持多选）', p),
            for (final (value, label) in const [
              ('gtp', 'GTP'),
              ('pdf', 'PDF'),
              ('image', '图片'),
            ])
              _menuItem(p,
                  key: ValueKey('type-opt-$value'),
                  label: label,
                  count: typeCount(value),
                  selected: _typeFilters.contains(value),
                  onTap: () => _toggleType(value)),
            _menuFooter(p,
                showAllKey: const ValueKey('type-show-all'),
                onShowAll: _clearTypeFilters),
          ],
          builder: (ctx, controller, _) => _pill(
              p,
              key: const ValueKey('filter-type'),
              label: multiCapsuleLabel('类型', typeLabels),
              active: typeLabels.isNotEmpty,
              onTap: () =>
                  controller.isOpen ? controller.close() : controller.open(),
              onClear: typeLabels.isNotEmpty ? _clearTypeFilters : null),
        ),
        MenuAnchor(
          controller: _tuningMenuCtl,
          style: const MenuStyle(
            // 下拉限高、内部滚动，大曲库不会撑出屏幕。
            maximumSize: WidgetStatePropertyAll(Size(300, 380)),
            minimumSize: WidgetStatePropertyAll(Size(240, 0)),
          ),
          menuChildren: _tuningMenuChildren(p, menu),
          builder: (ctx, controller, _) => _pill(
              p,
              key: const ValueKey('filter-tuning'),
              label: multiCapsuleLabel('调弦', tuningLabels),
              active: tuningLabels.isNotEmpty,
              onTap: () {
                if (controller.isOpen) {
                  controller.close();
                  return;
                }
                // 每次打开都从头显示全部条目：清掉上次留在过滤框里的词，
                // 不会留下一个看不见的筛选。
                setState(_tuningSearchCtrl.clear);
                controller.open();
              },
              onClear: tuningLabels.isNotEmpty ? _clearTuningFilters : null),
        ),
      ])),
      const SizedBox(width: 8),
      if (_filtering) ...[
        SizedBox(
            height: 32,
            child: Center(
                child: Text('共 $shown 首',
                    style: TextStyle(
                        fontSize: 12,
                        color: p.muted,
                        fontFeatures: const [FontFeature.tabularFigures()])))),
        const SizedBox(width: 6),
        SizedBox(
            height: 32,
            child: Center(
                child: InkWell(
              onTap: _resetAllFilters,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Text(
                    (_singleRealCollectionFilter != null && !_selecting)
                        ? '重置'
                        : '重置全部',
                    style: TextStyle(fontSize: 12, color: p.dataHue)),
              ),
            ))),
      ],
      // 分隔线 + 添加曲谱钮（polish 规格一/二）：空合集引导态时隐藏小钮，
      // 避免与中央大按钮同屏重复。
      if (_showAddScoresButton(shown)) ...[
        if (_filtering) ...[
          const SizedBox(width: 8),
          Container(width: 1, height: 14, color: p.border),
          const SizedBox(width: 8),
        ],
        _addScoresButton(p, scores, colCounts),
      ],
    ]);
  }

  /// 筛选栏右侧「添加曲谱」小钮显示条件（polish 二.2）：单一合集 + 非多选
  /// + 不处于空合集引导态（引导态中央已有大按钮）。
  bool _showAddScoresButton(int shown) {
    if (_singleRealCollectionFilter == null || _selecting) return false;
    return shown > 0 ||
        _searchCtrl.text.trim().isNotEmpty ||
        _typeFilters.isNotEmpty ||
        _tuningFilters.isNotEmpty;
  }

  /// 琥珀微光轻实底「添加曲谱」钮（polish 一）；全库已加入时置灰不可点。
  Widget _addScoresButton(
      GuitarBarPalette p, List<Score> scores, Map<int, int> colCounts) {
    final cid = _singleRealCollectionFilter!;
    final name = _collections.firstWhere((c) => c.id == cid).name;
    final full = scores.isEmpty || (colCounts[cid] ?? 0) >= scores.length;
    return Tooltip(
      message: full ? '全库曲谱均已加入「$name」' : '从曲库挑选曲谱加入「$name」',
      child: Material(
        color: full ? p.panel : p.dataHue.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: const ValueKey('add-to-collection'),
          borderRadius: BorderRadius.circular(10),
          onTap: full ? null : _openAddToCollection,
          child: Container(
            height: 32,
            padding: const EdgeInsets.only(left: 10, right: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: full ? p.border : p.dataHue.withValues(alpha: 0.36)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.playlist_add,
                  size: 16, color: full ? p.muted : p.dataHue),
              const SizedBox(width: 5),
              Text('添加曲谱',
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: full ? p.muted : p.ink)),
            ]),
          ),
        ),
      ),
    );
  }

  /// 多选模式右下角毛玻璃悬浮操作条（2026-12-16 规格 2.3）。
  Widget _batchActionBar(GuitarBarPalette p, List<Score> filtered) {
    final allSelected =
        filtered.isNotEmpty && filtered.every((s) => _selected.contains(s.id));
    final singleCid = _singleRealCollectionFilter;
    final singleName = singleCid == null
        ? null
        : _collections.firstWhere((c) => c.id == singleCid).name;
    final buttons = <Widget>[
      _barButton(p,
          key: const ValueKey('batch-select-all'),
          label: allSelected ? '取消全选' : '全选',
          bg: allSelected ? p.dataHue.withValues(alpha: 0.14) : p.surface,
          fg: allSelected ? p.dataHue : p.ink,
          border: allSelected
              ? p.dataHue.withValues(alpha: 0.36)
              : p.controlBorder,
          onTap: filtered.isEmpty
              ? null
              : () {
                  setState(() {
                    if (allSelected) {
                      _selected.clear();
                    } else {
                      // 与 Ctrl+A 同语义：只选当前筛选结果，清掉筛选外旧选中。
                      _selected
                        ..clear()
                        ..addAll(filtered.map((s) => s.id));
                    }
                  });
                }),
      if (_selected.isNotEmpty) ...[
        Container(
            width: 1,
            height: 20,
            margin: const EdgeInsets.symmetric(horizontal: 2),
            color: p.border),
        if (singleCid != null && singleName != null)
          _barButton(p,
              key: const ValueKey('batch-remove-current'),
              label: '移出「$singleName」',
              bg: p.panel,
              fg: p.ink,
              border: p.controlBorder,
              maxWidth: 176,
              onTap: _removeSelectedFromCurrentCollection),
        // round2 1.1：单合集筛选下「移出当前」与「归入/移出」并存。
        _barButton(p,
            key: const ValueKey('batch-collections'),
            label: '归入 / 移出合集',
            bg: p.primary,
            fg: p.surface,
            onTap: _openBatchCollections),
        _barButton(p,
            key: const ValueKey('batch-delete'),
            label: '删除 ${_selected.length}',
            bg: p.negative,
            fg: Colors.white,
            onTap: _deleteSelected),
      ],
    ];
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.10),
              blurRadius: 20,
              offset: const Offset(0, 6)),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: p.controlBorder),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width - 32),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  for (var i = 0; i < buttons.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    buttons[i],
                  ],
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 悬浮操作条按钮：统一高 34、圆角 9、水平内边距 13，文字单行居中省略。
  Widget _barButton(GuitarBarPalette p,
      {required String label,
      required Color bg,
      required Color fg,
      Color? border,
      double? maxWidth,
      VoidCallback? onTap,
      Key? key}) {
    final shape = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(9),
        side: BorderSide(color: border ?? Colors.transparent));
    Widget w = Opacity(
      opacity: onTap == null ? 0.4 : 1,
      child: Material(
        key: key,
        color: bg,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: shape,
          onTap: onTap,
          child: Container(
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 13),
            alignment: Alignment.center,
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 12.5, fontWeight: FontWeight.w600, color: fg)),
          ),
        ),
      ),
    );
    if (maxWidth != null) {
      w = ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth), child: w);
    }
    return w;
  }

  /// 筛选胶囊：32px 高、10px 圆角。未选 = panel 底 + 控件描边 + 灰字 + 下拉
  /// 箭头；选中 = 琥珀微光底 + 琥珀描边 + 墨色字，右侧的小 × 一键清空该维度。
  Widget _pill(GuitarBarPalette p,
      {Key? key,
      required String label,
      required bool active,
      required VoidCallback onTap,
      VoidCallback? onClear}) {
    final dataHue = p.dataHue;
    final shape = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
            color: active ? dataHue.withValues(alpha: 0.36) : p.controlBorder));
    return Material(
      key: key,
      color: active ? dataHue.withValues(alpha: 0.14) : p.panel,
      shape: shape,
      child: InkWell(
        customBorder: shape,
        onTap: onTap,
        child: SizedBox(
          height: 32,
          child: Padding(
            padding: EdgeInsets.only(left: 12, right: active ? 6 : 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 200),
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                        color: active ? p.ink : p.muted)),
              ),
              const SizedBox(width: 4),
              if (active && onClear != null)
                InkResponse(
                  onTap: onClear,
                  radius: 12,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.close, size: 16, color: dataHue),
                  ),
                )
              else
                Icon(Icons.expand_more, size: 18, color: p.muted),
            ]),
          ),
        ),
      ),
    );
  }

  /// 下拉里的一项：勾选框 + 名称在左、曲数在右；选中项琥珀底。
  /// closeOnActivate: false —— 连勾多项时菜单不关闭。
  Widget _menuItem(GuitarBarPalette p,
      {Key? key,
      required String label,
      required int count,
      required bool selected,
      required VoidCallback onTap}) {
    return MenuItemButton(
      key: key,
      onPressed: onTap,
      closeOnActivate: false,
      style: MenuItemButton.styleFrom(
        backgroundColor:
            selected ? p.dataHue.withValues(alpha: 0.14) : Colors.transparent,
        foregroundColor: p.ink,
        padding: const EdgeInsets.symmetric(horizontal: 10),
      ),
      child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Icon(selected ? Icons.check_box : Icons.check_box_outline_blank,
            size: 16, color: selected ? p.dataHue : p.muted),
        const SizedBox(width: 8),
        Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13))),
        const SizedBox(width: 8),
        Text('$count',
            style: TextStyle(
                fontSize: 11,
                color: p.muted,
                fontFeatures: const [FontFeature.tabularFigures()])),
      ]),
    );
  }

  /// 菜单底部操作条：左侧可选按钮，右侧恒有"显示全部"（清空该维度筛选）。
  Widget _menuFooter(GuitarBarPalette p,
          {List<Widget> left = const [],
          required Key showAllKey,
          required VoidCallback onShowAll}) =>
      Container(
        width: 240,
        margin: const EdgeInsets.only(top: 4),
        padding: const EdgeInsets.only(top: 4),
        decoration: BoxDecoration(
            border: Border(top: BorderSide(color: p.border))),
        child: Row(children: [
          ...left,
          const Spacer(),
          _footerButton(p, '显示全部', onShowAll, key: showAllKey),
        ]),
      );

  Widget _footerButton(GuitarBarPalette p, String label, VoidCallback onTap,
          {bool hue = false, Key? key, IconData? icon}) =>
      TextButton(
        key: key,
        onPressed: onTap,
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: hue ? p.dataHue : p.muted,
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        child: icon == null
            ? Text(label)
            : Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 14),
                const SizedBox(width: 4),
                Text(label),
              ]),
      );

  Widget _groupLabel(String text, GuitarBarPalette p) => Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
        child: Text(text,
            style: TextStyle(
                fontSize: 11, fontWeight: FontWeight.w500, color: p.muted)),
      );

  /// 调弦下拉的内容，分三层：未设置；命中的预设；未命名的原始音名
  ///（超过 5 种时只列曲数最多的 5 种，其余归入"其他特殊调弦"）。条目超过
  /// 12 项时顶部出现过滤框。多选不关菜单，底部"显示全部"清空调弦筛选。
  List<Widget> _tuningMenuChildren(
      GuitarBarPalette p,
      ({int unsetCount, List<TuningOption> presets, List<TuningOption> raws})
          menu) {
    final q = _tuningSearchCtrl.text.trim().toLowerCase();
    bool hit(String s) => q.isEmpty || s.toLowerCase().contains(q);
    final optionCount =
        (menu.unsetCount > 0 ? 1 : 0) + menu.presets.length + menu.raws.length;
    // 没有过滤词时冷门调弦默认折叠；输入了过滤词就按词查全部。
    final needCollapse =
        menu.raws.length > specialKeep && !_expandSpecial && q.isEmpty;
    final shownRaws = needCollapse
        ? menu.raws.take(specialKeep).toList()
        : menu.raws.where((r) => hit(r.label)).toList();
    final hidden =
        needCollapse ? menu.raws.skip(specialKeep).toList() : const <TuningOption>[];
    final presets = menu.presets.where((o) => hit(o.label)).toList();
    final showUnset = menu.unsetCount > 0 && hit('未设置调弦');
    final nothing =
        !showUnset && presets.isEmpty && shownRaws.isEmpty && hidden.isEmpty;
    return [
      if (optionCount >= 12)
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          child: TextField(
            controller: _tuningSearchCtrl,
            style: TextStyle(fontSize: 12, color: p.ink),
            decoration: InputDecoration(
              hintText: '过滤调弦名称或音名…',
              hintStyle: TextStyle(fontSize: 12, color: p.muted),
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
      if (showUnset)
        _menuItem(p,
            key: const ValueKey('tuning-opt-unset'),
            label: '未设置调弦 (PDF/图片)',
            count: menu.unsetCount,
            selected: _tuningFilters.contains(unsetTuningKey),
            onTap: () => _toggleTuning(unsetTuningKey)),
      if (presets.isNotEmpty) ...[
        _groupLabel('已命中调弦预设（按曲数降序）', p),
        for (final o in presets)
          _menuItem(p,
              key: ValueKey('tuning-opt-${o.key}'),
              label: o.label,
              count: o.count,
              selected: _tuningFilters.contains(o.key),
              onTap: () => _toggleTuning(o.key)),
      ],
      if (shownRaws.isNotEmpty || hidden.isNotEmpty) ...[
        _groupLabel(
            menu.raws.length > specialKeep
                ? '特殊调弦（未命中预设 · 冷门调弦已折叠）'
                : '特殊调弦（未命中预设）',
            p),
        for (final o in shownRaws)
          _menuItem(p,
              key: ValueKey('tuning-opt-${o.key}'),
              label: o.label,
              count: o.count,
              selected: _tuningFilters.contains(o.key),
              onTap: () => _toggleTuning(o.key)),
        if (needCollapse) ...[
          _menuItem(p,
              key: const ValueKey('tuning-opt-other'),
              label: '其他特殊调弦（${hidden.length} 种）',
              count: hidden.fold(0, (sum, o) => sum + o.count),
              selected: _tuningFilters.contains(otherSpecialTuningKey),
              onTap: () => _toggleTuning(otherSpecialTuningKey)),
          _switchItem('展开全部 ${menu.raws.length} 种特殊调弦', () {
            setState(() => _expandSpecial = true);
          }),
        ] else if (menu.raws.length > specialKeep && _expandSpecial && q.isEmpty)
          _switchItem('收起冷门特殊调弦 ▴', () {
            setState(() => _expandSpecial = false);
          }),
      ],
      if (nothing)
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 14, 10, 14),
          child: Text('无匹配调弦',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: p.muted)),
        ),
      _menuFooter(p,
          showAllKey: const ValueKey('tuning-show-all'),
          onShowAll: _clearTuningFilters),
    ];
  }

  /// "展开全部 / 收起"这类居中的次要操作项（不关菜单）。
  Widget _switchItem(String text, VoidCallback onPressed) => MenuItemButton(
        onPressed: onPressed,
        closeOnActivate: false,
        style: MenuItemButton.styleFrom(
          foregroundColor: context.palette.muted,
          alignment: Alignment.center,
        ),
        child: Text(text, style: const TextStyle(fontSize: 12)),
      );

  /// 主列表：可选的练琴工作台（置顶常练 + 最近打开）+ A–Z 分组的曲谱行，
  /// 右侧悬浮字母索引条。曲谱量级几十到几百条，全量构建。
  Widget _scoreList(GuitarBarPalette p, List<Score> scores, List<Score> filtered,
      Map<int, TuningRef> refs, List<String> tokens) {
    // 首字母分组（2026-11-04 用户需求，iPhone 通讯录式）：英文名按首字母、
    // 中文名按拼音首字母，同组英文在前；右侧索引条点击定位到组头。
    final sections = groupScoresByLetter(filtered);
    final items = <_ListItem>[
      for (final sec in sections) ...[
        _ListItem.header(sec.letter, sec.scores.length),
        for (final s in sec.scores) _ListItem.row(s),
      ],
    ];
    return Stack(children: [
      // 非懒列表（dsh P1-1：懒构建下视口外的组头 currentContext 为 null，
      // 索引条定位会静默失败）。
      SingleChildScrollView(
        controller: _scrollCtrl,
        // 右侧留索引条宽度，底部留呼吸。
        padding: const EdgeInsets.only(right: 40, bottom: 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // 工作台只在没有任何筛选、不在多选时显示，免得把列表挤出视野。
          if (!_filtering && !_selecting)
            _workbench(p, scores, refs, MediaQuery.sizeOf(context).width < 600),
          for (var i = 0; i < items.length; i++)
            _buildItem(p, items[i], i, refs, tokens),
        ]),
      ),
      // 字母索引条（右侧悬浮，iPhone 通讯录式）：只显示有内容的字母，点击
      // 滚动定位到该组 header。overlay 玻璃底 + Material 包裹（波纹可见）。
      Align(
        alignment: Alignment.centerRight,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
          decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.border)),
          child: Material(
            color: Colors.transparent,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final sec in sections)
                  InkWell(
                    onTap: () => _scrollToSection(sec.letter),
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: Center(
                          child: Text(sec.letter,
                              style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.primary))),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ]);
  }

  /// 练琴工作台（2026-12-11 规格书 2.2）：① 置顶常练，② 最近打开。
  /// 置顶的曲谱不会被新打开的曲谱挤出；最近打开只列未置顶的最近 5 首。
  Widget _workbench(GuitarBarPalette p, List<Score> scores, Map<int, TuningRef> refs,
      bool narrow) {
    final pinned = scores.where((s) => s.pinned).toList()
      ..sort(compareScoresByLetter);
    final recent = scores
        .where((s) => !s.pinned && s.lastOpenedAt != null)
        .toList()
      ..sort((a, b) {
        final c = b.lastOpenedAt!.compareTo(a.lastOpenedAt!);
        return c != 0 ? c : a.id.compareTo(b.id);
      });
    if (recent.length > 5) recent.removeRange(5, recent.length);
    if (pinned.isEmpty && recent.isEmpty) return const SizedBox.shrink();
    final cards = <Widget>[
      for (final s in pinned) _wbCard(p, s, refs[s.id]!, narrow, pinned: true),
    ];
    final recentCards = [
      for (final s in recent) _wbCard(p, s, refs[s.id]!, narrow, pinned: false),
    ];
    Widget section(String title, String? tip, List<Widget> list) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: p.dataHue),
                ),
                const SizedBox(width: 8),
                Flexible(
                    child: Text(title,
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.muted))),
                if (tip != null) ...[
                  const SizedBox(width: 8),
                  Text(tip,
                      style: TextStyle(
                          fontSize: 11, color: p.muted.withValues(alpha: 0.8))),
                ],
              ]),
              const SizedBox(height: 8),
              narrow
                  // 窄屏横向滚动，不把下面的曲库挤出视野。
                  ? SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: list))
                  : Wrap(spacing: 8, runSpacing: 8, children: list),
            ]);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (cards.isNotEmpty)
          section('置顶常练（热手 / 保留曲目 · ${pinned.length} 首）',
              narrow ? null : '不会被新打开曲谱挤出', cards),
        if (cards.isNotEmpty && recentCards.isNotEmpty) const SizedBox(height: 12),
        if (recentCards.isNotEmpty)
            section('最近打开（自动去重 · 固定最多 5 首）', null, recentCards),
      ]),
    );
  }

  /// 工作台小卡片（204×64）：曲名 + 图钉，下面一行类型和调弦。置顶的卡片
  /// 带琥珀微光底和琥珀描边。
  Widget _wbCard(GuitarBarPalette p, Score s, TuningRef ref, bool narrow,
      {required bool pinned}) {
    final dataHue = p.dataHue;
    // 与列表行一致：鼠标右键打开预览卡片。监听要包在整张卡片外面才
    // 生效（放在卡片内部的点击层里，右键事件到不了）。
    return GestureDetector(
      onSecondaryTapUp: (_) => _showScoreCard(s),
      child: Container(
      key: ValueKey('wb-${pinned ? 'pinned' : 'recent'}-${s.id}'),
      width: 204,
      height: 64,
      margin: narrow ? const EdgeInsets.only(right: 8) : EdgeInsets.zero,
      decoration: BoxDecoration(
        color: pinned ? null : p.surface,
        gradient: pinned
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [dataHue.withValues(alpha: 0.14), p.surface],
                stops: const [0, 0.58])
            : null,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: pinned ? dataHue.withValues(alpha: 0.36) : p.border),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _openScore(s),
          // 长按同样打开预览卡片。
          onLongPress: () => _showScoreCard(s),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
            child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Expanded(
                        child: Text(s.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                color: p.ink))),
                    _pinButton(p, s),
                  ]),
                  Row(children: [
                    Text(scoreTypeLabel(s.sourceType),
                        style: TextStyle(fontSize: 11, color: p.muted)),
                    const SizedBox(width: 6),
                    Text('·', style: TextStyle(fontSize: 11, color: p.muted)),
                    const SizedBox(width: 6),
                    // 变调夹/速度接在调弦后面（PDF/图片谱才显示，GTP 保持
                    // 原样），muted 淡色与调弦的琥珀色区分；窄屏整行省略。
                    Expanded(
                        child: Text.rich(
                            TextSpan(
                                style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: ref.isUnset
                                        ? FontWeight.w400
                                        : FontWeight.w500,
                                    color: ref.isUnset ? p.muted : dataHue),
                                children: [
                              TextSpan(
                                  text: ref.isUnset ? '未设调弦' : ref.label),
                              if (capoBpmLabel(s).isNotEmpty)
                                TextSpan(
                                    text: ' · ${capoBpmLabel(s)}',
                                    style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w400,
                                        color: p.muted)),
                            ]),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis)),
                  ]),
                ]),
          ),
        ),
      ),
      ),
    );
  }

  /// 图钉按钮：已置顶显示实心琥珀图钉，未置顶显示空心。
  Widget _pinButton(GuitarBarPalette p, Score s) => Tooltip(
        message: s.pinned ? '取消置顶' : '置顶为常练热手',
        child: InkResponse(
          onTap: () => _togglePin(s),
          radius: 12,
          child: SizedBox(
            width: 22,
            height: 22,
            child: Icon(s.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                size: 14, color: s.pinned ? p.dataHue : p.muted),
          ),
        ),
      );

  /// 列表条目构建（组头 / 曲谱行）：从 build 抽出复用。
  Widget _buildItem(GuitarBarPalette p, _ListItem it, int i, Map<int, TuningRef> refs,
      List<String> tokens) {
    if (it.isHeader) {
      return Container(
        key: _sectionKeys[it.header],
        alignment: Alignment.centerLeft,
        padding: EdgeInsets.only(top: i == 0 ? 4 : 14, bottom: 8),
        child: Row(children: [
          Text(it.header!,
              style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w700, color: p.primary)),
          const SizedBox(width: 8),
          Text('${it.headerCount} 份',
              style: TextStyle(fontSize: 11, color: p.muted)),
        ]),
      );
    }
    final s = it.score!;
    return _buildScoreRow(p, s, refs[s.id]!, tokens);
  }

  /// 曲谱行（2026-11-05 双端统一 iOS 交互）：
  /// - 多选模式：左侧圆形勾选键，点行 = 切换选中（行尾没有三点菜单——
  ///   左滑 / 长按 / 多选三个入口已经够用）
  /// - 左滑露出「置顶 / 重命名 / 删除」三枚全高色块按钮（单行展开）
  /// - 长按：卡片式展开（首图预览 + 元信息），点浮层外关闭
  /// - 置顶的曲谱在曲名后带"常练置顶"标记
  Widget _buildScoreRow(GuitarBarPalette p, Score s, TuningRef ref, List<String> tokens) {
    final swiped = _swipedId == s.id;
    final checked = _selected.contains(s.id);
    // 左滑后前景行让出的宽度：三枚按钮各 72。
    const swipeWidth = 216.0;
    final row = Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: p.panel,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: p.border)),
        child: ListTile(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          // 多选模式：勾选键占据 leading。
          leading: _selecting
              ? Icon(
                  checked ? Icons.check_circle : Icons.radio_button_unchecked,
                  size: 22,
                  color: checked ? p.primary : p.muted)
              : null,
          title: Row(children: [
            Flexible(child: _titleText(p, s, tokens)),
            if (s.pinned) ...[
              const SizedBox(width: 7),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                    color: p.dataHue.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: p.dataHue.withValues(alpha: 0.36))),
                child: Text('常练置顶',
                    style: TextStyle(fontSize: 10, color: p.dataHue)),
              ),
            ],
            if (_scoreCols(s.id).isNotEmpty) ...[
              const SizedBox(width: 6),
              Flexible(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const NeverScrollableScrollPhysics(),
                  child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: _collectionBadges(p, s)),
                ),
              ),
            ],
          ]),
          subtitle: _subtitle(p, s, ref, tokens),
          onTap: () async {
            if (_selecting) {
              setState(() => checked
                  ? _selected.remove(s.id)
                  : _selected.add(s.id));
              return;
            }
            await _openScore(s);
          },
          onLongPress: () => _showScoreCard(s),
        ),
      ),
    );
    // 左滑操作层：iOS 全高色块按钮（行同高、图标居中），前景行平移露出。
    return GestureDetector(
      // 桌面右键同样开卡片（Windows 鼠标长按易抖动超拖动阈值被抢赢——
      // 用户实测"GTP 卡片打不开"根因；右键是桌面直觉）。
      onSecondaryTapUp: (_) => _showScoreCard(s),
      onHorizontalDragUpdate: _selecting
          ? null
          : (d) {
              if (d.delta.dx < -2 && _swipedId != s.id) {
                setState(() => _swipedId = s.id);
              } else if (d.delta.dx > 2 && _swipedId == s.id) {
                setState(() => _swipedId = null);
              }
            },
      child: Stack(children: [
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Spacer(),
                _swipeButton(
                    p,
                    s.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                    s.pinned ? '取消置顶' : '置顶常练',
                    () => _togglePin(s),
                    p.dataHue),
                _swipeButton(p, Icons.edit_outlined, '重命名',
                    () => _renameScore(s), p.primary),
                _swipeButton(p, Icons.delete_outline, '删除',
                    () => _confirmDelete(s), p.negative),
              ]),
            ),
          ),
        ),
        // 按像素平移（AnimatedSlide 的偏移是相对自身宽度的比例，行宽不同
        // 时让出的宽度会不对）。
        TweenAnimationBuilder<double>(
          tween: Tween(end: swiped ? 1.0 : 0.0),
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          builder: (_, t, child) =>
              Transform.translate(offset: Offset(-swipeWidth * t, 0), child: child),
          child: row,
        ),
      ]),
    );
  }

  /// 标题行末尾的合集微标：最多显示 2 个，超出折为 +N。
  List<Widget> _collectionBadges(GuitarBarPalette p, Score s) {
    final cols = _scoreCols(s.id);
    if (cols.isEmpty) return const [];
    final widgets = <Widget>[
      for (final c in cols.take(2))
        Container(
          constraints: const BoxConstraints(maxWidth: 88),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
              color: p.dataHue.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6)),
          child: Text(c.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: p.dataHue)),
        ),
      if (cols.length > 2)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
              color: p.dataHue.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6)),
          child: Text('+${cols.length - 2}',
              style: TextStyle(fontSize: 10, color: p.dataHue)),
        ),
    ];
    return [
      for (var i = 0; i < widgets.length; i++) ...[
        if (i > 0) const SizedBox(width: 5),
        widgets[i],
      ],
    ];
  }

  /// 曲名：有搜索词时把命中的片段高亮。
  Widget _titleText(GuitarBarPalette p, Score s, List<String> tokens) {    final style = TextStyle(
        fontSize: 16, fontWeight: FontWeight.w500, color: p.ink);
    return Text.rich(
        TextSpan(
            children: tokens.isEmpty
                ? [TextSpan(text: s.title)]
                : _highlightedSpans(s.title, tokens, style, p)),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style);
  }

  /// 副标题：类型（页数）· 调弦 · 变调夹/速度（PDF/图片）· 可播放 /
  /// 查看器。没设置调弦的谱不显示调弦，也不误标成标准调弦。
  Widget _subtitle(GuitarBarPalette p, Score s, TuningRef ref, List<String> tokens) {
    final base = TextStyle(fontSize: 12, color: p.muted);
    final tuningStyle =
        TextStyle(fontSize: 12, color: p.dataHue, fontWeight: FontWeight.w500);
    final meta = capoBpmLabel(s);
    return Text.rich(TextSpan(children: [
      ..._highlightedSpans(
          '${scoreTypeLabel(s.sourceType)}'
          '${s.sourceType == 'gtp' ? '' : ' · ${_pageCounts?[s.id] ?? 0} 页'}',
          tokens,
          base,
          p),
      if (!ref.isUnset) ...[
        const TextSpan(text: ' · '),
        ..._highlightedSpans(ref.label, tokens, tuningStyle, p),
      ],
      if (meta.isNotEmpty) ...[
        const TextSpan(text: ' · '),
        TextSpan(text: meta, style: base),
      ],
      TextSpan(text: ' · ${s.irJson == null ? '查看器' : '可播放'}'),
    ]));
  }

  /// 把文本按命中片段拆成普通段和高亮段（琥珀底 + 琥珀字）。
  List<TextSpan> _highlightedSpans(
      String text, List<String> tokens, TextStyle style, GuitarBarPalette p) {
    final ranges = hitRanges(text, tokens);
    if (ranges.isEmpty) return [TextSpan(text: text, style: style)];
    final hitStyle = style.copyWith(
        color: p.dataHue, backgroundColor: p.dataHue.withValues(alpha: 0.14));
    final spans = <TextSpan>[];
    var pos = 0;
    for (final (start, end) in ranges) {
      if (start > pos) {
        spans.add(TextSpan(text: text.substring(pos, start), style: style));
      }
      spans.add(TextSpan(text: text.substring(start, end), style: hitStyle));
      pos = end;
    }
    if (pos < text.length) {
      spans.add(TextSpan(text: text.substring(pos), style: style));
    }
    return spans;
  }

  /// 左滑露出的 iOS 式操作按钮：全高色块（图标+文字居中，底色按动作
  /// 语义：置顶=dataHue 琥珀、重命名=primary 墨色、删除=negative 红）。
  Widget _swipeButton(GuitarBarPalette p, IconData icon, String label,
      VoidCallback onTap, Color bg) {
    return InkWell(
      onTap: () {
        // 先让行弹回原位再执行动作：后面的对话框点"取消"时，展开的行
        // 已经收回，不会一直敞着。
        setState(() => _swipedId = null);
        onTap();
      },
      child: Container(
        width: 72,
        color: bg,
        alignment: Alignment.center,
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(icon, size: 22, color: p.ground),
          const SizedBox(height: 4),
          Text(label, style: TextStyle(fontSize: 11, color: p.ground)),
        ]),
      ),
    );
  }

  /// 长按卡片展开（2026-11-05 用户定案）：首图预览 + 元信息，
  /// 点浮层外任意处关闭；卡内快捷操作（打开/重命名/删除）。
  /// GTP 无页图——**渲染谱面预览**（TabView 按卡片宽自适应重排，
  /// 纯 widget 绘制无音频引擎；2026-11-05 用户反馈"GTP 卡片显示为
  /// 空"修复）。
  Future<void> _showScoreCard(Score s) async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    final p = context.palette;
    final ref = resolveTuning(s.tuning, context.read<TuningState>());
    final pages = repo.files.pagePngs(s.id);
    // 宽屏非多选态：卡片内展示完整合集标签（带 × 移出）与「管理合集」。
    final showCollections =
        MediaQuery.sizeOf(context).width >= 600 && !_selecting;
    // GTP：同步解码 irJson（几十小节 JSON ms 级）供谱面预览。
    ScoreIr? gtpIr;
    if (s.sourceType == 'gtp' && s.irJson != null) {
      try {
        gtpIr = ScoreIr.fromJson(
            jsonDecode(s.irJson!) as Map<String, dynamic>);
      } catch (_) {}
    }
    await showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: '曲谱卡片',
      barrierColor: Colors.black.withValues(alpha: 0.45),
      pageBuilder: (dialogCtx, _, _) => StatefulBuilder(
        builder: (ctx, setCard) => Center(
        child: Material(
          color: p.panel,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: p.border)),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            // 2026-11-05 用户反馈：卡片放大、主要显示内容、去文件名称。
            width: 520,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              // 预览（主内容）：image/pdf 取页图首图；GTP 渲染谱面
              //（TabView 按卡片宽重排，纵向可滚看前段）；两者皆无才显
              // 类型徽标。
              SizedBox(
                height: 320,
                width: double.infinity,
                child: pages.isNotEmpty
                    ? Image.file(pages.first, fit: BoxFit.contain,
                        // 页图文件损坏时不显示出错的红屏，改显示占位图标。
                        errorBuilder: (_, _, _) => Icon(
                            Icons.broken_image_outlined,
                            size: 72,
                            color: p.muted))
                    : gtpIr != null
                        ? Material(
                            color: p.ground,
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.all(8),
                              child: TabView(ir: gtpIr),
                            ),
                          )
                        : Container(
                            color: p.ground,
                            alignment: Alignment.center,
                            child: Icon(Icons.library_music_outlined,
                                size: 72, color: p.muted),
                          ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  if (showCollections) ...[
                    _cardCollections(p, s, ctx, setCard),
                    const SizedBox(height: 10),
                  ],
                  Text(
                      // 调弦与列表副标题同一套判定（命中预设显示预设名）；
                      // 变调夹/速度同样只读展示（capoBpmLabel 对 GTP 返回空）。
                      '${scoreTypeLabel(s.sourceType)}'
                      '${s.sourceType == 'gtp' ? '' : ' · ${_pageCounts?[s.id] ?? 0} 页'}'
                      '${ref.isUnset ? '' : ' · ${ref.label}'}'
                      '${capoBpmLabel(s).isEmpty ? '' : ' · ${capoBpmLabel(s)}'}'
                      ' · ${s.irJson == null ? '查看器' : '可播放'}'
                      ' · 导入于 ${s.createdAt.year}/${s.createdAt.month}/${s.createdAt.day}',
                      style: TextStyle(fontSize: 12, color: p.muted)),
                  const SizedBox(height: 16),
                  Row(children: [
                    FilledButton.tonalIcon(
                        // 走 _openScore：返回曲谱库后会重新读取，"最近打开"
                        // 的顺序才会更新。
                        onPressed: () {
                          Navigator.pop(ctx);
                          _openScore(s);
                        },
                        icon: const Icon(Icons.open_in_full, size: 16),
                        label: const Text('打开')),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                        // 置顶 / 取消置顶（练琴工作台的第三个入口）。
                        onPressed: () {
                          Navigator.pop(ctx);
                          _togglePin(s);
                        },
                        child: Text(s.pinned ? '取消置顶' : '置顶常练')),
                    const Spacer(),
                    IconButton(
                        tooltip: '重命名',
                        icon: Icon(Icons.edit_outlined, color: p.ink),
                        onPressed: () {
                          Navigator.pop(ctx);
                          _renameScore(s);
                        }),
                    IconButton(
                        tooltip: '删除',
                        icon: Icon(Icons.delete_outline, color: p.negative),
                        onPressed: () {
                          Navigator.pop(ctx);
                          _confirmDelete(s);
                        }),
                  ]),
                ]),
              ),
            ]),
          ),
        ),
        ),
      ),
    );
  }

  /// 预览卡片内的完整合集标签（带 × 移出）与「管理合集」按钮。
  Widget _cardCollections(GuitarBarPalette p, Score s, BuildContext dialogCtx,
      StateSetter setCard) {
    final cols = _scoreCols(s.id);
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (cols.isEmpty)
          Text('未归类曲谱', style: TextStyle(fontSize: 12, color: p.muted)),
        for (final c in cols)
          Container(
            padding: const EdgeInsets.only(left: 8, right: 2),
            decoration: BoxDecoration(
                color: p.dataHue.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.dataHue.withValues(alpha: 0.36))),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(c.name, style: TextStyle(fontSize: 11, color: p.dataHue)),
              InkResponse(
                key: ValueKey('card-remove-col-${c.id}'),
                radius: 12,
                onTap: () async {
                  final repo = _repo;
                  if (repo == null) return;
                  await repo.removeScoresFromCollection(c.id, [s.id]);
                  if (!mounted) return;
                  await _reload();
                  if (dialogCtx.mounted) setCard(() {});
                },
                child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(Icons.close, size: 13, color: p.dataHue)),
              ),
            ]),
          ),
        OutlinedButton(
          key: const ValueKey('card-manage-collections'),
          style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 28),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          onPressed: () {
            Navigator.pop(dialogCtx);
            _openSingleCollections(s);
          },
          child: const Text('管理合集', style: TextStyle(fontSize: 12)),
        ),
      ],
    );
  }

  /// 批量删除（多选模式右下角垃圾桶）：确认框（数量+前几项标题）后
  /// 逐个删除，失败不中断；完成退出多选并刷新。
  Future<void> _deleteSelected() async {
    final repo = _repo;
    final scores = _scores;
    if (repo == null || _selected.isEmpty || !mounted) return;
    final visible = _filteredList(context.read<TuningState>());
    final picked = scores!
        .where((s) => _selected.contains(s.id) && visible.contains(s))
        .toList();
    if (picked.isEmpty) {
      _exitSelecting();
      return;
    }
    final preview = picked
        .take(3)
        .map((s) => s.title)
        .join('、');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        // 删除 = 移入回收站（软删），提示要说清楚还能恢复。
        title: Text('将 ${picked.length} 份曲谱移入回收站？'),
        content: Text('将移入回收站：$preview'
            '${picked.length > 3 ? ' 等 ${picked.length} 份' : ''}。'
            '7 天内可以在右上角的回收站里恢复，超期自动清除。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    var failed = 0;
    for (final s in picked) {
      try {
        await repo.deleteScore(s.id);
      } catch (_) {
        failed++;
      }
    }
    if (mounted) {
      setState(() {
        _selecting = false;
        _selected.clear();
        _swipedId = null;
      });
      await _reload();
      if (failed > 0 && mounted) {
        showTip(context, Text('删除完成，$failed 份失败'));
      }
    }
  }

  /// 退出多选（右上角对勾 / Esc）。
  void _exitSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
      _swipedId = null;
    });
  }

  /// 点顶栏（非按钮处）回到列表顶部。
  void _scrollToTop() {
    if (!_scrollCtrl.hasClients) return;
    _scrollCtrl.animateTo(0,
        duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic);
  }

  /// 重命名（2026-11-03 用户需求）：trim 后非空（两侧不能是空格），
  /// 内部空格允许。撞同类型重名时**自动递增**（2026-11-07 用户反馈：
  /// 与导入同款——`名` → `名 (2)`、`名 (3)`，同类型内唯一，不同类型
  /// 允许同名），SnackBar 提示实际保存名。
  Future<void> _renameScore(Score s) async {
    final repo = _repo;
    final scores = _scores;
    if (repo == null || scores == null || !mounted) return;
    final ctrl = TextEditingController(text: s.title);
    String? error;
    String? validate(String raw) {
      final name = raw.trim();
      if (name.isEmpty) return '曲名不能为空';
      return null;
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: const Text('重命名'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(
                labelText: '曲名', hintText: '两侧不留空格', errorText: error),
            onChanged: (_) {
              // 用户改动后清掉上次的错误提示（校验仍以保存时点为准）。
              if (error != null) setDialog(() => error = null);
            },
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () {
                  final e = validate(ctrl.text);
                  if (e != null) {
                    setDialog(() => error = e);
                    return;
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('保存')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final name = ctrl.text.trim();
    // 注：局部 controller 不在 pop 返回后 dispose——对话框退出动画期间
    // TextField 仍引用它（used-after-disposed 崩溃，测试实锤）。正规修法
    // 是局部 StatefulWidget，为一次性对话框不值得（dsh P3 权衡不修）。
    if (name == s.title) return; // 未变化
    // 同类型重名自动递增（2026-11-07 用户反馈，与导入同款语义）：
    // `名` → `名 (1)`、`名 (2)`…（从 (1) 起；排除自己，同类型内唯一）。
    final taken = scores
        .where((o) => o.id != s.id && o.sourceType == s.sourceType)
        .map((o) => o.title)
        .toSet();
    var finalName = name;
    var i = 1;
    while (taken.contains(finalName)) {
      finalName = '$name ($i)';
      i++;
    }
    try {
      await repo.updateTitle(s.id, finalName);
      await _reload();
      if (mounted && finalName != name) {
        showTip(context, Text('同类型已有同名，已保存为「$finalName」'));
      }
    } catch (e) {
      if (mounted) {
        showTip(context, Text('重命名失败：$e'));
      }
    }
  }

  /// 删除确认：确认后曲谱移入回收站（软删，7 天后由回收站自动清除）。
  Future<void> _confirmDelete(Score s) async {
    final repo = _repo;
    if (repo == null || !mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('将曲谱移入回收站？'),
        content: Text('「${s.title}」将移入回收站。'
            '7 天内可以在右上角的回收站里恢复，超期自动清除。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await repo.deleteScore(s.id);
      await _reload();
    } catch (e) {
      if (mounted) {
        showTip(context, Text('删除失败：$e'));
      }
    }
  }
}

/// 批量导入失败原因翻成人话（原始 error 来自 importFiles 的 e.toString()）。
String friendlyImportError(String raw) {
  final lower = raw.toLowerCase();
  if (lower.contains('password') ||
      lower.contains('encrypt') ||
      raw.contains('加密') ||
      raw.contains('口令') ||
      raw.contains('密码')) {
    return 'PDF 已加密或需要口令，无法导入';
  }
  final page = RegExp(r'PDF 第 (\d+) 页渲染失败').firstMatch(raw);
  if (page != null) return 'PDF 第 ${page.group(1)} 页渲染失败';
  if (lower.contains('enospc') ||
      lower.contains('no space') ||
      raw.contains('磁盘空间不足')) {
    return '磁盘空间不足';
  }
  if (lower.contains('filenotfound') ||
      lower.contains('cannot find') ||
      lower.contains('no such file') ||
      lower.contains('os error 2') ||
      lower.contains('os error 5') ||
      lower.contains('accessdenied') ||
      lower.contains('permission') ||
      lower.contains('无法打开') ||
      lower.contains('不存在')) {
    return '文件无法读取（可能已被移动、删除或没有权限）';
  }
  return raw;
}

/// 列表扁平项：组头（字母+计数）或曲谱行——单一 ListView 混排两种高度。
class _ListItem {
  const _ListItem.header(this.header, this.headerCount) : score = null;
  const _ListItem.row(this.score)
      : header = null,
        headerCount = 0;
  final String? header;
  final int headerCount;
  final Score? score;
  bool get isHeader => header != null;
}
