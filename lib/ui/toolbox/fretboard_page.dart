import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHandle;
import 'package:provider/provider.dart';

import '../../audio/sound_engine.dart';
import '../../audio/synth.dart';
import '../../core/music/chord_catalog.dart';
import '../../core/music/fingering.dart';
import '../../core/music/note.dart';
import '../../core/music/scale.dart';
import '../../state/tuning_state.dart';
import '../gbar_background.dart';
import '../gbar_dropdown.dart';
import '../theme.dart';
import '../tuner/preset_editor.dart';
import '../tuner/preset_sheet.dart';
import 'chord_voicing_card.dart';
import 'neck_colors.dart';

/// 把位范围筛选（规格 2.5）：(显示名, 最低品, 最高品)。
const List<(String, int, int)> _posRanges = [
  ('全部 0–15', 0, 15),
  ('开放把位 0–4', 0, 4),
  ('中把位 4–8', 4, 8),
  ('高把位 8–12', 8, 12),
];

/// 上行走法（清单 1.2）：把位 [posLo, posHi] 内的音阶格按 midi 从低到高
/// 排序，返回每步的 (tuning 弦索引, 品)。同一 midi 在多根弦上重复出现时
/// 只选一个代表格——品位小者优先，品位相同取更细的弦（弦序号更大），
/// 保证同音不双亮。公开供测试核对唯一走法。
List<(int, int)> scaleWalkCells(List<List<int?>> grid, int posLo, int posHi) {
  final best = <int, (int, int)>{};
  for (var s = 0; s < grid.length; s++) {
    final row = grid[s];
    for (var f = posLo; f <= posHi && f < row.length; f++) {
      final m = row[f];
      if (m == null) continue;
      final cur = best[m];
      if (cur == null || f < cur.$2 || (f == cur.$2 && s > cur.$1)) {
        best[m] = (s, f);
      }
    }
  }
  final midis = best.keys.toList()..sort();
  return [for (final m in midis) best[m]!];
}

class FretboardPage extends StatefulWidget {
  const FretboardPage({super.key, this.player});

  /// 测试注入假引擎；null = 真引擎 SoundEngine.I。页面单测不依赖真音频
  /// 设备（注入思路同 metronome_test 的 FakeEngine）。
  final SoundEngine? player;

  @override
  State<FretboardPage> createState() => _FretboardPageState();
}

