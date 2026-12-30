import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../audio/guitar_audition.dart';
import '../../audio/synth.dart';
import '../../core/music/chord_catalog.dart';
import '../../core/music/chord_lookup.dart';
import '../../core/music/chord_parser.dart';
import '../../core/music/fingering.dart';
import '../../core/music/note.dart';
import '../../data/database.dart';
import '../../state/tuning_state.dart';
import '../../ui/gbar_background.dart';
import '../../ui/gbar_dropdown.dart';
import '../../ui/theme.dart';
import '../../ui/tuner/preset_editor.dart';
import '../../ui/tuner/preset_sheet.dart';
import '../tip_bar.dart';
import 'chord_voicing_card.dart';
import 'neck_colors.dart';

/// 页面模式：输入（乐手）/ 浏览（新手查阅）/ 反查（点指板找和弦名，规格 2.4）。
enum _ChordMode { input, browse, reverse }

/// 弦名标注（与指板音阶页同款 12 音名，按当前调弦取音名）。
const _pcNames = [
  'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
];

class ChordPage extends StatefulWidget {
  const ChordPage({super.key, this.audition});

  /// 试听发声入口（测试注入假试听；null = 全应用共享 GuitarAudition.I）。
  final GuitarAudition? audition;
  @override
  State<ChordPage> createState() => _ChordPageState();
}

class _ChordPageState extends State<ChordPage> {
  static const _auditionSource = 'chord';
  late final GuitarAudition _audition = widget.audition ?? GuitarAudition.I;

  final _input = TextEditingController(text: 'Am7');
  List<ChordVoicing> _voicings = [];
  String? _error;
  late TuningState _tuning;
  late List<int> _lastMidis; // 上次查询所用的逐弦音高（RC02）

  // 当前查询的显示名（结果卡片标题；输入/浏览两模式统一回显）。
  String _displayName = 'Am7';

  // 输入模式最近一次成功查询（RC02：换调弦按它重算，结果为空也重算）。
  ({ParsedChord chord, String name})? _lastInput;

  // 当前子类中文名（浏览模式有值；输入模式经解析器无目录映射，不显示）。
  String? _chordTypeName;

  // 当前查询的根音 pc：指法图标根音点用。
  int? _queryRootPc;

  // 浏览模式（设计 §13.1）：默认进入浏览（2026-11-01 走查：新手查阅是
  // 主路径）；分类 → 子类 → 根音三级**级联下拉**（走查：chips 平铺占屏）。
  // 2.0 评审：首次打开直接展示 C 大三和弦作为可试听示例，之后记住用户
  // 上次的选择（settings 表的 chordBrowse）。
  _ChordMode _mode = _ChordMode.browse;
  String _categoryName = '三和弦';
  String _suffix = ''; // 当前子类后缀（默认大三）。
  int? _rootPc = 0; // 选定根音；默认 C（首次示例）。

  static const _browsePrefKey = 'chordBrowse';

  // 反查模式（规格 2.4）：6 弦点选（低→高；null 不弹 / 0 空弦 / 正数品）。
  List<int?> _picks = List<int?>.filled(6, null);

  void Function(String)? _previousOnError;
  late final void Function(String) _auditionError = _showAuditionError;

