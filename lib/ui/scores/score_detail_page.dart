import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../audio/play_metronome.dart';
import '../../audio/sample_bank.dart';
import '../../audio/sample_player.dart';
import '../../audio/score_player.dart';
import '../../audio/score_renderer.dart';
import '../../audio/sound_engine.dart';
import '../../core/music/builtin_tunings.dart';
import '../../core/music/tuning.dart';
import '../../state/theme_settings.dart';
import '../../state/tuning_jump.dart';
import '../../state/tuning_state.dart';
import '../../core/score/score_ir.dart';
import '../../core/score/score_repository.dart';
import '../../data/database.dart' hide TuningPreset;
import '../gbar_background.dart';
import '../theme.dart';
import '../tip_bar.dart';
import 'note_edit_sheet.dart';
import 'play_bar.dart';
import 'play_start.dart';
import 'source_viewer.dart';
import 'tab_view.dart';

/// 曲谱详情（13.4 通道二选一）：GTP = 谱面全屏；图片/PDF = 纯查看器，
/// 历史 IR 数据仍可显示谱面。识谱 UI 已随 AI 通道放弃移除。
class ScoreDetailPage extends StatefulWidget {
  const ScoreDetailPage(
      {super.key,
      required this.scoreId,
      this.repoFactory,
      this.players});
  final int scoreId;

  // widget 测试注入用；null = 走默认 path_provider 路径。
  final ScoreRepository Function()? repoFactory;

  /// 播放器对（采样 / 合成音色），widget 测试注入用；null = 页面自建。
  /// 两个播放器必须由同一个声音引擎驱动。
  final ({SampleScorePlayer sample, ScorePlayer ks})? players;

  @override
  State<ScoreDetailPage> createState() => _ScoreDetailPageState();
}

class _ScoreDetailPageState extends State<ScoreDetailPage> {
  ScoreRepository? _repo;
  Score? _row; // 当前行（标题/irJson）
  ScoreIr? _ir; // 谱面数据（null=无）
  List<File>? _pages;
  bool _writing = false; // 回写串行守卫：防连点两次，第二次基于旧 _ir 覆盖第一次编辑
  late final ScorePlayer _player;
  // 制谱基准 真录钢弦采样路径（构造不触引擎；play 时才预载/调度）。
  late final SteelSampleBank _sampleBank;
  late final SampleScorePlayer _samplePlayer;
  bool _rendering = false; // 渲染忙碌（0.3-1s 真实谱）

  @override
  void initState() {
    super.initState();
    // 构造不触引擎（loadPcm/play 才会），initState 初始化安全。
    // 播放器对可由 widget 测试注入；生产环境不注入，页面自建。
    final injected = widget.players;
    _player = injected?.ks ??
        ScorePlayer(SoundEngine.I, onEnded: _onPlayEnded);
    _sampleBank = SteelSampleBank(SoundEngine.I);
    _samplePlayer = injected?.sample ??
        SampleScorePlayer(SoundEngine.I, _sampleBank, onEnded: _onPlayEnded);
    // 播放头拍位直连（2026-11-24 跟随针重构）：positionSeconds 变化
    // → 线性拍 → _playheadBeat（painter repaint 直连，不走 build）。
    // 两播放器都挂（非活动者 position 恒定，更新无害）。
    _player.positionSeconds.addListener(_syncPlayheadBeat);
    _samplePlayer.positionSeconds.addListener(_syncPlayheadBeat);
    _initRepo();
    // 渐进提速自动档回调（两播放器同接；KS 路径不触发渐进）。
    _samplePlayer.onAutoRate = _showAutoRate;
    _player.onAutoRate = _showAutoRate;
    _loadPlaySettings();
    // 曲谱播放音量（2026-12-08 用户需求：放在曲谱页里随时可调）：设置
    // 存在个人中心的同一份状态里（ThemeSettingsState），播放条上的音量
    // 滑杆读写它；状态一变（滑杆拖动、别处修改）两个播放器立即跟随。
    _theme = context.read<ThemeSettingsState>();
    _theme.addListener(_volumeChanged);
    _applyVolume(_theme.scoreVolume);
  }

  late final ThemeSettingsState _theme;

  /// 曲谱播放音量只作用于曲谱页的声音（音符 + 打点），不影响节拍器页、
  /// 调音器参考音与系统音量。
  void _applyVolume(double v) {
    _samplePlayer.volume = v;
    _player.volume = v;
  }

  /// 音量设置变了（播放条上的滑杆拖动等）：播放器立即跟随，播放条上的
  /// 图标随之刷新。
  void _volumeChanged() {
    if (!mounted) return;
    setState(() => _applyVolume(_theme.scoreVolume));
  }

  void _setVolume(double v) => unawaited(_theme.setScoreVolume(v));

  // —— 播放打点（2026-12-01 跟练；12-07 改三选）——
  // 模式持久化（settings，默认声音+视觉——用户定稿"声音默认开"）；运行
  // 时作用于采样播放器（合成音色降级路径无打点）。播放中切换即时生效。
  TickMode _tickMode = TickMode.full;

  Future<void> _loadPlaySettings() async {
    try {
      final db = context.read<AppDatabase>();
      final tick = await (db.select(db.settings)
            ..where((t) => t.key.equals('playMetronome')))
          .getSingleOrNull();
      // 循环间预备拍（2026-12-02）：设置页的开关（ThemeSettingsState 写入
      // 同一 key）；曲谱页起播时读取——关 = 每次开始播放后只在第一次
      // 回到 A 点时打一小节，之后回 A 直接续播。
      final countIn = await (db.select(db.settings)
            ..where((t) => t.key.equals('countInOnLoops')))
          .getSingleOrNull();
      final corner = await (db.select(db.settings)
            ..where((t) => t.key.equals('playBarCorner')))
          .getSingleOrNull();
      if (!mounted) return;
      setState(() {
        _tickMode = TickMode.fromStorage(tick?.value);
        _samplePlayer.tickMode = _tickMode;
        _samplePlayer.countInOnLoops = countIn?.value != '0';
        _corner = corner?.value == 'left'
            ? PlayBarCorner.left
            : PlayBarCorner.right;
      });
    } catch (_) {
      // settings 读取失败维持默认（声音+视觉、原响度）
    }
  }