class _FretboardPageState extends State<FretboardPage>
    with TickerProviderStateMixin {
  int _rootPc = 0; // C（2026-11-23 用户定默认：C 大调）
  ScaleType _scale = ScaleType.major;
  bool _showSolfege = false;
  int _posIdx = 0; // 把位范围（规格 2.5）
  late final SoundEngine _player = widget.player ?? SoundEngine.I;
  bool _ready = false;
  bool _scaleUpRunning = false; // 上行试听进行中（按钮开关态）
  int _stepMs = 380; // 试听步进间隔：慢 520 / 中 380 / 快 250（清单 2.1）
  int? _selectedChordIdx; // 右卡选中的顺阶和弦下标（清单 2.3），null = 未选
  int? _pulsePc; // 音符胶囊脉冲的音级（清单 2.2）：350ms 淡出

  // —— 上行试听的可取消调度（清单 1.2）——
  Timer? _scaleTimer; // 下一音的定时器：取消即掐掉所有未发的步
  int _scaleSession = 0; // 会话版本号：停止/换设置自增，在途异步全部失效
  int _scaleStep = 0; // 步进序号：下一个该发声的音
  List<AudioSource> _scaleSrcs = []; // 已装载音源（停止时统一释放）
  List<SoundHandle> _scaleHandles = []; // 本轮起过的声部（停止时全停——
  // 步进 380ms 而余振 1.2s，任意时刻有 3 个旧声部还响着，只停最新一个
  // 会留延迟余音，违背"≤50ms 全停"验收）
  List<(int, int)> _scaleCells = []; // 走法：每步的 (弦, 品)
  (int, int)? _scaleHiCell; // 当前发声格高亮：响着保持，下一音/停止才换

  // 点击亮环（规格 2.5）：命中格 + 350ms 淡出，播完清掉。
  (int, int)? _ringCell;
  late final AnimationController _ringCtrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 350))
    ..addStatusListener((st) {
      if (st == AnimationStatus.completed && mounted) {
        setState(() {
          _ringCell = null;
          _pulsePc = null; // 音符脉冲与点击亮环共用同一段 350ms 淡出
        });
      }
    });

  // 15 品（与参考站 openguitarchords 一致——真实品距几何下 19 品的高
  // 把位品距 <10px 音名会叠印；2026-11-22 用户定样"样式完全模仿"）。
  static const _frets = 15;
  static const _pcNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

  late final TuningState _tuning;

  @override
  void initState() {
    super.initState();
    // 调弦预设变化（含编辑当前预设）即停试听：装载的音源与走法都是旧
    // 调弦的，继续播会音画错位（清单 1.2 强制停播时机②）。
    _tuning = context.read<TuningState>();
    _tuning.addListener(_onTuningChanged);
    _player.init().then((_) {
      if (mounted) setState(() => _ready = true);
    }).onError((_, _) {});
  }

  void _onTuningChanged() {
    _stopScaleUp();
    // 清单 2.1：换调弦同步清空选中的和弦（指法要按新调弦重算）。
    if (mounted) setState(() => _selectedChordIdx = null);
  }

  @override
  void dispose() {
    _tuning.removeListener(_onTuningChanged);
    // 离页清理（清单 1.2 强制停播时机③）：取消定时器、停声、释放音源。
    // notifyUi 假：dispose 里 setState 非法。
    _stopScaleUp(notifyUi: false);
    _ringCtrl.dispose();
    super.dispose();
  }

  /// 调弦入口（与和弦库同款）：弹出预设选择浮层（全局预设语义）。
  void _showTuningSheet() {
    final mq = MediaQuery.of(context);
    final state = context.read<TuningState>();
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

  Future<void> _tapCell(TuningState state, int stringIdx, int fret) async {
    final midi = state.current.strings[stringIdx].midi + fret;
    if (!_ready) return;
    final src =
        await _player.loadPcm(pluck(Note(midi).frequency(state.a4)));
    _player.play(src);
    Future.delayed(const Duration(seconds: 2),
        () => _player.disposeSource(src)); // 1.2s 音频 + 200ms 余量
  }

  /// 点击亮环（规格 2.5）：标记命中格并重放 350ms 淡出。
  void _showRing(int stringIdx, int fret) {
    setState(() => _ringCell = (stringIdx, fret));
    unawaited(_ringCtrl.forward(from: 0));
  }

  /// 音符脉冲（清单 2.2）：当前把位内同音级的徽章套 350ms 淡出的琥珀环
  /// （与点击亮环共用同一段动画）。
  void _showPulse(int pc) {
    setState(() => _pulsePc = pc);
    unawaited(_ringCtrl.forward(from: 0));
  }

  /// 音符胶囊点听（清单 2.2）：拨响第 4 八度的这个音（midi = 60 + 音级）。
  Future<void> _tapTone(TuningState state, int pc) async {
    if (!_ready) return;
    _showPulse(pc);
    final src = await _player.loadPcm(pluck(Note(60 + pc).frequency(state.a4)));
    _player.play(src);
    Future.delayed(const Duration(seconds: 2),
        () => _player.disposeSource(src)); // 1.2s 音频 + 200ms 余量
  }

  /// 顺阶和弦扫弦（清单 2.3）：和弦库 _playChord 同款——voicingPcm +
  /// loadPcm + play + 按采样长度延时释放。
  Future<void> _strumChord(TuningState state, ChordVoicing v) async {
    final pcm = voicingPcm(state.current.strings, v.frets, PlayMode.strumDown,
        a4: state.a4);
    final src = await _player.loadPcm(pcm);
    _player.play(src);
    unawaited(Future<void>.delayed(Duration(
            milliseconds: (pcm.length / 44100 * 1000).round() + 200))
        .then((_) => _player.disposeSource(src)));
  }

  /// 点选 / 取消一个顺阶和弦（清单 2.3）：选中即取当前调弦的第一种指法
  /// 扫弦试听一遍；指板联动由 build 里的 chordTones 传给画笔。
  void _toggleChord(TuningState state, int idx) {
    setState(() => _selectedChordIdx = _selectedChordIdx == idx ? null : idx);
    final sel = _selectedChordIdx;
    if (sel == null || !_ready) return;
    final c = scaleChords(_rootPc, _scale)[sel];
    final voicings = chordVoicings(state.current.strings, c.rootPc, c.suffix);
    if (voicings.isEmpty) return;
    unawaited(_strumChord(state, voicings.first));
  }

  /// 音阶上行试听（清单 1.2 重做）：按钮为开关。启动时只取当前把位内的
  /// 音阶格生成唯一走法（同音单格），随后可取消步进调度——380ms 一步，
  /// 每步发声并高亮该格。
  void _toggleScaleUp(TuningState state, List<List<int?>> grid) {
    if (_scaleUpRunning) {
      _stopScaleUp(); // 强制停播时机①：再点一次即停
      return;
    }
    if (!_ready) return;
    final range = _posRanges[_posIdx];
    final cells = scaleWalkCells(grid, range.$2, range.$3);
    if (cells.isEmpty) return;
    _scaleUpRunning = true;
    final session = ++_scaleSession;
    _scaleCells = cells;
    _scaleStep = 0;
    setState(() {}); // 按钮切到停止态
    // _loadAndRun 出错时按停止流程收尾并重抛；这里上报给 FlutterError
    // 呈现（不吞掉），页面自身已被收尾流程复位。
    unawaited(
      _loadAndRun(state, session).catchError((Object e, StackTrace st) {
        FlutterError.reportError(FlutterErrorDetails(
            exception: e,
            stack: st,
            library: 'guitarbar',
            context: ErrorDescription('音阶上行试听装载或发声出错')));
      }),
    );
  }

  /// 停止上行试听：取消待发定时器、停掉全部本轮声部、释放已装载音源、
  /// 清高亮、复位运行标记（清单 1.2 全生命周期止音）。重复调用安全。
  /// [notifyUi] 置假用于 dispose：element 已 defunct，setState 非法，
  /// 离页时按钮/高亮复位无需再刷（整棵树都在拆）。
  void _stopScaleUp({bool notifyUi = true}) {
    _scaleSession++; // 会话版本号自增：在途装载与定时器全部失效
    _scaleTimer?.cancel();
    _scaleTimer = null;
    final handles = _scaleHandles;
    _scaleHandles = [];
    for (final h in handles) {
      unawaited(_player.stop(h));
    }
    final srcs = _scaleSrcs;
    _scaleSrcs = [];
    for (final s in srcs) {
      unawaited(_player.disposeSource(s));
    }
    _scaleCells = [];
    _scaleStep = 0;
    _scaleUpRunning = false;
    _scaleHiCell = null;
    if (notifyUi && mounted) {
      setState(() {}); // 按钮复位 + 清高亮
    }
  }

  /// 逐音装载音源后起播。每步异步等待之后都核对会话版本号：版本号不
  /// 等于本轮开始时记下的值（被停止或被新一轮取代）或页面已卸载 → 只
  /// 静默释放本轮已装载的资源并返回，**不碰任何界面状态**——此刻按钮
  /// 与高亮属于当前会话（独立走查修复 1：旧轮的取消分支曾复位运行标
  /// 记，把紧跟着启动的新一轮按钮打回"开始试听"，再点会叠开一轮）。
  /// 装载/发声出错则按停止流程收尾后把异常重抛给上层（修复 2）。
  Future<void> _loadAndRun(TuningState state, int session) async {
    final srcs = <AudioSource>[];
    try {
      for (final (s, f) in _scaleCells) {
        final midi = state.current.strings[s].midi + f;
        final src =
            await _player.loadPcm(pluck(Note(midi).frequency(state.a4)));
        if (session != _scaleSession || !mounted) {
          // 途中被取消/离页：连同本轮已装载的一起释放后返回。
          await _player.disposeSource(src);
          for (final x in srcs) {
            await _player.disposeSource(x);
          }
          return;
        }
        srcs.add(src);
      }
      _scaleSrcs = srcs;
      _tickStep(session);
    } catch (_) {
      // 出错收尾：未登记的音源就地释放；已登记的连同声部/定时器/高亮/
      // 按钮一起交给停止流程。会话已被取代时不碰当前会话的状态，只
      // 清自己的东西。最后重抛——交给上层，不吞掉。
      if (!identical(_scaleSrcs, srcs)) {
        for (final x in srcs) {
          await _player.disposeSource(x);
        }
      }
      if (session == _scaleSession && mounted) {
        _stopScaleUp();
      }
      rethrow;
    }
  }

  /// 一步：发声 + 高亮当前格，排下一音；走完留 1.4s 余振（1.2s 音频 +
  /// 200ms 余量）后收尾。高亮只换 steady 环，不起 350ms 脉冲——动画
  /// 重启在定时器回调里会让帧时间戳倒退（测试框架断言炸裂，且离页收尾
  /// 时打到 defunct element），试听高亮由不淡出的 scaleHiCell 承担。
  void _tickStep(int session) {
    if (session != _scaleSession) return; // 已被停止/新一轮取代
    _scaleHandles.add(_player.play(_scaleSrcs[_scaleStep]));
    final cell = _scaleCells[_scaleStep];
    setState(() => _scaleHiCell = cell);
    _scaleStep++;
    if (_scaleStep < _scaleSrcs.length) {
      // 速度三档（清单 2.1）：每次调度读当前档位，切换从下一步起生效，
      // 进行中的试听不重启。
      _scaleTimer =
          Timer(Duration(milliseconds: _stepMs), () => _tickStep(session));
    } else {
      _scaleTimer = Timer(const Duration(milliseconds: 1400), _stopScaleUp);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<TuningState>();
    final palette = context.palette;
    final grid = fretboardGrid(state.current.strings, _rootPc, _scale, frets: _frets);
    final majorPcs = scalePitchClasses(_rootPc, ScaleType.major);
    final tuning = state.current.strings;
    // 顺阶和弦（清单 2.3）：选中项的组成音集合交给画笔做指板联动。
    final chords = scaleChords(_rootPc, _scale);
    final sel = _selectedChordIdx == null ? null : chords[_selectedChordIdx!];
    final selTones = sel == null
        ? null
        : chordToneClasses(browseChord(sel.rootPc, sel.suffix));
    // 视口（清单 2.1）：高 ≥720 指板舒展到 224；宽 ≥820 卡片并排。
    final mq = MediaQuery.of(context);
    // 尺寸都取清单给定范围的上限：让内容占到窗口高度的七成以上（实测
    // 取下限时只有 68%，底部留白偏多）。
    final boardH = mq.size.height >= 720 ? 224.0 : 186.0;
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: const Text('指板音阶')),
      body: Padding(
        // 水平 0：指板图**横向占满**（2026-11-23 用户澄清——琴颈拉长
        // 是横向；控件行/信息卡各自带水平边距）。窄屏（360）内容超一
        // 屏高，包一层滚动防 RenderFlex 溢出（规格交付标准 3）。
        // 垂直呼吸节奏（清单 2.1）：顶部 16、底部留白 32。
        padding: const EdgeInsets.fromLTRB(0, 20, 0, 32),
        child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // 控件区第一行（2026-12-13 用户要求）：调弦预设单独一行——调弦
          // 入口（与和弦库同款），点图标打开预设浮层（全局预设共享）。
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(
                  onPressed: _showTuningSheet,
                  tooltip: '切换调弦预设',
                  icon: const Icon(Icons.tune)),
              Text(state.current.name,
                  style: TextStyle(fontSize: 12, color: palette.muted)),
            ]),
          ),
          // 两行控件之间只留一点间隔：图标按钮自身上下各带 4px 留白。
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            // 控件区第二行：其余控件。Row → Wrap（规格 2.5）：窄屏自动
            // 折行不再溢出。
            child: Wrap(
              spacing: 12,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                // 根音下拉（统一控件 GbarDropdown，规格 1.3）。
                GbarDropdown<int>(
                  value: _rootPc,
                  items: [
                    for (var pc = 0; pc < 12; pc++)
                      DropdownMenuItem(value: pc, child: Text(_pcNames[pc]))
                  ],
                  // 清单 1.2：切换根音即停试听；清单 2.3：清空选中的和弦。
                  onChanged: (v) {
                    _stopScaleUp();
                    setState(() {
                      _rootPc = v!;
                      _selectedChordIdx = null;
                    });
                  },
                ),
                GbarDropdown<ScaleType>(
                  value: _scale,
                  items: [
                    for (final s in ScaleType.values)
                      DropdownMenuItem(value: s, child: Text(s.label))
                  ],
                  onChanged: (s) {
                    _stopScaleUp();
                    setState(() {
                      _scale = s!;
                      _selectedChordIdx = null;
                    });
                  },
                ),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('音名')),
                    ButtonSegment(value: true, label: Text('唱名')),
                  ],
                  selected: {_showSolfege},
                  onSelectionChanged: (s) {
                    _stopScaleUp();
                    setState(() => _showSolfege = s.first);
                  },
                ),
                // 把位范围筛选（规格 2.5）：把位外淡化。
                GbarDropdown<int>(
                  value: _posIdx,
                  items: [
                    for (var i = 0; i < _posRanges.length; i++)
                      DropdownMenuItem(
                          value: i, child: Text(_posRanges[i].$1))
                  ],
                  onChanged: (v) {
                    _stopScaleUp();
                    setState(() => _posIdx = v!);
                  },
                ),
                // 音阶上行试听（清单 1.2）：开关态——播放中换停止图标、
                // dataHue 色、tooltip"停止试听"，点按立即停。
                IconButton(
                    onPressed: () => _toggleScaleUp(state, grid),
                    tooltip: _scaleUpRunning ? '停止试听' : '音阶上行试听',
                    color: _scaleUpRunning ? palette.dataHue : null,
                    icon: Icon(_scaleUpRunning
                        ? Icons.stop_circle_outlined
                        : Icons.play_circle_outline)),
                // 试听三档（清单 2.1）：慢 520 / 中 380 / 快 250ms；切换
                // 从下一步起生效，进行中的试听不重启。
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 520, label: Text('慢')),
                    ButtonSegment(value: 380, label: Text('中')),
                    ButtonSegment(value: 250, label: Text('快')),
                  ],
                  selected: {_stepMs},
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                      visualDensity:
                          VisualDensity(horizontal: -2, vertical: -2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  onSelectionChanged: (s) => setState(() => _stepMs = s.first),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          // 指板图**横向占满**屏宽（2026-11-23 用户澄清：琴颈拉长是
          // 横向）；高度随视口舒展（清单 2.1）：高 ≥720 用 224（品号行
          // 22、徽章半径 10.2），矮屏保持 186 防溢出。
          SizedBox(
            height: boardH,
            width: double.infinity,
            child: LayoutBuilder(builder: (context, c) {
              return GestureDetector(
                onTapUp: (d) {
                  // 品距几何反查（hitCell 与 painter 同款几何）。
                  final hit = FretboardPainter.hitCell(
                      d.localPosition, _frets, c.maxWidth, c.maxHeight);
                  if (hit != null) {
                    _showRing(hit.$1, hit.$2);
                    unawaited(_tapCell(state, hit.$1, hit.$2));
                  }
                },
                child: CustomPaint(
                  size: Size(c.maxWidth, c.maxHeight),
                  painter: FretboardPainter(
                      grid: grid,
                      frets: _frets,
                      width: c.maxWidth,
                      height: c.maxHeight,
                      showSolfege: _showSolfege,
                      rootPc: _rootPc,
                      majorPcs: majorPcs,
                      stringNames: [
                        for (final n in tuning) _pcNames[n.pitchClass]
                      ],
                      posLo: _posRanges[_posIdx].$2,
                      posHi: _posRanges[_posIdx].$3,
                      chordTones: selTones,
                      chordRootPc: sel?.rootPc,
                      pulsePc: _pulsePc,
                      ringCell: _ringCell,
                      scaleHiCell: _scaleHiCell,
                      ringT: _ringCtrl,
                      palette: palette),
                ),
              );
            }),
          ),
          const SizedBox(height: 24),
          // —— 下方卡片区（清单 2.2 / 2.3）：左卡音阶结构、右卡同调顺
          // 阶和弦；宽 ≥820 左右 1:1 并排等高，窄屏上下堆叠 ——
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            // 双栏断点按**布局宽度**判定（LayoutBuilder）：MediaQuery 的
            // size 在测试/多窗口环境下可能与实际布局宽不一致，布局宽才是
            // 卡片真正分栏的依据。
            child: LayoutBuilder(builder: (context, c) {
              final wide = c.maxWidth >= 820;
              return wide
                  // IntrinsicHeight 给 Row 一个有界高度：页面在滚动视图里
                  // 纵向无界，stretch 直接压上去会把子卡强制成无限高。
                  ? IntrinsicHeight(
                      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                        Expanded(child: _scaleCard(state, palette)),
                        const SizedBox(width: 18),
                        Expanded(
                            child: _chordCard(state, palette, chords, sel)),
                      ]))
                  : Column(children: [
                      _scaleCard(state, palette),
                      const SizedBox(height: 16),
                      _chordCard(state, palette, chords, sel),
                    ]);
            }),
          ),
        ]),
        ),
      ),
      ),
    );
  }

  /// 卡片壳（清单 2.2/2.3）：panel 底 + 1px 描边 + 圆角 12 + 大内边距。
  /// 头部与胶囊一组、底行一组，中间留 14px；宽屏并排等高时底行贴卡片底
  /// （spaceBetween 把余量分进两组之间的空隙，矮屏堆叠时就是固定 14px）。
  Widget _card(GuitarBarPalette p, Key key, Widget head, Widget chips,
      Widget foot) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
      decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border)),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min, children: [
              head,
              const SizedBox(height: 14),
              chips,
            ]),
            const SizedBox(height: 14),
            foot,
          ]),
    );
  }

  /// 左卡：音阶结构（清单 2.2）。顶行"根音 + 音阶名 + 音程模式"；中部
  /// 构成音胶囊（点按拨响第 4 八度的单音并让指板脉冲）；底行音级 / 听感
  /// / 用途合并成一句。
  Widget _scaleCard(TuningState state, GuitarBarPalette p) {
    final rootColor = p.dataHue;
    // 压在 dataHue 填充上的文字按亮度自适应（规格 2.5）。
    final onDataHue =
        p.dataHue.computeLuminance() > 0.45 ? p.ground : Colors.white;
    return _card(
        p,
        const ValueKey('scale-card'),
        Row(children: [
          Text(_pcNames[_rootPc],
              style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: rootColor)),
          Text('${_scale.label}音阶',
              style: TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w600, color: p.ink)),
          // 音程模式占满余宽并右对齐：窄屏自动换行，不把行挤溢出。
          Expanded(
            child: Text(intervalPattern(_scale),
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 12, color: p.muted)),
          ),
        ]),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final pc in scalePitchClasses(_rootPc, _scale))
            _TapChip(
              selected: pc == _rootPc,
              onTap: () => unawaited(_tapTone(state, pc)),
              radius: 18,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              bg: p.surface,
              bgSelected: rootColor,
              child: Text('${degreeName(_rootPc, pc)} ${_pcNames[pc]}',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: pc == _rootPc ? onDataHue : p.ink)),
            ),
        ]),
        Container(
          padding: const EdgeInsets.only(top: 10),
          decoration:
              BoxDecoration(border: Border(top: BorderSide(color: p.border))),
          child: Text(
              '音级 ${degreesOf(_scale)} · ${_scale.feel}——${_scale.usage}',
              style: TextStyle(fontSize: 12, color: p.muted)),
        ));
  }

  /// 右卡：同调顺阶和弦（清单 2.3）。胶囊点选即扫弦试听并联动指板高亮；
  /// 选中后底部给出组成音与"查看指法"入口。
  Widget _chordCard(TuningState state, GuitarBarPalette p,
      List<ScaleChord> chords, ScaleChord? sel) {
    return _card(
        p,
        const ValueKey('chord-card'),
        Row(children: [
          Text(scaleChordTitle(_scale),
              style: TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w600, color: p.ink)),
          Expanded(
            child: Text('点击试听并标记指板内音',
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 12, color: p.muted)),
          ),
        ]),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (var i = 0; i < chords.length; i++)
            _chordChip(p, chords[i],
                selected: i == _selectedChordIdx,
                onTap: () => _toggleChord(state, i)),
        ]),
        _chordFoot(p, sel));
  }

  /// 顺阶和弦胶囊：罗马级数 + 和弦名；选中态 dataHue 描边 + 11% 浅底。
  Widget _chordChip(GuitarBarPalette p, ScaleChord c,
      {required bool selected, required VoidCallback onTap}) {
    return _TapChip(
      selected: selected,
      onTap: onTap,
      radius: 10,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
      bg: p.surface,
      bgSelected: p.dataHue.withValues(alpha: 0.11),
      child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(c.roman,
                style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: selected ? p.dataHue : p.muted)),
            const SizedBox(width: 6),
            Text(chordDisplayName(c.rootPc, c.suffix),
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: selected ? p.dataHue : p.ink)),
          ]),
    );
  }

  /// 右卡底行：未选中给提示；选中给组成音 + "查看指法"（和弦库同款弹窗）。
  Widget _chordFoot(GuitarBarPalette p, ScaleChord? sel) {
    return Container(
      padding: const EdgeInsets.only(top: 10),
      decoration:
          BoxDecoration(border: Border(top: BorderSide(color: p.border))),
      child: Row(children: [
        Expanded(
          child: Text(
              sel == null
                  ? '点选任意和弦试听，上方指板将同步标出它的和弦内音位置'
                  : '已选中 ${sel.roman} ${chordDisplayName(sel.rootPc, sel.suffix)}（组成音 ${[for (final i in browseChord(sel.rootPc, sel.suffix).intervals) _pcNames[(sel.rootPc + i) % 12]].join(' · ')}）',
              style: TextStyle(fontSize: 12, color: p.muted)),
        ),
        if (sel != null)
          TextButton(
              style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 4)),
              onPressed: () => showChordVoicings(context,
                  displayName: chordDisplayName(sel.rootPc, sel.suffix),
                  typeName: chordTypeName(sel.suffix),
                  rootPc: sel.rootPc,
                  suffix: sel.suffix,
                  player: _player,
                  ready: _ready),
              child: Text('查看指法 →',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.dataHue))),
      ]),
    );
  }
}