  void _showAuditionError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(tipBar(Text(message)));
  }

  @override
  void initState() {
    super.initState();
    _tuning = context.read<TuningState>();
    _lastMidis = _midisOf(_tuning);
    // 调弦变更自动重查：逐弦音高变化 → 用新 strings 重算指法。
    _tuning.addListener(_onTuningChanged);
    _previousOnError = _audition.onError;
    _audition.onError = _auditionError;
    _audition.holdDevice(); // 本页在前台期间保持输出设备运行
    if (widget.audition == null) {
      // 麦克风采集停稳后一次性确认播放会话与输出设备（并发调用合并）。
      // 测试注入的假试听不做（它没有会话与设备）。
      unawaited(_audition.preparePlayback());
    }
    // 首次示例：C 大三和弦，打开即可听、可看指法。
    _input.text = chordDisplayName(0, '');
    _chordTypeName = chordTypeName('');
    _displayName = _input.text;
    _queryRootPc = 0;
    _voicings = FingeringGenerator(_tuning.current.strings)
        .generate(rootPc: 0, toneClasses: chordToneClasses(browseChord(0, '')));
    _warmFirstVoicing();
    unawaited(_loadBrowsePreference());
  }

  /// 按当前显示的指法预热采样（只装载不发声）：之后点试听直接命中缓存。
  /// 测试注入的假试听不做（预装会绕过用例里的装载闸门）。
  void _warmFirstVoicing() {
    if (widget.audition != null || _voicings.isEmpty) return;
    unawaited(_audition.warmUpVoicing(
        _tuning.current.strings, _voicings.first.frets, _tuning.a4));
  }

  /// 读回上次浏览的类别 / 子类 / 根音；没有记录（或库不可用）就保留
  /// 默认的 C 大三示例。
  Future<void> _loadBrowsePreference() async {
    AppDatabase? db;
    try {
      db = context.read<AppDatabase>();
    } on ProviderNotFoundException {
      return;
    }
    try {
      final row = await (db.select(db.settings)
            ..where((t) => t.key.equals(_browsePrefKey)))
          .getSingleOrNull();
      final parts = row?.value.split('|') ?? const <String>[];
      if (parts.length != 3) return;
      final cat = chordCategories.where((c) => c.name == parts[0]).firstOrNull;
      final root = int.tryParse(parts[2]);
      if (cat == null ||
          root == null ||
          root < 0 ||
          root > 11 ||
          !cat.subtypes.any((s) => s.suffix == parts[1])) {
        return;
      }
      if (!mounted) return;
      setState(() {
        _categoryName = parts[0];
        _suffix = parts[1];
        _rootPc = root;
      });
      _browseSelect(root);
    } catch (_) {
      // 读偏好失败不影响浏览。
    }
  }

  Future<void> _saveBrowsePreference() async {
    AppDatabase? db;
    try {
      db = context.read<AppDatabase>();
    } on ProviderNotFoundException {
      return;
    }
    final root = _rootPc;
    if (root == null) return;
    try {
      await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
          key: _browsePrefKey, value: '$_categoryName|$_suffix|$root'));
    } catch (_) {
      // 写偏好失败不影响浏览。
    }
  }

  void _onTuningChanged() {
    // 按逐弦音高判断（RC02）：同一预设被原地改了音高也要重算；只改名
    // 不动用户的浏览位置。
    final midis = _midisOf(_tuning);
    if (listEquals(_lastMidis, midis)) return;
    _lastMidis = midis;
    _audition.stop(_auditionSource); // 旧试听按旧弦音发声，先停掉
    // 浏览模式有选定根音走目录查询；输入模式按最近一次查询重算（解析失败
    // 与调弦无关，不重查）；反查模式只读当前调弦，build 随 watch 自动刷新。
    if (_mode == _ChordMode.browse && _rootPc != null) {
      _query(browseChord(_rootPc!, _suffix));
    } else if (_mode == _ChordMode.input && _lastInput != null) {
      _query(_lastInput!.chord, displayName: _lastInput!.name);
    }
  }

  static List<int> _midisOf(TuningState t) =>
      [for (final n in t.current.strings) n.midi];

  /// 调弦入口：弹出预设选择浮层（与调音器共享全局预设语义）。
  void _showTuningSheet() {
    final mq = MediaQuery.of(context);
    final state = _tuning;
    showDialog(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
          width: (mq.size.width * 0.9).clamp(320.0, 420.0),
          height: (mq.size.height * 0.72).clamp(420.0, 640.0),
          child: PresetSheet(
            state: state,
            onSelect: (t) {
              state.select(t);
              Navigator.pop(dialogContext);
            },
            onCreate: () => showPresetEditor(dialogContext, state),
            onDuplicate: (t) => showPresetEditor(dialogContext, state, base: t),
            onEdit: (t) => showPresetEditor(dialogContext, state, editing: t),
            // 删除确认已三处统一（confirmDeletePreset，2026-12-01）。
            onDelete: (t) => confirmDeletePreset(dialogContext, state, t),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _tuning.removeListener(_onTuningChanged);
    _audition.releaseDevice();
    _audition.stop(_auditionSource);
    if (identical(_audition.onError, _auditionError)) {
      _audition.onError = _previousOnError;
    }
    _input.dispose();
    super.dispose();
  }

  /// 公共查询：ParsedChord → 指法（输入解析与浏览枚举两条路汇于此）。
  void _query(ParsedChord c, {String? displayName}) {
    final state = context.read<TuningState>();
    if (displayName != null) _displayName = displayName;
    _queryRootPc = c.rootPc;
    _voicings = FingeringGenerator(state.current.strings)
        .generate(rootPc: c.rootPc, toneClasses: chordToneClasses(c));
    _error = null;
    _warmFirstVoicing();
    setState(() {});
  }

  void _search() {
    try {
      // 输入模式专属：字符串解析失败要回显错误；浏览路径 suffix 来自
      // 目录恒有效，不经此 try/catch。
      _chordTypeName = null; // 输入名无目录映射，卡片不显中文名
      final c = parseChord(_input.text);
      _lastInput = (chord: c, name: _input.text.trim());
      _query(c, displayName: _input.text.trim());
    } on ArgumentError catch (e) {
      _voicings = [];
      _error = e.message?.toString() ?? '解析失败';
      setState(() {});
    }
  }

  // ---- 浏览模式（设计 §13.1）：三级级联下拉，选定根音即查询 ----

  void _browseSelect(int rootPc) {
    setState(() => _rootPc = rootPc);
    // 名字写回输入框，切回输入模式沿用。
    _input.text = chordDisplayName(rootPc, _suffix);
    _chordTypeName = chordTypeName(_suffix);
    _query(browseChord(rootPc, _suffix),
        displayName: _input.text);
    unawaited(_saveBrowsePreference());
  }

  void _selectSubtype(String suffix) {
    setState(() => _suffix = suffix);
    final root = _rootPc;
    if (root != null) {
      _input.text = chordDisplayName(root, suffix);
      _chordTypeName = chordTypeName(suffix);
      _query(browseChord(root, suffix), displayName: _input.text);
      unawaited(_saveBrowsePreference());
    }
  }

  void _selectCategory(String name) {
    setState(() {
      _categoryName = name;
      // 换大类默认选其第一个子类。
      _suffix = chordCategories
          .firstWhere((c) => c.name == name)
          .subtypes
          .first
          .suffix;
    });
    if (_rootPc != null) _selectSubtype(_suffix);
  }

  // ---- 反查模式（规格 2.4）：点选小指板 → 实时列出最接近的和弦名 ----

  void _setPick(int s, int? fret) {
    setState(() {
      // 新建列表：painter 按 identity 比较 picks 决定重绘。
      final next = List<int?>.of(_picks);
      next[s] = fret;
      _picks = next;
    });
  }

  /// 按法回显（x32010 记法：x 不弹 / 0 空弦 / 数字品位）。
  String get _picksText =>
      [for (final f in _picks) f == null ? 'x' : '$f'].join();

  /// 清空（清单 1.1）：6 弦归"不弹"，结果列表随之回空态。
  void _clearPicks() {
    setState(() => _picks = List<int?>.filled(6, null));
  }

  /// 示例胶囊一键填入按法（V1.4 精修 2）：填完结果区实时出识别结果。
  void _applySample(List<int?> picks) {
    setState(() => _picks = List<int?>.of(picks));
  }

  /// 反查试听（清单 1.1）：按当前点选发声——不弹不响、空弦发空弦音、
  /// 按品发对应品位；与指法卡共用同一试听入口。
  Future<void> _playPicks() async {
    if (_picks.every((f) => f == null)) return; // 全不弹：无声可发
    final state = context.read<TuningState>();
    await _audition.playVoicing(
        source: _auditionSource,
        tuning: state.current.strings,
        frets: _picks,
        mode: PlayMode.strumDown,
        a4: state.a4);
  }

  /// 反查横指板（清单 1.1）：左侧固定列（弦名 + ×/0 切换），右侧
  /// 1–15 品点选网格，1 弦最上、6 弦最下（对齐指板音阶页画法）。
  /// 可用宽 ≥680 铺满；否则横向滚动（每品 ≥38px 触控宽），左列固定
  /// 不随滚动移出。
  Widget _reversePanel(GuitarBarPalette p, {required double boardMaxHeight}) {
    final strings = context.read<TuningState>().current.strings;
    // 矮窗口：指板连同左侧的 ×/0 列整体等比缩小，六根弦都留在画面里，
    // 下方的结果区也还有位置。下限 0.4 保证弦行还点得到。
    final scale = math.min(1.0,
        math.max(0.4, boardMaxHeight / _ReverseFretGeom.height));
    // [child] 按原尺寸排好，再整体缩到 [width] × 指板高 的 [scale] 倍。
    Widget shrink(double width, Widget child) => SizedBox(
          width: width * scale,
          height: _ReverseFretGeom.height * scale,
          child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topLeft,
              child: child),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),
        Container(
          key: const Key('reverse-board'),
          decoration: BoxDecoration(
            color: p.panel,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.controlBorder),
          ),
          padding: const EdgeInsets.all(8),
          child: LayoutBuilder(builder: (context, cons) {
            final avail = cons.maxWidth - _ReverseFretGeom.sideW;
            // 宽屏铺满（每品自然更宽）；窄屏内容宽按"最窄的 15 品也有
            // 38px"推出——不挤压触控、不溢出，靠横向滚动看全。
            final fill = avail >= 680;
            final boardWidth =
                fill ? avail : _ReverseFretGeom.minTouchWidth();
            final board = _reverseBoard(p, boardWidth);
            return Row(children: [
              shrink(_ReverseFretGeom.sideW, _reverseSide(p, strings)),
              Expanded(
                child: fill
                    ? Align(
                        alignment: Alignment.topLeft,
                        child: shrink(boardWidth, board))
                    : SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: shrink(boardWidth, board)),
              ),
            ]);
          }),
        ),
        const SizedBox(height: 8),
        Row(children: [
          // 按法文字占满按钮之外的宽度（Spacer 会平分富余，360 宽下
          // 默认按法 xxxxxx 就被挤成省略号）；15 品全按的数字串最长，
          // 360 宽实测也放得下，省略号只兜底。
          Expanded(
            child: Text('当前按法：$_picksText',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: p.muted)),
          ),
          // 清空只是改界面上的选点；试听走共享试听，引擎不可用时由试听报错。
          FilledButton.tonal(
              key: const Key('rev-clear'),
              onPressed: _clearPicks,
              child: const Text('清空')),
          const SizedBox(width: 8),
          FilledButton.tonal(
              key: const Key('rev-play'),
              onPressed: () => _playPicks(),
              child: const Text('试听')),
        ]),
        const SizedBox(height: 4),
        Text('点品位按弦（再点取消）；点弦名右侧切空弦 / 不弹',
            style: TextStyle(fontSize: 12, color: p.muted)),
      ],
    );
  }

  /// 指板网格：painter 与点选层同一几何（_ReverseFretGeom），整格命中
  /// 好按也好在测试里定点点。
  Widget _reverseBoard(GuitarBarPalette p, double width) {
    final geom = _ReverseFretGeom(width);
    return SizedBox(
      width: width,
      height: _ReverseFretGeom.height,
      child: Stack(children: [
        Positioned.fill(
          child: CustomPaint(
              painter: _ReverseFretBoardPainter(
                  picks: _picks,
                  strings: context.read<TuningState>().current.strings,
                  geom: geom,
                  palette: p)),
        ),
        for (var s = 0; s < 6; s++)
          for (var f = 1; f <= _ReverseFretGeom.maxFret; f++)
            Positioned.fromRect(
              rect: geom.cellRect(s, f),
              child: GestureDetector(
                key: Key('rev-f$s-$f'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _setPick(s, _picks[s] == f ? null : f),
              ),
            ),
      ]),
    );
  }

  /// 左侧固定列：每弦一行——弦名 + ×/0 状态块。点行在 不弹↔空弦 间
  /// 切换；已按品的弦点行取消为不弹。
  Widget _reverseSide(GuitarBarPalette p, List<Note> strings) {
    return SizedBox(
      width: _ReverseFretGeom.sideW,
      height: _ReverseFretGeom.height,
      child: Stack(children: [
        Positioned.fill(
          child: CustomPaint(
              painter: _ReverseSidePainter(
                  // 显示行序（顶=1 弦）：tuning 低→高反转即 1 弦在上。
                  names: [
                    for (final n in strings.reversed) _pcNames[n.pitchClass]
                  ],
                  picks: _picks,
                  palette: p)),
        ),
        for (var s = 0; s < 6; s++)
          Positioned.fromRect(
            rect: Rect.fromLTRB(
                0,
                _ReverseFretGeom.numRowH + (5 - s) * _ReverseFretGeom.stringGap,
                _ReverseFretGeom.sideW,
                _ReverseFretGeom.numRowH +
                    (6 - s) * _ReverseFretGeom.stringGap),
            child: GestureDetector(
              key: Key('rev-open-$s'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _setPick(s, _picks[s] == null ? 0 : null),
            ),
          ),
      ]),
    );
  }

  /// 反查结果点开（2026-12-12 用户需求）：弹窗显示这个和弦的指法卡片，
  /// 与浏览页的卡片同款（可以试听）；点弹窗外面关闭。
  void _showChordCards(ChordMatch m) {
    showChordVoicings(context,
        displayName: m.name,
        typeName: m.qualityName,
        rootPc: m.rootPc,
        suffix: m.suffix,
        audition: _audition);
  }

  /// 反查结果行的组成音提示（V1.4 精修 2）：按和弦内音顺序（音程表
  /// 序）列音名，如 C · E · G。只读展示。
  String _toneNames(ChordMatch m) {
    final c = browseChord(m.rootPc, m.suffix);
    return [for (final i in c.intervals) _pcNames[(m.rootPc + i) % 12]]
        .join(' · ');
  }

  /// 反查结果：最接近的和弦（0 分 = 精确匹配），按当前调弦实时计算。
  Widget _reverseResults(TuningState state, GuitarBarPalette p) {
    if (_picks.every((f) => f == null)) {
      // 空态（V1.4 精修 2）：提示文案下方给两枚一键示例胶囊。
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(
              '在指板上点选弦品，按当前调弦（${state.current.name}）实时反查和弦名',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: p.muted)),
          const SizedBox(height: 12),
          Wrap(spacing: 8, children: [
            _SampleChip(
                label: '试试：开放 C 和弦',
                onTap: () => _applySample(const [null, 3, 2, 0, 1, 0])),
            _SampleChip(
                label: '试试：10 品高把位 G9',
                onTap: () => _applySample(const [null, 10, 9, 10, 10, 10])),
          ]),
        ]),
      );
    }
    final matches = lookupChords(_picks, state.current.strings);
    return ListView.builder(
      itemCount: matches.length,
      itemBuilder: (_, i) {
        final m = matches[i];
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          // 点一条结果 = 弹出这个和弦的指法卡片。
          child: Card(
            color: p.panel,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => _showChordCards(m),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Row(children: [
                  Text(m.name,
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: p.ink)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                        '${m.qualityName} · ${_toneNames(m)}${m.score == 0 ? ' · 精确匹配' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.muted)),
                  ),
                  Icon(Icons.chevron_right, color: p.muted),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 浏览面板：三级级联下拉（大类 → 子类 → 根音），选定根音即查
  /// （结果区复用输入模式）。2026-11-01 走查：chips 三行平铺占屏改下拉。
  List<Widget> _browsePanel(GuitarBarPalette p) {
    final category =
        chordCategories.firstWhere((c) => c.name == _categoryName);
    // 级联子类下拉显示"中文名（后缀示例）"。
    String subLabel(ChordSubtype s) =>
        s.suffix.isEmpty ? s.name : '${s.name}（${s.suffix}）';
    return [
      // 紧凑下拉（V1.4 精修 2，GbarDropdown 见规格书 1.3）：去掉浮动
      // 标签与高边框，直接显示当前选项，内容自适应宽，窄屏折行防溢出。
      Wrap(
        spacing: 12,
        runSpacing: 10,
        children: [
          GbarDropdown<String>(
            key: const Key('chord-cat'),
            value: _categoryName,
            items: [
              for (final cat in chordCategories)
                DropdownMenuItem(value: cat.name, child: Text(cat.name)),
            ],
            onChanged: (v) => _selectCategory(v!),
          ),
          GbarDropdown<String>(
            key: const Key('chord-type'),
            value: _suffix,
            items: [
              for (final sub in category.subtypes)
                DropdownMenuItem(value: sub.suffix, child: Text(subLabel(sub))),
            ],
            onChanged: (v) => _selectSubtype(v!),
          ),
          GbarDropdown<int>(
            key: const Key('chord-root'),
            value: _rootPc,
            hint: const Text('根音'),
            items: [
              for (final e in rootNames.entries)
                DropdownMenuItem(value: e.value, child: Text('根音 ${e.key}')),
            ],
            onChanged: (v) => _browseSelect(v!),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (_rootPc == null)
        Text('选定根音后显示指法（${category.name}共 ${category.subtypes.length} 类 × 12 根音）',
            style: TextStyle(fontSize: 12, color: p.muted)),
      const SizedBox(height: 8),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final state = context.watch<TuningState>();
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(title: const Text('和弦库')),
        body: LayoutBuilder(
          // 矮窗口里反查指板会等比缩小（见 _reversePanel）：指板可用的高度
          // = 页面高度 − 其余固定内容（299）− 结果区至少留 64px。
          builder: (context, cons) => Padding(
            padding: const EdgeInsets.all(24),
            child: Column(children: [
              // 模式切换：输入（乐手）/ 浏览（新手查阅，设计 §13.1）/
              // 反查（点指板找和弦名，规格书 2.4）。
              SegmentedButton<_ChordMode>(
                segments: const [
                  ButtonSegment(value: _ChordMode.input, label: Text('输入')),
                  ButtonSegment(value: _ChordMode.browse, label: Text('浏览')),
                  ButtonSegment(value: _ChordMode.reverse, label: Text('反查')),
                ],
                selected: {_mode},
                // 切模式清结果（2026-11-01 走查：旧模式的指法卡挂在新模式下
                // 误导——输入/浏览的查询语境不同）。
                onSelectionChanged: (s) => setState(() {
                  _mode = s.first;
                  _voicings = [];
                  _error = null;
                  _lastInput = null;
                }),
              ),
              const SizedBox(height: 12),
              // 调弦入口：各模式共用，tap 打开预设浮层（全局预设，与调音器共享）。
              Row(children: [
                IconButton(
                    onPressed: _showTuningSheet,
                    tooltip: '切换调弦预设',
                    icon: const Icon(Icons.tune)),
                Text(state.current.name,
                    style: TextStyle(fontSize: 12, color: palette.muted)),
              ]),
              if (_mode == _ChordMode.input)
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      decoration: const InputDecoration(
                          labelText: '输入和弦名（如 Am7、F#m7b5）'),
                      onSubmitted: (_) => _search(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(onPressed: _search, child: const Text('查询')),
                ]),
              if (_mode == _ChordMode.browse) ..._browsePanel(palette),
              if (_mode == _ChordMode.reverse)
                _reversePanel(palette, boardMaxHeight: cons.maxHeight - 363),
              if (_error != null)
                Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(_error!, style: TextStyle(color: palette.negative))),
              Expanded(
                // 结果区：反查列最接近的和弦名；输入/浏览列指法卡——
                // 宽屏 2–3 列网格、窄屏 1 列（规格书 2.4）。
                child: _mode == _ChordMode.reverse
                    ? _reverseResults(state, palette)
                    : _voicingGrid(palette, state),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  /// 指法结果网格（卡片与反查弹窗、指板音阶页共用同一个组件）。
  Widget _voicingGrid(GuitarBarPalette palette, TuningState state) {
    if (_voicings.isEmpty && _error == null && _mode == _ChordMode.browse) {
      // 空结果：告诉用户能改哪个条件（换根音 / 类型 / 调弦）。
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            '当前调弦（${state.current.name}）下没有生成指法。可换个根音或和弦类型，或换一把调弦预设。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: palette.muted),
          ),
        ),
      );
    }
    return GridView.builder(
      gridDelegate: voicingGridDelegate,
      itemCount: _voicings.length,
      itemBuilder: (_, i) => ChordVoicingCard(
          voicing: _voicings[i],
          index: i,
          displayName: _displayName,
          typeName: _chordTypeName,
          rootPc: _queryRootPc,
          audition: _audition,
          source: _auditionSource),
    );
  }
}

/// 反查空态示例胶囊（V1.4 精修 2）：点一下把示例按法填进指板；悬停
/// 描边与文字转 dataHue（对齐视觉稿 sample-chip），过渡 150ms。
class _SampleChip extends StatefulWidget {
  const _SampleChip({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;
  @override
  State<_SampleChip> createState() => _SampleChipState();
}

class _SampleChipState extends State<_SampleChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      // 透明 Material 只做水波纹载体；胶囊底色描边由 AnimatedContainer 画。
      type: MaterialType.transparency,
      child: InkWell(
        onTap: widget.onTap,
        onHover: (h) => setState(() => _hover = h),
        mouseCursor: SystemMouseCursors.click,
        customBorder: const StadiumBorder(), // 水波纹按胶囊圆角裁剪
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: _hover ? p.dataHue : p.controlBorder)),
          child: Text(widget.label,
              style: TextStyle(fontSize: 12, color: _hover ? p.dataHue : p.ink)),
        ),
      ),
    );
  }
}

/// 反查横指板几何：横向 1–15 品，品距按 12 平均律真实几何递减（与
/// FretboardPage.fretX 同式，2026-11-22 用户定样）；painter 与点选层
/// 共用一份坐标（规格书 2.4）。
class _ReverseFretGeom {
  // 品线全由一个张力长度推出：末品线贴右缘。
  _ReverseFretGeom(double width)
      : scaleLen = width / (1 - math.pow(2, -maxFret / 12));
  static const maxFret = 15;
  static const numRowH = 18.0; // 顶部品号行高（对齐指板音阶页）
  static const stringGap = 34.0; // 弦行距
  static const height = numRowH + stringGap * 6; // 指板总高
  static const sideW = 64.0; // 左侧固定列宽

  final double scaleLen;

  /// 品 f 的品线 x（f=0 = 琴枕，x=0）。
  double fretX(int f) => scaleLen * (1 - math.pow(2, -f / 12));

  /// 品 f 的品格中心 x：品号、珍珠品记、按弦圆点都在这条竖线上。
  double cellX(int f) => (fretX(f - 1) + fretX(f)) / 2;

  /// 弦 s（tuning 索引，0=6 弦）的弦线 y：1 弦（s=5）在最上。
  static double stringY(int s) => numRowH + (5 - s + 0.5) * stringGap;

  /// 品格命中区：整格（弦行 × 品区间）。
  Rect cellRect(int s, int f) => Rect.fromLTRB(
      fretX(f - 1),
      numRowH + (5 - s) * stringGap,
      fretX(f),
      numRowH + (6 - s) * stringGap);

  /// 滚动模式的内容宽：最窄的 15 品也有 38px 触控宽（清单 1.1）。
  static double minTouchWidth() {
    final scaleLen =
        38.0 / (math.pow(2, -maxFret / 12) * (math.pow(2, 1 / 12) - 1));
    return scaleLen * (1 - math.pow(2, -maxFret / 12));
  }
}

class _ReverseFretBoardPainter extends CustomPainter {
  _ReverseFretBoardPainter(
      {required this.picks,
      required this.strings,
      required this.geom,
      required this.palette});
  final List<int?> picks;
  // 当前调弦（低→高）：按弦圆点里标这个音的音名。
  final List<Note> strings;
  final _ReverseFretGeom geom;
  final GuitarBarPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final neck = NeckColors(palette);
    const top = _ReverseFretGeom.numRowH, bottom = _ReverseFretGeom.height;
    const nutHalf = 1.9; // 琴枕线宽 3.8 的一半

    // 1. 指板木色底 + 琴颈上下收边。
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTRB(0, top, size.width, bottom),
            const Radius.circular(4)),
        Paint()..color = neck.bg);
    final edgePaint = Paint()
      ..color = neck.edge
      ..strokeWidth = 1;
    canvas.drawLine(const Offset(0, top), Offset(size.width, top), edgePaint);
    canvas.drawLine(
        const Offset(0, bottom), Offset(size.width, bottom), edgePaint);

    // 2. 珍珠品记（画在琴弦下面；12 品双点）。
    final inlayFill = Paint()..color = neck.inlayFill;
    final inlayRing = Paint()
      ..color = neck.inlayRing
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    final inlayY = top + _ReverseFretGeom.stringGap * 3;
    for (final f in NeckColors.marks) {
      final cx = geom.cellX(f);
      for (final y in f == 12 ? [inlayY - 15, inlayY + 15] : [inlayY]) {
        canvas.drawCircle(Offset(cx, y), 4.5, inlayFill);
        canvas.drawCircle(Offset(cx, y), 4.5, inlayRing);
      }
    }

    // 3. 品丝（1px）与琴枕（粗线；画在指板左缘以内，窄屏横向滚动时不被
    // 裁掉半边）。
    final fretPaint = Paint()
      ..color = neck.fret
      ..strokeWidth = 1;
    for (var f = 1; f <= _ReverseFretGeom.maxFret; f++) {
      final x = geom.fretX(f);
      canvas.drawLine(Offset(x, top), Offset(x, bottom), fretPaint);
    }
    canvas.drawLine(
        const Offset(nutHalf, top),
        const Offset(nutHalf, bottom),
        Paint()
          ..color = palette.ink
          ..strokeWidth = nutHalf * 2);

    // 4. 琴弦：s = 0 是 6 弦（最下、最粗），s = 5 是 1 弦（最上、最细）。
    for (var s = 0; s < 6; s++) {
      canvas.drawLine(
          Offset(0, _ReverseFretGeom.stringY(s)),
          Offset(size.width, _ReverseFretGeom.stringY(s)),
          Paint()
            ..color = neck.string
            ..strokeWidth = 2.35 - s * 0.27);
    }

    // 5. 品号 1–15 全标，都在品格正中——与珍珠品记、按弦圆点上下对齐；
    // 有品记的品加粗。
    for (var f = 1; f <= _ReverseFretGeom.maxFret; f++) {
      final mark = NeckColors.marks.contains(f);
      _centeredText(
          canvas,
          '$f',
          Offset(geom.cellX(f), top / 2),
          fontSize: mark ? 11.5 : 10,
          color: mark ? palette.ink : palette.muted,
          weight: mark ? FontWeight.w700 : FontWeight.w400);
    }

    // 6. 按弦圆点（落在品格中央，琥珀实心，描一圈指板底色把琴弦切开，
    // 点里标音名）；不弹 × / 空弦 0 的状态画在左侧固定列。
    for (var s = 0; s < 6; s++) {
      final f = picks[s];
      if (f == null || f == 0) continue;
      final c = Offset(geom.cellX(f), _ReverseFretGeom.stringY(s));
      canvas.drawCircle(c, 10.5, Paint()..color = palette.dataHue);
      canvas.drawCircle(
          c,
          10.5,
          Paint()
            ..color = neck.bg
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.8);
      _centeredText(canvas, _pcNames[(strings[s].midi + f) % 12], c,
          fontSize: 10, color: neck.onAccent, weight: FontWeight.w700);
    }
  }

  @override
  bool shouldRepaint(_ReverseFretBoardPainter old) =>
      old.picks != picks ||
      old.palette != palette ||
      !listEquals(old.strings, strings);
}

/// 在 [c] 居中画一段文字（指定界面字体，与界面其余文字同一种）。
void _centeredText(Canvas canvas, String text, Offset c,
    {required double fontSize,
    required Color color,
    FontWeight weight = FontWeight.w500}) {
  final tp = TextPainter(
      text: TextSpan(
          text: text,
          style: TextStyle(
              fontFamily: kUiFontFamily,
              fontFamilyFallback: kUiFontFallback,
              fontSize: fontSize,
              color: color,
              fontWeight: weight)),
      textDirection: TextDirection.ltr)
    ..layout();
  tp.paint(canvas, Offset(c.dx - tp.width / 2, c.dy - tp.height / 2));
}

class _ReverseSidePainter extends CustomPainter {
  _ReverseSidePainter(
      {required this.names, required this.picks, required this.palette});
  final List<String> names; // 显示行序（顶=1 弦）
  final List<int?> picks;
  final GuitarBarPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    for (var s = 0; s < 6; s++) {
      final y = _ReverseFretGeom.stringY(s);
      _centeredText(canvas, names[5 - s], Offset(14, y),
          fontSize: 11, color: palette.muted);
      // ×/0 状态块：不弹 ×（negative）/ 空弦 0（positive）/ 按品显示
      // 品号（ink）——点击整行切换（见 _reverseSide）。
      final block = RRect.fromRectAndRadius(
          Rect.fromLTRB(30, y - 12, 58, y + 12), const Radius.circular(10));
      canvas.drawRRect(block, Paint()..color = palette.surface);
      canvas.drawRRect(
          block,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = palette.controlBorder
            ..strokeWidth = 1);
      final f = picks[s];
      _centeredText(
          canvas,
          f == null ? '×' : (f == 0 ? '0' : '$f'),
          Offset(44, y),
          fontSize: 12,
          weight: FontWeight.w600,
          color: f == null
              ? palette.negative
              : (f == 0 ? palette.positive : palette.ink));
    }
  }

  @override
  bool shouldRepaint(_ReverseSidePainter old) =>
      old.picks != picks ||
      old.palette != palette ||
      !listEquals(old.names, names);
}