  /// 打点按钮：同一个按钮循环切换 关 → 仅视觉 → 声音+视觉（不新增控件）。
  void _toggleTickMode() {
    final next = _tickMode.next;
    setState(() => _tickMode = next);
    unawaited(context
        .read<AppDatabase>()
        .into(context.read<AppDatabase>().settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(
            key: 'playMetronome', value: next.toStorage)));
    // 播放中切换即时生效（视觉关→开重建时间轴；声音关→开预载音源）。
    unawaited(_samplePlayer.setTickMode(next));
  }

  // —— 灵动岛播放条（2026-12-10 重设计）——
  /// 停靠角（左下 / 右下）：换边后写进 settings 记住。
  PlayBarCorner _corner = PlayBarCorner.right;

  /// 工具翼展开态。由页面控制：点谱面空白 / 长按音符时直接收起。
  bool _drawerOpen = false;

  void _setCorner(PlayBarCorner c) {
    setState(() => _corner = c);
    unawaited(context
        .read<AppDatabase>()
        .into(context.read<AppDatabase>().settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(
            key: 'playBarCorner',
            value: c == PlayBarCorner.left ? 'left' : 'right')));
  }

  void _closePlayBarDrawer() {
    if (_drawerOpen) setState(() => _drawerOpen = false);
  }

  /// 播放头拍位（ValueNotifier）：TabView 的播放头 painter repaint 直连。
  final ValueNotifier<double> _playheadBeat = ValueNotifier(0);

  /// 应用内沉浸态（2026-11-30）：pdf/图片查看器单击 → 隐藏顶部标题栏。
  bool _immersive = false;

  /// 秒 → 展开拍 → 线性谱面拍（与旧 builder 同款换算，移出 build）。
  // 播放头显示延迟（2026-11-25 用户实测"指针比播放快"）：轴对齐插桩
  // 实证调度轴同速（gap 恒定零漂移）——超前感来自 soloud 输出链缓冲
  // 延迟（音频实际出声晚于调度时刻 ~80ms，指针实时走）。显示端延迟
  // 补偿（播放器业界做法）：指针读数后移 80ms 与出声对齐。
  static const double _playheadVisualDelay = 0.08;

  /// 秒 → 展开拍 → 线性谱面拍。展开拍一律经 `playBeatAt`（延长记号
  /// 顺延的逆映射在播放器里，2026-11-27）——页面层不再自己 `秒 ÷ 拍长`。
  double _linearBeatAt(double secs) {
    final p = _axisPlayer;
    final playBeat = p.playBeatAt(secs);
    return math.max(
        0.0, p.linearBeatAt(playBeat) ?? playBeat.clamp(0.0, double.infinity));
  }

  void _syncPlayheadBeat() {
    if (_ir == null) return;
    _playheadBeat.value =
        _linearBeatAt(_activePlayer.positionSeconds.value - _playheadVisualDelay);
  }