/// 可点击胶囊（V1.4 精修 1）：裸 GestureDetector 升级为 Material + InkWell
/// ——悬停手型光标、描边悬停反馈、点击水波纹；选中/悬停的底色描边切换
/// 走 150ms AnimatedContainer。圆角与配色沿用调用方原有胶囊，不变外观。
class _TapChip extends StatefulWidget {
  const _TapChip({
    required this.selected,
    required this.onTap,
    required this.radius,
    required this.padding,
    required this.bg,
    required this.bgSelected,
    required this.child,
  });

  final bool selected; // 选中态：dataHue 描边
  final VoidCallback onTap;
  final double radius;
  final EdgeInsetsGeometry padding;
  final Color bg; // 未选中底色
  final Color bgSelected; // 选中底色
  final Widget child;

  @override
  State<_TapChip> createState() => _TapChipState();
}

class _TapChipState extends State<_TapChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      // 透明 Material 只做水波纹载体；胶囊底色描边仍由 AnimatedContainer 画。
      type: MaterialType.transparency,
      child: InkWell(
        onTap: widget.onTap,
        onHover: (h) => setState(() => _hover = h),
        mouseCursor: SystemMouseCursors.click,
        // 水波纹与悬停高亮按胶囊圆角裁剪。
        customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(widget.radius)),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: widget.padding,
          decoration: BoxDecoration(
              color: widget.selected ? widget.bgSelected : widget.bg,
              borderRadius: BorderRadius.circular(widget.radius),
              border: Border.all(
                  color: widget.selected || _hover ? p.dataHue : p.border)),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 指板画笔（公开供测试核对字段与命中几何）。
class FretboardPainter extends CustomPainter {
  FretboardPainter(
      {required this.grid,
      required this.frets,
      required this.width,
      required this.height,
      required this.showSolfege,
      required this.rootPc,
      required this.majorPcs,
      required this.stringNames,
      required this.posLo,
      required this.posHi,
      required this.chordTones,
      required this.chordRootPc,
      required this.pulsePc,
      required this.ringCell,
      required this.scaleHiCell,
      required Animation<double> ringT,
      required this.palette})
      : ringT = ringT,
        super(repaint: ringT); // 亮环动画每帧驱动重绘
  final List<List<int?>> grid;
  final int frets;
  final double width, height;
  final bool showSolfege;
  final int rootPc;
  final List<int> majorPcs;
  final List<String> stringNames; // 弦名标注（当前调弦，6 弦低音在下）
  final int posLo, posHi; // 把位范围（规格 2.5）：范围外淡化

  // —— 顺阶和弦联动（清单 2.3）：chordTones 非 null = 右卡选中了和弦，
  // 把位内的和弦内音保持醒目（根音实心、其余 dataHue 描边），其余收淡
  // 成把位外同款灰调 ——
  final Set<int>? chordTones;
  final int? chordRootPc;

  /// 音符胶囊脉冲（清单 2.2）：套 350ms 淡出琥珀环的音级（null = 无）。
  final int? pulsePc;