  /// 渐进自动提速提示（播放器每档触发）。
  void _showAutoRate(double r) {
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(tipBar(Text('渐进提速至 ${r.toStringAsFixed(2)}x'),
            duration: const Duration(seconds: 1)));
    }
  }

  /// 当前生效的播放器：采样播放/暂停中读采样播放器，否则读 KS 播放器
  /// （曲终/停止后回到 KS 播放器的预播放态：position 0、duration 0）。
  ScorePlayback get _activePlayer =>
      (_samplePlayer.playing || _samplePlayer.paused)
          ? _samplePlayer
          : _player;

  /// "播放状态"（渐进提速、当前速度）所属的播放器：正在播放或暂停中的
  /// 那个；都没有（停止态）= 采样播放器——下次起播走它。
  ///
  /// 不能用 [_activePlayer]：停止态它是合成音色播放器，把渐进状态写在
  /// 它上面，起播后采样播放器上的渐进仍是关的（2026-12-03 用户实测
  /// "未播放时打开渐进，点播放后渐进被关闭了"）。
  ScorePlayback get _statePlayer {
    if (_samplePlayer.playing || _samplePlayer.paused) return _samplePlayer;
    if (_player.playing || _player.paused) return _player;
    return _samplePlayer;
  }

  /// 秒 ↔ 拍换算用的播放器（时间轴播放器，2026-11-27）：必须与**将来
  /// 实际发声**的轴同源。播放/暂停中 = 活动播放器（它在响）；停止态 =
  /// 采样播放器（采样优先策略下下次播放走采样，其轴含延长记号顺延，
  /// 且 prepare 已建表）——活动播放器此时是 KS（线性轴），在延长号谱
  /// 上两轴不等价，混用即"停止态插针显示错位、起播偏早"（2026-11-27
  /// 用户实测）。非 6 弦谱采样器无表 → 回落活动播放器（两轴皆线性）。
  ScorePlayback get _axisPlayer {
    final active = _activePlayer;
    if (active.playing || active.paused) return active;
    return _samplePlayer.timelineReady ? _samplePlayer : active;
  }

  // —— AB 循环两点（2026-12-03 起由页面统一保存）——
  // 此前两点分别存在两个播放器上：停止态的"活动播放器"是合成音色播放
  // 器，点记在它上面；而实际起播走采样播放器，上面没有这两点——按钮亮
  // 了但循环不成立（2026-12-02 用户实测）。现在页面是唯一数据源，改动
  // 后同步给两个播放器，起播走哪条路径都生效。
  double? _loopA;
  double? _loopB;
  /// 自上次起播/恢复以来，AB 两点是否被设置或修改过——暂停中的修改要
  /// 让下一次"点播放"从 A 点重新开始循环（见 _togglePlay）。
  bool _loopDirty = false;

  /// 把页面保存的 AB 两点同步到两个播放器。
  void _syncLoopToPlayers() {
    for (final p in [_samplePlayer, _player]) {
      p.loopA = _loopA;
      p.loopB = _loopB;
    }
  }

  /// 停止态的插针位置（秒）：没有插针返回 null。
  ///
  /// 插针只记在**将要起播的采样播放器**的"待起播记忆"里：起播时消费、
  /// 停止时清除、起播失败时清除，不会残留。合成音色播放器是采样失败
  /// 时的兜底，页面会把起播点在它起播后明确传给它，不需要提前记
  /// （12-03 复核探针实锤：提前写进去的记忆无人清除，停止后再点播放
  /// 会从上一次的位置开始）。
  double? get _needleSeconds => _samplePlayer.pendingSeek;

  /// 曲终自动停止：tick 已同步清理播放态，这里只刷新按钮/进度。
  void _onPlayEnded() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _theme.removeListener(_volumeChanged);
    _player.positionSeconds.removeListener(_syncPlayheadBeat);
    _samplePlayer.positionSeconds.removeListener(_syncPlayheadBeat);
    unawaited(_shutdownAudio());
    super.dispose();
  }

  /// 三条路径全 fire-and-forget（2026-11-01 走查"关闭 1s 内"：逐个 await
  /// 的原生释放——尤其 KS 整曲 PCM disposeSource——在主 isolate 排队拖慢
  /// 页面退出/窗口关闭；各自幂等，进程退出 OS 兜底回收）。
  Future<void> _shutdownAudio() async {
    unawaited(_player.stop());
    unawaited(_samplePlayer.stop());
    unawaited(_sampleBank.dispose());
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
      }
      if (!mounted) return;
      setState(() => _repo = repo);
      await _reload();
    } catch (_) {
      // 测试环境无 path_provider 插件：停在加载态。
    }
  }

  /// 页图 + 行 + IR 一并加载（编辑回写后复用）。
  Future<void> _reload() async {
    final repo = _repo;
    if (repo == null) return;
    final row = await repo.getScore(widget.scoreId);
    // 记一次打开：曲谱库的"最近打开"区按它排序（规格书 2.2）。
    if (row != null) await repo.touchOpened(widget.scoreId);
    ScoreIr? ir;
    final raw = row?.irJson;
    if (raw != null) {
      try {
        ir = ScoreIr.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      } catch (_) {
        ir = null; // 坏 IR 按无谱面数据处理
      }
    }
    // 解析器版本升级（2026-11-25）：IR 缓存落后 → 自动重解析（泛音表
    // 等解析修正即时生效，不靠用户重新导入）。手动编辑过的小节
    //（confidence == 1；解析器写的是 0）优先：有编辑的谱不重新解析，
    // 否则编辑结果会被解析结果覆盖；需要新的解析结果时重新导入即可。
    final edited = ir != null &&
        ir.tracks.any((t) => t.measures.any((m) => m.confidence >= 1));
    if (ir != null && !edited && ir.version < irParserVersion) {
      final fresh = await repo.reparseGtp(widget.scoreId);
      if (fresh != null && fresh.version >= ir.version) ir = fresh;
    }
    final pages = repo.files.pagePngs(widget.scoreId);
    if (mounted) {
      // 播放中 _ir 被替换（编辑回写）：立即停播——旧调度/旧 PCM 对不上
      // 新 IR 的拍位（tempo 可能变）。stop 同步段先清句柄，下方 setState
      // 时按钮已回到播放态。
      if (_activePlayer.playing && !identical(_ir, ir)) {
        unawaited(_activePlayer.stop());
      }
      setState(() {
        _row = row;
        _ir = ir;
        _pages = pages;
      });
      // 采样预热（2026-11-08 制谱基准 对照：制谱基准 打开即预渲染，点播放立即出声
      // ——我们点播放才现载采样，首播延迟 1-3s）。后台预载本曲触到的
      // 全部采样，点播放时缓存全命中。
      if (ir != null && ir.tracks.isNotEmpty && ir.tuning.length == 6) {
        unawaited(_sampleBank.preloadFor(ir).catchError((_) {}));
      }
      // 时间轴预建（2026-11-27）：停止态（从未播放过）点音插针 / AB
      // 标记也走与播放同一套秒 ↔ 拍换算（含延长记号顺延）。
      if (ir != null) _samplePlayer.prepare(ir);
    }
  }

  /// 线性小节 [m] 起始四分拍（无展开结构谱的秒换算 fallback：
  /// per-measure 四分拍累计——2026-11-19 X/8 拍号口径统一，与
  /// TabLayout.linearStarts / sample_player.playbackOrderStarts 同源）。
  double _linearMeasureBeat(ScoreIr ir, int m) {
    final ms = ir.tracks.first.measures;
    final global = measureQuarterBeats(ir.timeSignature);
    var acc = 0.0;
    for (var i = 0; i < m && i < ms.length; i++) {
      acc += measureQuarterBeats(ms[i].timeSignature, fallback: global);
    }
    return acc;
  }

  /// 音符点选编辑：弹层确认后回写 IR（confidence=1 人工确认）并刷新。
  Future<void> _editNote(int m, int i, NoteIr n) async {
    final ir = _ir;
    if (ir == null) return;
    // 长按菜单是底部弹层：先收起工具翼，免得两个浮层叠在一起。
    _closePlayBarDrawer();
    // 长按操作菜单（2026-11-19 AB 谱面点选主路径——业界标准：谱面
    // 直接点选区间端点；播头快捷键路径保留在 PlayBar A/B 钮）。
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: const Text('编辑音符'),
            onTap: () => Navigator.pop(ctx, 'edit'),
          ),
          ListTile(
            leading: const Icon(Icons.repeat_outlined),
            title: const Text('设为循环 A 点（起点）'),
            onTap: () => Navigator.pop(ctx, 'a'),
          ),
          ListTile(
            leading: const Icon(Icons.repeat_one_outlined),
            title: const Text('设为循环 B 点（终点）'),
            onTap: () => Navigator.pop(ctx, 'b'),
          ),
        ]),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'a' || action == 'b') {
      // 音符精确秒（与 _playFromNote 同款换算：展开结构取首次遍次）。
      // 秒值经 _axisPlayer（时间轴播放器）——与将来的发声轴同源。
      final axis = _axisPlayer;
      final start = axis.startSecondsForBeat(m, n.beat);
      // 无展开结构 fallback：per-measure 四分拍累计（2026-11-19 X/8
      // 拍号口径统一——分子计拍此前 6/8 秒位 2x）。
      final secs =
          start ??
          (_linearMeasureBeat(ir, m) + n.beat) * 60.0 / ir.tempo;
      // 写页面统一保存的 AB 两点（与 A/B 按钮同一份数据源）。
      if (action == 'a') {
        _loopA = secs;
      } else {
        _loopB = secs;
      }
      _normalizeLoop();
      _syncLoopToPlayers();
      _loopDirty = true;
      setState(() {});
      return;
    }
    if (_repo == null || _writing) return;
    _writing = true;
    try {
      // 时值上限口径（2026-11-19 X/8 统一：四分拍 6/8=3——分子计拍
      // 此前允许写出 2x 超小节时值）。
      final beatsPerBar = measureQuarterBeats(ir.timeSignature).round();
      final result =
          await showNoteEditSheet(context, n, beatsPerBar: beatsPerBar);
      if (result == null || !mounted) return;
      final next = applyNoteEdit(ir, m, i, result);
      try {
        await _repo!.updateIrJson(widget.scoreId, jsonEncode(next.toJson()));
        await _reload();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(tipBar(Text('保存失败：$e')));
        }
      }
    } finally {
      _writing = false;
    }
  }

  /// failed 小节点击：重建为空小节，进入可编辑状态。
  Future<void> _clearMeasure(int m) async {
    final ir = _ir;
    if (ir == null || _repo == null || _writing) return;
    _writing = true;
    try {
      final next = applyMeasureClear(ir, m);
      try {
        await _repo!.updateIrJson(widget.scoreId, jsonEncode(next.toJson()));
        await _reload();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              tipBar(Text('小节已清空；音符补录将在后续版本提供')));
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(tipBar(Text('保存失败：$e')));
        }
      }
    } finally {
      _writing = false;
    }
  }

  /// 信息条调弦文案：IR 调弦与预设比对（音名集合）——内置 20 组 +
  /// **用户自定义预设**（TuningState.custom，2026-12-01 用户实测 bug：
  /// 自定义调弦导入曲谱不匹配——此前只查内置）。命中显示预设名（如
  /// "调弦 Standard"），未命中显示音名；自定义与内置同调弦时内置优先。
  String _tuningLabel(ScoreIr ir, List<TuningPreset> customPresets) {
    final names = [for (final s in ir.tuning) s.toUpperCase()];
    // IR tuning 与 TuningPreset.strings 同为低音弦 → 高音弦序（IR string
    // 1 = 最细高音弦，列表尾），逐一音名比对（大写归一）。
    // 暂存调弦（"-暂存"）不参与：它是调音器页的临时调弦，曲谱左上角
    // 只认真实预设（否则调弦直达后回到曲谱会显示"曲名-暂存"）。
    for (final preset in [...builtinTunings, ...customPresets]) {
      if (preset.name.endsWith(TuningState.stagingSuffix)) continue;
      final presetNames = [
        for (final n in preset.strings) n.name.toUpperCase()
      ];
      if (names.length == presetNames.length) {
        var same = true;
        for (var i = 0; i < names.length; i++) {
          if (names[i] != presetNames[i]) {
            same = false;
            break;
          }
        }
        if (same) return '调弦 ${preset.name}';
      }
    }
    return '调弦 ${ir.tuning.join(' - ')}';
  }

  /// 正在发起跳转（防重入：applyScoreTuning 是异步库操作，快速双击会
  /// 并发跑两轮、产生两条同名暂存——复核发现）。
  bool _jumping = false;

  /// 调弦直达（2026-12-01）：点左上角调弦 → 当前调弦设为曲谱调弦 → 回
  /// 主界面并切到调音器页签。未匹配预设时建 "曲名-暂存"，调音器页据此
  /// 显示「保存调弦」「返回曲谱」。
  Future<void> _jumpToTuner() async {
    final ir = _ir;
    if (ir == null || ir.tuning.isEmpty || _jumping) return;
    _jumping = true;
    try {
      await context.read<TuningState>().applyScoreTuning(ir.title, ir.tuning);
    } catch (_) {
      _jumping = false; // 库操作失败：页面还在，允许重试
      rethrow;
    }
    if (!mounted) return;
    // 成功路径页面即将 pop，_jumping 无需复位。
    context.read<TuningJump>().begin(widget.scoreId);
    // 回主界面；RootPage 监听到会话即切调音器页签。路由栈是
    // [主界面, 曲谱库, 详情页]（曲谱库在工具箱页签里 push 进来）——必须
    // **popUntil 回到第一层**：只 pop 一层会停在曲谱库，它还盖在主界面
    // 上，切了页签也看不见（2026-12-01 用户实测"只是返回到曲谱库"）。
    // 详情页做根路由时（canPop=false）不动。
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.popUntil((route) => route.isFirst);
  }

  /// 播放/暂停切换（走查反馈 ①）：未播放 → 采样优先起播（预载失败降级
  /// 离线 KS 渲染）；在播 → 暂停（采样路径切声部冻结时间轴，PCM 路径
  /// soloud 冻结在暂停点）；暂停中 → 从暂停点继续。
  /// [startAt]：起播位置秒（点音起播/进度条拖动起播用，null=从头）。
  Future<void> _togglePlay({double? startAt}) async {
    final ir = _ir;
    if (ir == null || _rendering) return;
    final active = _activePlayer;
    if (active.paused) {
      // 暂停期间设置（或修改）了 AB 两点：点播放 = 重新开始这段循环——
      // 打一小节预备拍、从 A 点起（2026-12-03 用户确认）。没有改动 AB 的
      // 普通恢复，仍从暂停位置直接继续、不打预备拍。
      final a = _loopA, b = _loopB;
      final restart = _loopDirty && a != null && b != null && b > a;
      _loopDirty = false;
      active.resume(fromLoopStart: restart);
      if (mounted) setState(() {});
      return;
    }
    if (active.playing) {
      active.pause();
      if (mounted) setState(() {});
      return;
    }
    // 从停止态起播：起播点已按"AB 优先"规则取过，之前的 AB 改动到此
    // 消费完毕（之后的普通暂停恢复不应再被当成"刚设置过 AB"）。
    _loopDirty = false;
    setState(() => _rendering = true);
    // 同步渲染会阻塞主 isolate（0.3-1s）：先让 busy 帧（spinner）上屏
    // 再渲染，否则 spinner 与播放态同帧出现、忙碌反馈形同虚设。
    await WidgetsBinding.instance.endOfFrame;
    try {
      // 采样优先：制谱基准 真录钢弦逐音调度；返回 false（预载失败/无可发
      // 音符）降级离线 KS 渲染——"还没有可演奏的音符"提示也由该路径出。
      // startAt 先记入播放器的 pendingSeek（播放器内部 start 时生效）。
      // 起播点（2026-12-03 用户需求：AB 段播放优先级最高）：
      // ① 进度条拖到的位置（用户明确指定）→ ② 已设好 A、B 两点：从 A 点
      // 开始，插针在哪里都不影响 → ③ 插针位置（没有插针则曲谱开头）。
      // 此前只看插针，停止态设好的 AB 不参与起播。
      // 插针位置统一取播放器的待起播记忆（见 _needleSeconds），与设 AB
      // 打点取位用同一份。
      final insert = startAt ??
          playStartSeconds(
              loopA: _loopA, loopB: _loopB, needle: _needleSeconds);
      if (!await _samplePlayer.play(ir, startAt: insert)) {
        // 预载 / 启动输出设备期间页面已关闭（dispose 会停掉采样播放器，
        // play 以 false 返回）：不再降级到合成音色——否则会在已经退出的
        // 页面上重新出声，还会弹出上一次残留的"采样不可用"提示。
        if (!mounted) return;
        // 渲染在主 isolate 直接做（0.3-1s）：忙碌态由 _rendering 承担；
        // M5 变速重渲染时再 Isolate.run（Task 15 备案）。
        // 降级原因可见化（2026-11-23）：静默降级让「渐进不生效」类问题
        // 无从排查（用户实证）——原因一次性提示（缺失采样文件名等）。
        final reason = _samplePlayer.lastFailReason;
        if (mounted && reason != null) {
          ScaffoldMessenger.of(context).showSnackBar(tipBar(
              Text('采样音色不可用（$reason），已切换合成音色'),
              duration: const Duration(seconds: 3)));
        }
        final rendered = renderScore(ir);
        if (rendered.seconds == 0) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                tipBar(Text('这份谱还没有可演奏的音符')));
          }
          return;
        }
        await _player.load(rendered);
        if (!mounted) {
          // 加载期间页面已关闭：不在退出的页面上出声，并释放刚装载的
          // 合成音色。
          await _player.stop();
          return;
        }
        // KS 路径：start 后立即定位到起播点（AB 优先，否则插针/曲首）。
        await _player.start();
        await _player.seekToSecond(insert);
      }
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(tipBar(Text('播放失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _rendering = false);
    }
  }

  /// 点击音符：从此音起播（2026-11-01 走查需求）。播放/暂停中即时跳转，
  /// 未播放则记起点起播；编辑入口移至长按（TabView.onNoteLongPress）。
  /// 反复结构谱：起播点映射到展开轴（该小节首次出现的遍次）。
  Future<void> _playFromNote(int m, int i, NoteIr n) async {
    final ir = _ir;
    if (ir == null || _rendering) return;
    // 线性谱面拍位（无展开结构 fallback 用；per-measure 四分拍累计
    // ——2026-11-19 X/8 拍号口径统一）。
    final linearBeat = _linearMeasureBeat(ir, m) + n.beat;
    final seconds = linearBeat * 60.0 / ir.tempo;
    final active = _activePlayer;
    // 精确定位到点击音符（2026-11-03 走查：停止/暂停后点音总是从所在
    // 小节开头播——startSecondsForMeasure 只有小节粒度，丢了小节内
    // 拍位）。展开结构谱：小节首次遍次起点 + 小节内拍偏移；线性谱：
    // 线性秒。**秒值经 _axisPlayer**（与将来实际发声的采样轴同源——
    // 停止态活动播放器是 KS，其线性秒在采样轴上偏早"顺延之和"，
    // 2026-11-27"停止态插针显示错位/起播偏早"根因）。
    final start = _axisPlayer.startSecondsForBeat(m, n.beat);
    // 插针语义（2026-11-25 用户需求）：播放中点击 = 跳转；暂停/停止
    // = **只插针不播**——位置记在播放器的待起播记忆里 + 指针插在该处，
    // 点播放即从此起（起播点与设 AB 打点的取位都读它）。
    // 停止态的插针记在**将要起播的采样播放器**上（此时"活动播放器"是
    // 合成音色那个，记在它上面会与实际起播的播放器对不上）；播放中/
    // 暂停中记在正在响的那个上。
    final target =
        (active.playing || active.paused) ? active : _samplePlayer;
    await target.seekToSecond(start ?? seconds);
    _setPlayheadFromSeconds(start ?? seconds);
    if (mounted) setState(() {});
  }

  /// 秒 → 线性谱面拍直写播放头（插针用：停止态 positionSeconds 不动、
  /// listener 不触发，手动设；播放/暂停态 listener 也会自动同步）。
  void _setPlayheadFromSeconds(double secs) {
    if (_ir == null) return;
    final active = _activePlayer;
    // 输出链补偿（_playheadVisualDelay）只对**正在出声**的播放有意义
    //（soloud 调度时刻 ≠ 出声时刻，11-25 用户实测校准）。停止/暂停中
    // 音频静默、无出声时刻可对齐——插针是纯位置标记，扣了前偏 80ms
    // ≈ 半个十六分音（2026-11-27 用户两轮实测：停止态、暂停态点击
    // "指针靠前一点"；恢复播放后自动跟随带补偿接管，对齐不受影响）。
    final delay = (active.playing && !active.paused)
        ? _playheadVisualDelay
        : 0.0;
    _playheadBeat.value = _linearBeatAt(secs - delay);
  }

  /// 进度条拖动定位（松手回调）：播放/暂停中即时 seek；未播放从该处起播。
  Future<void> _onSeek(double seconds) async {
    final active = _activePlayer;
    if (active.playing || active.paused) {
      await active.seekToSecond(seconds);
    } else {
      await _togglePlay(startAt: seconds);
    }
    if (mounted) setState(() {});
  }

  /// 速度切换（2026-11-11 实时变速终版）：**双路径一律声部级实时变速**
  /// ——采样路径重锚调度轴；KS 路径 setVoiceSpeed（句柄实时变速）。
  /// 均不停播、不重渲染、不 seek（旧 KS"停→重渲→seek"是用户实测
  /// "变速后停止从头播放"的根因：渲染阻塞 0.3-1s + seek 轴错位）。
  /// 采样变速自然变调（制谱基准 采样同此）；KS 声部变速同样变调。
  Future<void> _onRateChanged(double r) async {
    final active = _activePlayer;
    if (identical(active, _samplePlayer)) {
      _samplePlayer.setRate(r);
    } else {
      // KS（含未播放：_handle null 只记 _rate，起播即生效）。
      _player.rate = r;
      // 双播放器速率同步（下次切换路径不用重设）。
      _samplePlayer.rate = r;
    }
    if (mounted) setState(() {});
  }

  /// AB 打点：A=记起点，B=记终点；再点同钮清除。
  /// B < A 时交换（误序容错）。两钮均设 = 循环中。
  /// 取位（2026-12-03）：播放中/暂停中取当前播放位置；停止态没有实时
  /// 位置，取插针位置（没有插针则曲谱开头）——此前停止态恒取到 0。
  void _onLoopA() => _setLoop(isA: true);

  void _onLoopB() => _setLoop(isA: false);

  /// 当前打点应取的位置（秒）。
  double _loopMarkPosition() {
    final active = _activePlayer;
    final live = active.playing || active.paused;
    return loopMarkSeconds(
        playing: live,
        position: active.positionSeconds.value,
        needle: _needleSeconds);
  }

  void _setLoop({required bool isA}) {
    final mark = _loopMarkPosition();
    final nextA = isA ? (_loopA == null ? mark : null) : _loopA;
    final nextB = isA ? _loopB : (_loopB == null ? mark : null);
    // 两点相同成不了循环（如停止态没有插针时连点 A、B，都是曲首）：
    // 不接受这次点按——否则两个按钮都亮着却不循环。
    if (nextA != null && nextB != null && nextA == nextB) return;
    _loopA = nextA;
    _loopB = nextB;
    _commitLoop();
  }

  /// 工具翼的清除钮：A、B 一起清掉（渐进随之关闭）。
  void _clearLoop() {
    _loopA = null;
    _loopB = null;
    _commitLoop();
  }

  /// AB 两点改动后的统一收尾：误序交换、同步到两个播放器；循环被清除
  ///（两点不再成段）时渐进提速一并关闭：渐进依赖 AB 循环，留着它开着
  /// 速度步进器会一直被锁住（12-03 用户实测"关闭 AB 段后没法调整倍速"）。
  /// 速度保持在关闭时的数值。
  void _commitLoop() {
    _normalizeLoop();
    _syncLoopToPlayers();
    if (!(_loopA != null && _loopB != null)) {
      _samplePlayer.progressiveOn = false;
      _player.progressiveOn = false;
    }
    _loopDirty = true;
    setState(() {});
  }

  /// 灵动岛上的回放钮（2026-12-11 用户定）。设好 AB 段 = 回 A 点重新
  /// 开始循环：播放中回到 A；暂停中恢复并从 A 起（含预备拍）；停止态按
  /// AB 优先的起播规则从 A 起播。没设 AB 段 = 整曲从头重新播放：播放中 /
  /// 暂停中都先打一小节预备拍；停止态忽略插针，从曲首起播。
  void _replay() {
    if (_rendering) return;
    final a = _loopA, b = _loopB;
    final abFormed = a != null && b != null && b > a;
    final active = _activePlayer;
    if (active.playing) {
      if (abFormed) {
        if (active.paused) {
          active.resume(fromLoopStart: true);
        } else {
          active.restartLoopFromA();
        }
      } else {
        active.restartFrom(0);
      }
    } else {
      // 停止态：AB 成段时起播规则本身会从 A 起；否则明确从曲首起。
      unawaited(_togglePlay(startAt: abFormed ? null : 0));
    }
    // 播放中 / 暂停中回 A 已经按"AB 改过了"重新从 A 起了一遍：这份"改动
    // 待消费"的标记到此用掉，之后的普通暂停恢复从暂停点继续。
    _loopDirty = false;
    if (mounted) setState(() {});
  }

  /// 误序容错：B < A 时交换。
  void _normalizeLoop() {
    final a = _loopA, b = _loopB;
    if (a != null && b != null && b < a) {
      _loopA = b;
      _loopB = a;
    }
  }

  /// 停止按钮：归零回开头（暂停只是冻结位置，停止才是归零）。
  Future<void> _stopPlay() async {
    await _activePlayer.stop();
    if (mounted) setState(() {});
  }

  /// 打开链接备注（2026-11-03 走查三件套）：系统默认浏览器。
  /// 只放行 http/https 且 host 非空（dsh 复测：`https:foo`/`https://`
  /// 无主机也该拒）；launchUrl 失败除返回 false 外还可能抛
  /// PlatformException（dsh P2-3），一并兜底。
  Future<void> _openNoteUrl() async {
    final url = _row?.noteUrl;
    if (url == null || url.isEmpty) return;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(tipBar(Text('链接无效：$url')));
      }
      return;
    }
    bool launched;
    try {
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e, st) {
      // 全捕获（不用 on Exception）：UnimplementedError 等 Error 子类
      // on Exception 接不住 → 用户实测"点击后没有反应"无任何提示。
      // 编程错误（StateError 等）同时上报 debug 日志（dsh 复测：不能
      // 只降级成 SnackBar 而在调试中消失）；用户看通用文案。
      FlutterError.reportError(FlutterErrorDetails(
          exception: e, stack: st, library: 'score_detail_page',
          context: ErrorDescription('launchUrl')));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            tipBar(Text('无法打开链接（系统未响应）')));
      }
      return;
    }
    if (!launched && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(tipBar(Text('无法打开链接：$url')));
    }
  }

  /// 编辑链接备注（顶部栏按钮 → 对话框输入，留空保存 = 清除）。
  Future<void> _editNoteUrl() async {
    final row = _row;
    final repo = _repo;
    if (row == null || repo == null || !mounted) return;
    final ctrl = TextEditingController(text: row.noteUrl ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('链接备注'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
              labelText: '网址（教学/视频，留空清除）',
              hintText: 'https://…'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    var url = ctrl.text.trim();
    // 注：不在 pop 返回后 dispose（对话框退出动画仍引用它）——同
    // _renameScore 的权衡，正规修法局部 StatefulWidget，此处不引入。
    // 无 scheme 自动补 https://（dsh P2-4：用户输入 "bilibili.com/xxx"
    // 直接入库会打不开）；scheme 判断大小写不敏感（HTTP:// 不得被
    // 二次拼接成 https://HTTP:// 坏链接，dsh 复测 P3）。
    final lower = url.toLowerCase();
    if (url.isNotEmpty &&
        !lower.startsWith('http://') &&
        !lower.startsWith('https://')) {
      url = 'https://$url';
    }
    try {
      await repo.updateNoteUrl(row.id, url.isEmpty ? null : url);
    } catch (e) {
      // 写库失败（锁/盘）可见化，_row 保持旧值不误显新链接。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(tipBar(Text('保存失败：$e')));
      }
      return;
    }
    try {
      final fresh = await repo.getScore(row.id);
      if (mounted) setState(() => _row = fresh);
    } catch (_) {} // 回读失败不影响已写入的结果
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final showPlayBar = _ir != null && !_immersive;
    // 沉浸态（2026-11-30 用户需求"单击应用内全屏"）：隐藏顶部标题栏，
    // 谱面/查看器撑满——不是窗口最大化。仅 pdf/图片源谱查看器单击触发。
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // 曲谱文件名称居中（2026-11-08 用户反馈）。
        appBar: _immersive
            ? null
            : AppBar(
            centerTitle: true,
            // 点标题栏空白也收起工具翼（它不在正文的点击监听范围内）。
            flexibleSpace: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _closePlayBarDrawer),
            title: Text(_row?.title ?? '曲谱'), actions: [
          // 链接备注（2026-11-03 走查三件套）：有链接先显"打开"，编辑钮
          // 常驻（无备注 = 添加图标，有备注 = 编辑图标）。行未加载时隐藏
          //（dsh P3：点了没反应像坏掉）。
          if (_row != null) ...[
            if ((_row?.noteUrl ?? '').isNotEmpty)
              IconButton(
                  tooltip: '打开备注链接',
                  icon: const Icon(Icons.open_in_new, size: 20),
                  onPressed: _openNoteUrl),
            IconButton(
                tooltip: (_row?.noteUrl ?? '').isEmpty ? '添加链接备注' : '编辑链接备注',
                icon: Icon(
                    (_row?.noteUrl ?? '').isEmpty
                        ? Icons.note_add_outlined
                        : Icons.edit_note,
                    size: 22),
                onPressed: _editNoteUrl),
            const SizedBox(width: 8),
          ],
        ]),
        body: (_pages == null)
            ? const Center(child: CircularProgressIndicator())
            : Stack(children: [
                // 谱面 / 查看器。点谱面之外的空白（调弦信息条四周、并排间隙
                // 等）收起工具翼；谱面内部由 TabView.onBlankTap 区分音符与
                // 空白——点音符只插针，不收起。
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _closePlayBarDrawer,
                    child: LayoutBuilder(builder: (ctx, box) {
                    final wide = box.maxWidth >= 900; // 与 root.dart 宽窄阈值一致
                    final isGtp = _row?.sourceType == 'gtp';
                    final viewer = SourceViewer(
                      pagePngs: _pages!,
                      // 单击查看器：工具翼展开着的时候，先只收起工具翼，不
                      // 切换沉浸态（否则一次单击既收起又进全屏）；进入沉浸态
                      // 时工具翼一并收起，不带着它进全屏。
                      onToggleImmersive: () {
                        if (_drawerOpen) {
                          _closePlayBarDrawer();
                          return;
                        }
                        setState(() => _immersive = !_immersive);
                      },
                    );
                    final tabArea = (_ir == null)
                        ? Center(
                            child: Text('谱面数据不可用', style: TextStyle(color: p.muted)))
                        // 调弦/变调夹信息条 + 谱面。宽窄两布局共用此 Column。
                        // 2026-11-08 用户反馈：调弦说明左对齐（原 Column 默认
                        // center 把信息条挤到中间）。
                        : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Padding(
                              // 左缩进 16 与谱面 TabLayout.leftPad 对齐。
                              padding: const EdgeInsets.only(left: 16, bottom: 8),
                              // 调弦直达（2026-12-01）：左上角调弦可点 → 跳到调音器
                              // 照着调弦。当前调弦 = 曲谱调弦（未匹配预设则建
                              // "曲名-暂存"）。热区：整条文字 + 右侧小箭头。
                              child: InkWell(
                                onTap: _jumpToTuner,
                                borderRadius: BorderRadius.circular(6),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(0, 4, 6, 4),
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Text(
                                        '${_tuningLabel(_ir!, context.watch<TuningState>().custom)}'
                                        ' · ${_ir!.tempo.round()} BPM',
                                        // Capo 标注已在谱面第 1 小节上方（capo:N，
                                        // 制谱基准 同位置）——信息条不再重复（2026-11-08）。
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: p.muted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures()
                                            ])),
                                    const SizedBox(width: 2),
                                    Icon(Icons.chevron_right,
                                        size: 14, color: p.muted),
                                  ]),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Builder(builder: (ctx) {
                                // 播放头走 positionListenable（painter repaint
                                // 直连，2026-11-24 重构）——这里只在 setState
                                // 时重建（AB 打点/播放态切换），不再 16ms 一次。
                                // 展开拍位（含反复跳回）→ 线性谱面拍位换算移到
                                // _syncPlayheadBeat（listener，不走 build）；AB
                                // 标记同样经 playBeatAt（延长记号顺延）。
                                // AB 标记读页面统一保存的两点（与按钮/起播同一
                                // 份数据源），同样经 playBeatAt（延长记号顺延）。
                                final p = _axisPlayer;
                                final (loopA, loopB) = (_loopA, _loopB);
                                return TabView(
                                  ir: _ir!,
                                  positionListenable: _playheadBeat,
                                  loopABeats: (
                                    loopA == null
                                        ? null
                                        : p.linearBeatAt(p.playBeatAt(loopA)),
                                    loopB == null
                                        ? null
                                        : p.linearBeatAt(p.playBeatAt(loopB)),
                                  ),
                                  // 播放时谱面自动滚动跟随（走查反馈 ②）。
                                  followPlayhead: true,
                                  // 点击音符=从此起播（2026-11-01 走查）；
                                  // 编辑移到长按。
                                  onNoteTap: _playFromNote,
                                  onNoteLongPress: _editNote,
                                  onFailedTap: _clearMeasure,
                                  // 点谱面空白收起工具翼（点音符不收起）。
                                  onBlankTap: _closePlayBarDrawer,
                                );
                              }),
                            ),
                          ]);
                    if (wide) {
                      // 13.4：GTP 全屏谱面（右侧"没有页图"空态无意义，删除并排）。
                      if (isGtp) return tabArea;
                      // 图片/PDF 纯查看器；有历史 IR 数据则谱面 + 原图并排保留。
                      if (_ir == null || _immersive) return viewer;
                      return Row(children: [
                        Expanded(child: tabArea),
                        SizedBox(width: 360, child: _viewerWithReserve(viewer)),
                      ]);
                    }
                    // 窄屏：GTP 无原图直接谱面；未识谱（图片谱）只出查看器；
                    // 有 IR 的图片谱 Tab 切换（谱面/原图）。
                    if (isGtp) return tabArea;
                    if (_ir == null || _immersive) return viewer;
                    return DefaultTabController(
                      length: 2,
                      child: Column(children: [
                        TabBar(
                          tabs: const [Tab(text: '谱面'), Tab(text: '原图')],
                          labelColor: p.ink,
                          unselectedLabelColor: p.muted,
                          indicatorColor: p.dataHue,
                        ),
                        Expanded(
                          child: TabBarView(children: [tabArea, _viewerWithReserve(viewer)]),
                        ),
                      ]),
                    );
                    }),
                  ),
                ),
                // 灵动岛播放条浮层（有谱面数据、非沉浸态）：贴底进度线 +
                // 角落岛身；工具翼收起时不挡底下的谱面。
                if (showPlayBar)
                  Positioned(
                      left: 0, right: 0, bottom: 0, child: _playBar()),
              ]), // Stack + GbarBackground child 闭合
      ),
    );
  }

  /// 查看器底部留出灵动岛的高度：查看器右下角的页号 / 工具条不能被停在
  /// 右下角的岛身盖住。
  Widget _viewerWithReserve(Widget viewer) =>
      Padding(padding: const EdgeInsets.only(bottom: 60), child: viewer);

  /// 灵动岛播放条（浮在谱面之上，2026-12-10 重设计；取代原 bottomSheet
  /// 底栏）：有谱面数据才显示；进度由 position notifier 50ms 驱动，
  /// playing/paused 态经 setState 切换（_togglePlay/_stopPlay）。
  Widget _playBar() {
    final active = _activePlayer;
    // 停止态：活动播放器是还没装载的合成音色播放器（时长 0）。时长改读
    // 采样播放器（本曲播放过一次之后才有；下次起播就走它），这样进度线
    // 在停止态也能定位。
    final stopped = !active.playing && !active.paused;
    final duration = stopped && _samplePlayer.durationSeconds > 0
        ? _samplePlayer.durationSeconds
        : active.durationSeconds;
    // 停止态的进度头跟着插针走：点音符只是插针，插针就是当前位置。
    final position = stopped
        ? (_needleSeconds ?? 0.0)
        : active.positionSeconds.value;
    return ListenableBuilder(
        listenable: _activePlayer.positionSeconds,
        builder: (ctx, _) => PlayBar(
                playing: _activePlayer.playing,
                paused: _activePlayer.paused,
                positionSeconds: position,
                durationSeconds: duration,
          busy: _rendering,
          onToggle: () => _togglePlay(),
          onStop: _stopPlay,
          onSeek: _onSeek,
          rate: _statePlayer.rate,
          onRateChanged: _onRateChanged,
          loopA: _loopA,
          loopB: _loopB,
          onLoopA: _onLoopA,
          onLoopB: _onLoopB,
          progressiveOn: _statePlayer.progressiveOn,
          onToggleProgressive: () {
            // 渐进状态属于正在播放 / 将要播放的播放器。停止态两个
            // 播放器都设——起播走采样，采样失败时走合成音色，两条
            // 路径都要生效。
            final target = _statePlayer;
            final opening = !target.progressiveOn;
            setState(() {
              target.progressiveOn = opening;
              if (!target.playing && !target.paused) {
                _player.progressiveOn = opening;
                _player.rate = target.rate;
              }
            });
            if (opening && mounted) {
              // 开启反馈：原速开启时播放器自动降 0.75 起步；正在
              // 播放时还会回到 A 点、按新速度打一小节预备拍。
              final fromA = target.playing && !target.paused;
              ScaffoldMessenger.of(context).showSnackBar(tipBar(
                  Text(
                      '渐进提速已开：当前 ${target.rate.toStringAsFixed(2)}x，'
                      '${fromA ? '从 A 点重新开始，' : ''}'
                      '每 3 遍 +5% 到原速自动停'),
                  duration: const Duration(seconds: 2)));
            }
          },
          // 播放打点（2026-12-01 跟练；12-07 改三选）：模式是"下次
          // 播放的偏好"，**恒显示**（12-02 用户实测：未播放时开关
          // 消失不合理）；状态持久化到 settings（默认声音+视觉）。
          tickMode: _tickMode,
          onToggleTickMode: _toggleTickMode,
          // 灯排数据恒传（灯排只读采样播放器）：打点关闭时岛上的槽位
          // 保留为空心圈；合成音色降级路径上采样播放器不推进，灯全灭。
          tickBeat: _samplePlayer.tickBeat,
          tickPerBar: _samplePlayer.tickPerBar,
          volume: _theme.scoreVolume,
          onVolumeChanged: _setVolume,
          corner: _corner,
          onCornerChanged: _setCorner,
          drawerOpen: _drawerOpen,
          onDrawerOpenChanged: (open) => setState(() => _drawerOpen = open),
          onReplay: _replay,
          onClearLoop: _clearLoop,
        ),
      );
  }
}