  final (int, int)? ringCell; // 点击亮环命中的 (tuning 弦索引, fret)
  final (int, int)? scaleHiCell; // 试听当前发声格（清单 1.2）：响着保持
  final Animation<double> ringT; // 亮环 0→1（1 = 完全淡出）
  final GuitarBarPalette palette;

  // —— 布局（2026-12 第二轮视觉微调，对齐吉他指板）：品距按 12 平均律
  // 真实几何递减；音 = 落在品格中央的不透明圆徽章（根音琥珀实心）；品号
  // 在品格中央、与徽章上下对齐；0 品空弦徽章放在琴枕左侧，弦名在更左
  // 边；琴枕粗线，琴弦从 6 弦到 1 弦由粗到细 ——
  static const _nameColW = 54.0; // 琴枕左侧：弦名 + 空弦徽章
  static const _pcNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

  /// 顶部品号行高（清单 2.1）：指板舒展时（高窗口，指板高 224）用 22，
  /// 矮屏（指板高 186）用 18。绘制与命中反查共用这一个数。
  static double _numRowHOf(double height) => height >= 200 ? 22.0 : 18.0;

  /// 音符圆徽章的半径（清单 2.1：指板舒展时 10.2，矮屏 9.5）。
  static double badgeRadiusOf(double height) => height >= 200 ? 10.2 : 9.5;

  /// 品 f 的品线 x（真实几何：f=0 = 琴枕）。**scaleLen 按 frets 缩放**
  /// ——末品线距右缘 15px（2026-11-23 用户定值：留一点空白 + 整体
  /// 按比例重排——缩放几何自动重布品线）。
  static double fretX(int f, int frets, double width) {
    const rightMargin = 20.0; // 0.5cm ≈ 20 logical px（用户定值 2026-11-23）
    final avail = width - _nameColW - rightMargin;
    final span = 1 - math.pow(2, -frets / 12);
    final scaleLen = avail / span;
    return _nameColW + scaleLen * (1 - math.pow(2, -f / 12));
  }

  /// 品 f 的圆徽章 / 品号所在的 x：f ≥ 1 在品格正中，0 品在琴枕左侧
  ///（徽章画在弦名和琴枕之间，不压琴枕线）。
  static double cellX(int f, int frets, double width) => f == 0
      ? fretX(0, frets, width) - 17
      : (fretX(f - 1, frets, width) + fretX(f, frets, width)) / 2;

  /// 弦 s 的弦线 y（1 弦最上——与曲谱页同惯例）。
  static double stringY(int s, double height) {
    final numRowH = _numRowHOf(height);
    final strH = (height - numRowH) / 6;
    return numRowH + (s + 0.5) * strH;
  }

  /// 命中反查：返回 (tuning 弦索引, fret)，指板右端之外返回 null。
  /// 行映射：显示行 row（0=顶=1 弦）→ tuning 索引 5-row（tuning[0]=6 弦）。
  /// 品位按"落在哪个品格里"判定，与圆徽章同心：琴枕左侧 = 空弦（0 品）。
  static (int, int)? hitCell(Offset pos, int frets, double width, double height) {
    final numRowH = _numRowHOf(height);
    final strH = (height - numRowH) / 6;
    final row = ((pos.dy - numRowH) ~/ strH).clamp(0, 5);
    var f = 0;
    while (f < frets && pos.dx > fretX(f, frets, width)) {
      f++;
    }
    if (f == frets && pos.dx > fretX(frets, frets, width)) return null;
    return (5 - row, f);
  }

  /// 格中心：圆徽章、点击亮环、试听高亮共用这一个位置（弦 s 画在第 5-s
  /// 行）。
  static Offset _cellCenter(
          int s, int f, int frets, double width, double height) =>
      Offset(cellX(f, frets, width), stringY(5 - s, height));

  @override
  void paint(Canvas canvas, Size size) {
    final p = palette;
    final neck = NeckColors(p);
    final width = size.width, height = size.height;
    final numRowH = _numRowHOf(height);
    final badgeR = badgeRadiusOf(height);
    final strH = (height - numRowH) / 6;
    final nutX = fretX(0, frets, width);
    final endX = fretX(frets, frets, width);

    // 1. 指板木色底 + 琴颈上下收边。
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTRB(nutX, numRowH, endX, height),
            const Radius.circular(4)),
        Paint()..color = neck.bg);
    final edgePaint = Paint()
      ..color = neck.edge
      ..strokeWidth = 1;
    canvas.drawLine(Offset(nutX, numRowH), Offset(endX, numRowH), edgePaint);
    canvas.drawLine(Offset(nutX, height), Offset(endX, height), edgePaint);

    // 2. 珍珠品记（画在琴弦下面；12 品双点）。
    final inlayFill = Paint()..color = neck.inlayFill;
    final inlayRing = Paint()
      ..color = neck.inlayRing
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    final inlayY = numRowH + strH * 3;
    for (final f in NeckColors.marks) {
      if (f > frets) continue;
      final cx = cellX(f, frets, width);
      for (final y in f == 12 ? [inlayY - 14, inlayY + 14] : [inlayY]) {
        canvas.drawCircle(Offset(cx, y), 4, inlayFill);
        canvas.drawCircle(Offset(cx, y), 4, inlayRing);
      }
    }

    // 3. 品丝（1px）与琴枕（粗线）。
    final fretPaint = Paint()
      ..color = neck.fret
      ..strokeWidth = 1;
    for (var f = 1; f <= frets; f++) {
      final x = fretX(f, frets, width);
      canvas.drawLine(
          Offset(x, numRowH), Offset(x, height), fretPaint);
    }
    canvas.drawLine(
        Offset(nutX, numRowH),
        Offset(nutX, height),
        Paint()
          ..color = p.ink
          ..strokeWidth = 3.8);

    // 4. 琴弦（上面是 1 弦：从 1 弦到 6 弦由细到粗）+ 左侧弦名。
    for (var row = 0; row < 6; row++) {
      final y = stringY(row, height);
      canvas.drawLine(
          Offset(nutX, y),
          Offset(endX, y),
          Paint()
            ..color = neck.string
            ..strokeWidth = 1.0 + row * 0.24);
      _label(canvas, stringNames[5 - row], Offset(12, y),
          fontSize: 11, color: p.muted);
    }

    // 5. 品号（品格正中，与下面的圆徽章上下对齐；有品记的品加粗）。
    for (var f = 1; f <= frets; f++) {
      final mark = NeckColors.marks.contains(f);
      _label(canvas, '$f', Offset(cellX(f, frets, width), numRowH / 2),
          fontSize: 10.5,
          color: mark ? p.ink : p.muted,
          weight: mark ? FontWeight.w700 : FontWeight.w500);
    }

    // 6. 音符圆徽章。**弦序映射**：tuning[0] = 6 弦画在最下，1 弦在最上。
    // t = 亮环进度：点击亮环与音符脉冲共用（不判 t>0：ticker 首帧
    // elapsed=0 恰是全亮起点，判掉会漏掉第一帧）。
    final t = ringT.value;
    for (var s = 0; s < 6; s++) {
      for (var f = 0; f <= frets; f++) {
        final midi = grid[s][f];
        if (midi == null) continue;
        final pc = midi % 12;
        final isRoot = pc == rootPc;
        final inPos = f >= posLo && f <= posHi;
        final inChord = chordTones?.contains(pc) ?? false;
        final center = _cellCenter(s, f, frets, width, height);
        // 唱名模式（规格 2.5）：平行大调内的音用唱名；特征音一律显示
        // 带升降号的音级（♭3/♭7/♭5），不中途混回英文音名。
        final label = showSolfege
            ? (majorPcs.contains(pc)
                ? solfege[majorPcs.indexOf(pc)]
                : degreeName(rootPc, pc))
            : _pcNames[pc];
        final (fill, border, ink) = badgeColors(neck,
            isRoot: isRoot,
            inRange: inPos,
            chordLink: chordTones != null,
            chordTone: inChord,
            chordRoot: chordRootPc != null && pc == chordRootPc);
        canvas.drawCircle(center, badgeR, Paint()..color = fill);
        canvas.drawCircle(
            center,
            badgeR,
            Paint()
              ..color = border
              ..style = PaintingStyle.stroke
              ..strokeWidth = chordTones != null && inChord && inPos
                  ? 1.8
                  : (isRoot && inPos ? 1.5 : 1.1));
        _label(canvas, label, center,
            fontSize: 10.5,
            color: ink,
            weight: isRoot ? FontWeight.w700 : FontWeight.w600);
        // 音符脉冲（清单 2.2）：当前把位内同音级的徽章套 350ms 淡出的
        // 琥珀环（与点击亮环同款几何）。
        if (pulsePc != null && pc == pulsePc && inPos) {
          canvas.drawCircle(
              center,
              badgeR + 3 + 3 * t,
              Paint()
                ..color = p.dataHue.withValues(alpha: (1 - t) * 0.85)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2.5);
        }
      }
    }
    // 点击亮环（规格 2.5）：琥珀 dataHue 圆环套在徽章外圈，350ms 淡出。
    // 结束态由状态监听清 ringCell，不会留残环。
    final cell = ringCell;
    if (cell != null) {
      final (s, f) = cell;
      canvas.drawCircle(
          _cellCenter(s, f, frets, width, height),
          badgeR + 3 + 3 * t,
          Paint()
            ..color = p.dataHue.withValues(alpha: (1 - t) * 0.85)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.5);
    }
    // 试听高亮（清单 1.2）：当前发声格的 dataHue 指示环，**不淡出**——
    // 与 350ms 即散的点击脉冲不同，保持到下一音切换或停止。
    final hi = scaleHiCell;
    if (hi != null) {
      final (s, f) = hi;
      canvas.drawCircle(
          _cellCenter(s, f, frets, width, height),
          badgeR + 3.7,
          Paint()
            ..color = p.dataHue.withValues(alpha: 0.85)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.3);
    }
  }

  /// 圆徽章的三层颜色（底、描边、字），全部不透明。把位内：根音琥珀
  /// 实心、其余浅底描边；把位外（规格 2.5 的"淡化"）：灰调，靠颜色本身
  /// 变淡而不是加透明度。[chordLink] 为真表示右卡选中了顺阶和弦（清单
  /// 2.3）：把位内的和弦内音保持醒目——和弦根音琥珀实心、其余和弦音
  /// dataHue 加粗描边——非和弦音收淡成把位外同款灰调；把位外一律照旧。
  static (Color, Color, Color) badgeColors(NeckColors neck,
      {required bool isRoot,
      required bool inRange,
      bool chordLink = false,
      bool chordTone = false,
      bool chordRoot = false}) {
    final p = neck.p;
    // 把位外，或联动时把位内的非和弦音：同款灰调。
    if (!inRange || (chordLink && !chordTone)) {
      return (
        neck.isDark
            ? Color.lerp(neck.bg, p.surface, 0.45)!
            : Color.lerp(neck.bg, p.ground, 0.40)!,
        Color.lerp(neck.bg, p.ink, 0.20)!,
        Color.lerp(neck.bg, p.ink, 0.38)!,
      );
    }
    if (chordLink) {
      if (chordRoot) return (p.dataHue, neck.bg, neck.onAccent);
      return (neck.isDark ? p.activePill : p.surface, p.dataHue, p.ink);
    }
    if (isRoot) return (p.dataHue, neck.bg, neck.onAccent);
    return (
      neck.isDark ? p.activePill : p.surface,
      Color.lerp(neck.bg, p.ink, 0.50)!,
      p.ink,
    );
  }

  /// 在 [pos] 居中画一段文字（自绘的文字也指定界面字体：不指定会落到
  /// 引擎默认字体，与界面其余文字不是同一种）。
  void _label(Canvas canvas, String text, Offset pos,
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
    tp.paint(canvas, Offset(pos.dx - tp.width / 2, pos.dy - tp.height / 2));
  }

  @override
  // 逐项比对（规格 2.5）：状态没变不整帧重绘；亮环进度由 listenable 驱动，
  // 这里再比对值兜底。
  bool shouldRepaint(FretboardPainter old) =>
      !listEquals(old.grid, grid) ||
      old.frets != frets ||
      old.width != width ||
      old.height != height ||
      old.showSolfege != showSolfege ||
      old.rootPc != rootPc ||
      !listEquals(old.majorPcs, majorPcs) ||
      !listEquals(old.stringNames, stringNames) ||
      old.posLo != posLo ||
      old.posHi != posHi ||
      !setEquals(old.chordTones, chordTones) ||
      old.chordRootPc != chordRootPc ||
      old.pulsePc != pulsePc ||
      old.palette != palette ||
      old.ringCell != ringCell ||
      old.scaleHiCell != scaleHiCell ||
      old.ringT.value != ringT.value;
}
