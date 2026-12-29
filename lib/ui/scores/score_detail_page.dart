import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHandle;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:path/path.dart' as p;

import '../../audio/ab_recorder.dart';
import '../../audio/metronome_engine.dart';
import '../../audio/play_metronome.dart';
import '../../audio/sample_bank.dart';
import '../../audio/sample_player.dart';
import '../../audio/score_player.dart';
import '../../audio/score_renderer.dart';
import '../../audio/sound_engine.dart';
import '../../audio/synth.dart' show click;
import '../../core/music/builtin_tunings.dart';
import '../../core/music/tuning.dart';
import '../../state/theme_settings.dart';
import '../../state/shortcut_settings.dart';
import '../../state/tuning_jump.dart';
import '../../state/tuning_state.dart';
import '../../core/score/dark_score_tone.dart';
import '../../core/score/practice_state.dart';
import '../../core/score/score_ir.dart';
import '../../core/score/score_repository.dart';
import '../../data/database.dart' hide TuningPreset;
import '../gbar_background.dart';
import '../gbar_dropdown.dart';
import '../theme.dart';
import '../tip_bar.dart';
import '../top_bar_scroll.dart';
import 'ab_record_session.dart';
import 'image_order_dialog.dart';
import 'note_edit_sheet.dart';
import 'play_bar.dart';
import 'play_start.dart';
import 'rec_panel.dart';
import 'score_filter.dart';
import 'score_tree_drawer.dart';
import 'source_viewer.dart';
import '../tuner/preset_editor.dart';
import '../tuner/preset_sheet.dart';
import 'tab_view.dart';

/// 曲谱详情（13.4 通道二选一）：GTP = 谱面全屏；图片/PDF = 纯查看器，
/// 历史 IR 数据仍可显示谱面。识谱 UI 已随 AI 通道放弃移除。
class ScoreDetailPage extends StatefulWidget {
  const ScoreDetailPage(
      {super.key,
      required this.scoreId,
      this.initialCollectionId,
      this.repoFactory,
      this.players,
      this.metronome,
      this.recorder,
      this.recSound});
  final int scoreId;

  /// 来源合集（2026-12-16 曲单树规格 3.3）：从曲谱库按某合集筛选点入时
  /// 传入，打开曲单树优先展开该合集；null = 展开当前曲所属第一个合集。
  final int? initialCollectionId;

  // widget 测试注入用；null = 走默认 path_provider 路径。
  final ScoreRepository Function()? repoFactory;

  /// 播放器对（采样 / 合成音色），widget 测试注入用；null = 页面自建。
  /// 两个播放器必须由同一个声音引擎驱动。
  final ({SampleScorePlayer sample, ScorePlayer ks})? players;

  /// 本曲节拍器引擎（V1.4 3.3 BPM 胶囊），widget 测试注入用；null = 用
  /// SoundEngine.I 自建（构造不触引擎，loadPcm/play 才会）。
  final MetronomeEngine? metronome;

  /// AB 干录录音器（V1.4 3.1），widget 测试注入用；null = 真录音器
  ///（懒构造，见页内 _rec——真录音器一构造就会异步探录音插件）。
  final AbRecorder? recorder;

  /// 干录回听用的声音引擎（widget 测试注入用；null = SoundEngine.I）。
  final SoundEngine? recSound;

  @override
  State<ScoreDetailPage> createState() => _ScoreDetailPageState();
}

class _ScoreDetailPageState extends State<ScoreDetailPage>
    implements AbRecordHost {
  ScoreRepository? _repo;
  /// 当前展示的曲谱 id（原地切歌后与 widget.scoreId 脱钩，导航栈保持 1 层）。
  late int _currentScoreId;
  Score? _row; // 当前行（标题/irJson）
  ScoreIr? _ir; // 谱面数据（null=无）
  List<File>? _pages;
  bool _writing = false; // 回写串行守卫：防连点两次，第二次基于旧 _ir 覆盖第一次编辑
  late final ScorePlayer _player;
  // 制谱基准 真录钢弦采样路径（构造不触引擎；play 时才预载/调度）。
  late final SteelSampleBank _sampleBank;
  late final SampleScorePlayer _samplePlayer;
  bool _rendering = false; // 渲染忙碌（0.3-1s 真实谱）
  // 快捷键承接焦点（V1.4 3.4）：body 包 CallbackShortcuts + Focus，
  // 输入框 / 对话框拿走焦点时按键自然不落到这里。
  final FocusNode _shortcutFocus = FocusNode(debugLabel: 'score-detail-keys');

  /// 查看器翻页通道（V1.4 3.4：PDF/图片谱方向键翻页）。页序重排后换新
  /// GlobalKey 重建查看器，确保读到重写后的页图。
  GlobalKey<SourceViewerState> _viewerKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _currentScoreId = widget.scoreId;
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
  /// 图标随之刷新。干录静音期间例外：不把新音量套到播放器上（保持静音，
  /// 谱面声音不能漏进录音），只把用户刚设置的值记下来，干录结束后
  /// 恢复成这个最新的值（见 _recSavedVolume）。
  void _volumeChanged() {
    if (!mounted) return;
    if (_recSilentPlaying) {
      setState(() => _recSavedVolume = _theme.scoreVolume);
      return;
    }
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
  /// 干录进行中忽略（M 键也走这里）：干录把打点临时切到声音档让预备拍
  /// 出声，中途改模式会让谱面声音与打点状态错乱。
  void _toggleTickMode() {
    if (_recActive) return;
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

  void _closeRecPanel() {
    if (_recOpen) setState(() => _recOpen = false);
  }

  /// 播放头拍位（ValueNotifier）：TabView 的播放头 painter repaint 直连。
  final ValueNotifier<double> _playheadBeat = ValueNotifier(0);

  /// 应用内沉浸态（2026-11-30）：pdf/图片查看器单击 → 隐藏顶部标题栏。
  bool _immersive = false;

  /// 沉浸态播放条展开态（2026-12-15 用户需求）：默认收成小圆球，点球
  /// 展开为正常播放条；点岛身"收起"钮或退出沉浸回到圆球。
  bool _immersiveBarExpanded = false;

  /// 沉浸态圆球拖拽中的水平位移（相对停靠位，右为正；不拖时为 0）。
  /// 圆球与播放条同一套拖拽逻辑（2026-12-23 用户定）：只在底部横向移动，
  /// 松手吸到左下 / 右下角，不留中间位置。
  double _ballDx = 0;
  bool _ballDragging = false;
  static const double _ballSize = 48;
  static const double _ballMargin = 16;

  /// 圆球在两个停靠角之间的总行程。
  double _ballTravel(Size size, EdgeInsets pad) {
    final left = _ballMargin + pad.left;
    final right = size.width - _ballSize - _ballMargin - pad.right;
    return math.max(1.0, right - left);
  }

  Offset _ballPosition(Size size, EdgeInsets pad) {
    final left = _ballMargin + pad.left;
    final x =
        _corner == PlayBarCorner.left ? left : left + _ballTravel(size, pad);
    return Offset(
        x + _ballDx, size.height - _ballSize - _ballMargin - pad.bottom);
  }

  /// 圆球松手：向内拖过 22% 行程或甩速 >350 换到对侧，否则弹回原侧
  /// （与播放条岛身同一套判定）。
  void _onBallDragEnd(DragEndDetails d, Size size, EdgeInsets pad) {
    final right = _corner == PlayBarCorner.right;
    final inward = right ? -_ballDx : _ballDx;
    final inVel =
        right ? -(d.primaryVelocity ?? 0) : (d.primaryVelocity ?? 0);
    final switchSide = inward > 0.22 * _ballTravel(size, pad) || inVel > 350;
    setState(() {
      _ballDragging = false;
      _ballDx = 0;
    });
    if (switchSide) {
      _setCorner(right ? PlayBarCorner.left : PlayBarCorner.right);
    }
  }

  /// 鼠标悬停 / 按住拖拽播放条浮层（PlayBar 上报）：期间暂停自动缩回。
  bool _barInteracting = false;

  /// 沉浸态展开后 5 秒无操作自动缩回圆球（2026-12-16 规格 3.3）。
  Timer? _immersiveAutoCollapseTimer;
  bool _lastAutoCollapseSafe = false;

  /// 自动缩回的安全条件：沉浸 + 展开 + 未开翼 / 未自录 / 未悬停拖拽。
  bool get _autoCollapseSafe =>
      _immersive &&
      _immersiveBarExpanded &&
      !_drawerOpen &&
      !_recOpen &&
      !_recActive &&
      !_barInteracting;

  void _cancelImmersiveAutoCollapse() {
    _immersiveAutoCollapseTimer?.cancel();
    _immersiveAutoCollapseTimer = null;
  }

  /// 重置 5 秒倒计时（岛内交互 / 调参快捷键唤醒后调用）；不安全则只取消。
  void _resetImmersiveAutoCollapse() {
    _cancelImmersiveAutoCollapse();
    if (!_autoCollapseSafe) return;
    _immersiveAutoCollapseTimer = Timer(const Duration(seconds: 5), () {
      _immersiveAutoCollapseTimer = null;
      if (!mounted || !_autoCollapseSafe) return;
      setState(() => _immersiveBarExpanded = false);
    });
  }

  /// 立即收起回圆球，并同步清工具翼（本次调试结束，下次展开不带残留）。
  void _collapseToBall() {
    _cancelImmersiveAutoCollapse();
    if (!mounted) return;
    setState(() {
      _immersiveBarExpanded = false;
      _drawerOpen = false;
    });
  }

  /// 用户主动滚谱 / 翻查看器 → 沉浸展开态立即缩回圆球（2026-12-16 规格
  /// 3.2）。只认用户输入：滚轮信号（非 Ctrl 缩放）或带 dragDetails 的
  /// 滚动通知；播放头自动跟页（animateTo，dragDetails 为 null）不触发。
  Widget _scoreScrollGuard(Widget child) {
    return Listener(
      onPointerSignal: (e) {
        if (e is! PointerScrollEvent) return;
        if (HardwareKeyboard.instance.isControlPressed) return;
        _collapseOnUserScroll();
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollUpdateNotification && n.dragDetails != null) {
            _collapseOnUserScroll();
          }
          return false;
        },
        child: child,
      ),
    );
  }

  void _collapseOnUserScroll() {
    if (!_immersive || !_immersiveBarExpanded) return;
    if (_drawerOpen || _recOpen || _recActive) return;
    _collapseToBall();
  }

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
      showTip(context, Text('渐进提速至 ${r.toStringAsFixed(2)}x'),
          duration: const Duration(seconds: 1));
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
    _practiceTimer?.cancel();
    _cancelImmersiveAutoCollapse();
    // 参数卡引用清掉（路由随导航树一起拆）。
    _disposeMetaCard();
    // 离开详情页：本曲节拍器自动停止（V1.4 3.3）；现场记忆立即写一次
    //（不等防抖）；干录还在进行先收尾（录音落盘、停播放），回听一并停。
    final rec = _recSession;
    if (rec != null) {
      rec.removeListener(_onRecChanged);
      unawaited(rec.release());
    }
    unawaited(_stopRecPlayback());
    _recCountInTimer?.cancel();
    unawaited(_metro.stop());
    unawaited(_savePracticeNow());
    _shortcutFocus.dispose();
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
      unawaited(_loadScoreTree());
    } catch (_) {
      // 测试环境无 path_provider 插件：停在加载态。
    }
  }

  int _reloadSeq = 0;

  /// 页图 + 行 + IR 一并加载（编辑回写后复用）。
  Future<void> _reload() async {
    final repo = _repo;
    if (repo == null) return;
    final id = _currentScoreId;
    final seq = ++_reloadSeq;
    final row = await repo.getScore(id);
    if (seq != _reloadSeq) return;
    // 记一次打开：曲谱库的"最近打开"区按它排序（规格书 2.2）。
    if (row != null) await repo.touchOpened(id);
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
      final fresh = await repo.reparseGtp(id);
      if (fresh != null && fresh.version >= ir.version) ir = fresh;
    }
    final pages = repo.files.pagePngs(id);
    if (mounted && seq == _reloadSeq && _currentScoreId == id) {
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
      // 练琴现场记忆恢复（V1.4 2.2）：首次加载把上次的倍速 / AB 段 /
      // 插针放回去；超出当前总时长的项丢弃（曲谱可能被重新解析过）。
      // 书签与录音记录原样保留在 _practice 里，随现场记忆一起写回。
      if (_practice == null) {
        final st = PracticeState.fromJson(row?.practiceStateJson);
        _practice = st;
        if (ir != null) {
          final total = _scoreTotalSeconds();
          double? usable(double? v) =>
              (v == null || v < 0 || (total > 0 && v > total)) ? null : v;
          st.lastLoopA = usable(st.lastLoopA);
          st.lastLoopB = usable(st.lastLoopB);
          // 只有设了 AB 段才恢复插针位置；其余场景重开一律从头播、不记
          // 以往位置（2026-12-16 用户定）。倍速是偏好，照常恢复。
          final hasAb = st.lastLoopA != null && st.lastLoopB != null;
          final pos = hasAb ? usable(st.lastPosSeconds) : null;
          st.lastPosSeconds = pos;
          _samplePlayer.rate = st.lastRate;
          _player.rate = st.lastRate;
          if (st.lastLoopA != null || st.lastLoopB != null) {
            _loopA = st.lastLoopA;
            _loopB = st.lastLoopB;
            _normalizeLoop();
            _syncLoopToPlayers();
          }
          if (pos != null) {
            unawaited(_samplePlayer.seekToSecond(pos));
            _setPlayheadFromSeconds(pos);
          }
        }
      }
    }
    if (seq != _reloadSeq) return;
    // 面板在数据就绪前就已展开（快速点击"自录"）：练琴状态与仓库就绪
    // 后补建会话并刷新录音列表。
    if (_recOpen) {
      _ensureRecSession();
      unawaited(_refreshRecList());
    }
    // PDF / 图片谱还没有调弦和速度：后台试一次首页识别预填（V1.4 3.3
    // 第 2 条；图片谱与 PDF 对等，2026-12-15 走查 D8）。异步进行，不
    // 拖慢打开页面；写入后刷新行，胶囊随之出现。
    unawaited(_prefillSheetMetaIfNeeded());
  }

  /// 对"尚未设置调弦和速度"的 PDF / 图片曲谱调用一次仓库预填
  ///（已设置过不触发）。
  Future<void> _prefillSheetMetaIfNeeded() async {
    final repo = _repo;
    final row = _row;
    if (repo == null || row == null) return;
    if (row.sourceType != 'pdf' && row.sourceType != 'image') return;
    if ((row.tuning != null && row.tuning!.isNotEmpty) || row.bpm != null) {
      return;
    }
    try {
      final ok = await repo.tryPrefillSheetMeta(row.id);
      if (!ok || !mounted || _currentScoreId != row.id) return;
      final fresh = await repo.getScore(row.id);
      if (mounted && fresh != null && _currentScoreId == row.id) {
        setState(() => _row = fresh);
      }
    } catch (_) {
      // 识别失败静默留空（导入时已兜底过一次，此处是打开时的补漏）。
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
        await _repo!.updateIrJson(_currentScoreId, jsonEncode(next.toJson()));
        await _reload();
      } catch (e) {
        if (mounted) {
          showTip(context, Text('保存失败：$e'));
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
        await _repo!.updateIrJson(_currentScoreId, jsonEncode(next.toJson()));
        await _reload();
        if (mounted) {
          showTip(context, Text('小节已清空；音符补录将在后续版本提供'));
        }
      } catch (e) {
        if (mounted) {
          showTip(context, Text('保存失败：$e'));
        }
      }
    } finally {
      _writing = false;
    }
  }

  /// 信息条调弦文案：IR 调弦与预设比对（逐弦实际音高）——内置 20 组 +
  /// **用户自定义预设**（TuningState.custom，2026-12-01 用户实测 bug：
  /// 自定义调弦导入曲谱不匹配——此前只查内置）。命中显示预设名（如
  /// "调弦 Standard"），未命中显示音名；自定义与内置同调弦时内置优先。
  String _tuningLabel(ScoreIr ir, List<TuningPreset> customPresets) {
    // IR tuning 与 TuningPreset.strings 同为低音弦 → 高音弦序（IR string
    // 1 = 最细高音弦，列表尾），逐弦按实际音高（MIDI）比对：等音写法算
    // 同（Gb3 与 F#3），八度不同算不同。
    // 暂存调弦（"-暂存"）不参与：它是调音器页的临时调弦，曲谱左上角
    // 只认真实预设（否则调弦直达后回到曲谱会显示"曲名-暂存"）。
    final midis = tuningMidis(ir.tuning);
    if (midis != null) {
      for (final preset in [...builtinTunings, ...customPresets]) {
        if (preset.name.endsWith(TuningState.stagingSuffix)) continue;
        if (presetMatchesMidis(preset.strings, midis)) {
          return '调弦 ${preset.name}';
        }
      }
    }
    return '调弦 ${ir.tuning.join(' - ')}';
  }

  /// 正在发起跳转（防重入：applyScoreTuning 是异步库操作，快速双击会
  /// 并发跑两轮、产生两条同名暂存——复核发现）。
  bool _jumping = false;

  /// 调弦直达（2026-12-01）：点左上角调弦 → 当前调弦设为曲谱调弦 → 回
  /// 主界面并切到调音器页签。未匹配预设时建 "曲名-暂存"，调音器页据此
  /// 显示「保存调弦」「返回曲谱」。GTP 谱用 IR 调弦；PDF/图片谱没有谱面
  /// 数据，用仓库 tuning 列（V1.4 3.3 参数卡"去调音器照着调"同入口）。
  Future<void> _jumpToTuner() async {
    if (_jumping) return;
    final scoreId = _currentScoreId;
    List<String>? notes;
    var title = _row?.title ?? '曲谱';
    final ir = _ir;
    if (ir != null && ir.tuning.isNotEmpty) {
      notes = ir.tuning;
      title = ir.title;
    } else {
      final raw = _row?.tuning;
      if (raw != null && raw.trim().isNotEmpty) {
        notes = [for (final n in raw.split(',')) n.trim()]
            .where((n) => n.isNotEmpty)
            .toList();
      }
    }
    if (notes == null || notes.isEmpty) return;
    // RC01：历史脏数据（不是六根有效音名）不发起跳转，留在原页并提示。
    if (!isSixStringTuning(notes)) {
      showTip(context, const Text('曲谱调弦不是六根有效音名，无法用于调音器'));
      return;
    }
    _jumping = true;
    final tuning = context.read<TuningState>();
    final bool staged;
    try {
      staged = await tuning.applyScoreTuning(title, notes);
    } catch (_) {
      // 数据库操作失败（事务已回滚）：留在原曲谱页，允许重试。
      _jumping = false;
      if (mounted) showTip(context, const Text('进入调音器失败，请重试'));
      return;
    }
    if (!mounted || _currentScoreId != scoreId) {
      // 异步期间页面已退出或已换了曲谱：这次请求不再发起跳转；若是本次
      // 新建的暂存，顺手清掉，避免留下没有会话的暂存。换谱时页面还活着，
      // 必须复位 _jumping，否则新曲谱的「去调音器」会一直被挡。
      _jumping = false;
      if (staged) {
        unawaited(tuning.clearStaging().catchError((Object _) {}));
      }
      return;
    }
    // 成功路径页面即将 pop，_jumping 无需复位。
    context.read<TuningJump>().begin(scoreId);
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
    final gen = _switchGen;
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
      // 干录进行中（含预备拍）暂停 = 先结束这次录音（麦克风不能在
      // 暂停后继续录）；结束流程本身会停掉静音播放，下面的暂停调用
      // 随之成为空操作。
      if (_recActive) await _recSession!.stopRecording();
      active.pause();
      _schedulePracticeSave(); // 暂停：现场记忆记下暂停位置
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
    if (!mounted || gen != _switchGen) return;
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
      final startedSample = await _samplePlayer.play(ir, startAt: insert);
      if (!mounted || gen != _switchGen) {
        // 等设备期间切歌 / 页面关闭：旧曲起播作废，停掉可能已起来的采样。
        if (mounted && identical(_ir, ir)) await _samplePlayer.stop();
        return;
      }
      if (!startedSample) {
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
          showTip(context,
              Text('采样音色不可用（$reason），已切换合成音色'),
              duration: const Duration(seconds: 3));
        }
        final rendered = renderScore(ir);
        if (rendered.seconds == 0) {
          if (mounted) {
            showTip(context, Text('这份谱还没有可演奏的音符'));
          }
          return;
        }
        await _player.load(rendered);
        if (!mounted || gen != _switchGen) {
          // 加载期间页面已关闭 / 切歌：不在旧曲上出声，并释放刚装载的
          // 合成音色。
          await _player.stop();
          return;
        }
        // KS 路径：start 后立即定位到起播点（AB 优先，否则插针/曲首）。
        await _player.start();
        if (!mounted || gen != _switchGen) {
          if (mounted && identical(_ir, ir)) await _player.stop();
          return;
        }
        await _player.seekToSecond(insert);
      }
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted && gen == _switchGen) {
        showTip(context, Text('播放失败：$e'));
      }
    } finally {
      if (mounted && gen == _switchGen) {
        setState(() => _rendering = false);
      }
    }
  }

  /// 点击音符：从此音起播（2026-11-01 走查需求）。播放/暂停中即时跳转，
  /// 未播放则记起点起播；编辑入口移至长按（TabView.onNoteLongPress）。
  /// 反复结构谱：起播点映射到展开轴（该小节首次出现的遍次）。
  Future<void> _playFromNote(int m, int i, NoteIr n) async {
    final ir = _ir;
    if (ir == null || _rendering || _recActive) return;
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
  /// 干录进行中忽略（拖动会改变正在录的播放位置）。
  Future<void> _onSeek(double seconds) async {
    if (_recActive) return;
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
    if (_recActive) return; // 干录进行中忽略：倍速是录音条件的一部分
    final active = _activePlayer;
    if (identical(active, _samplePlayer)) {
      _samplePlayer.setRate(r);
    } else {
      // KS（含未播放：_handle null 只记 _rate，起播即生效）。
      _player.rate = r;
      // 双播放器速率同步（下次切换路径不用重设）。
      _samplePlayer.rate = r;
    }
    _schedulePracticeSave();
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
    // 干录进行中忽略：改 AB 会污染正在录的这段，记录里的 A、B 也要
    // 保持开始录音时的值。
    if (_recActive) return;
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
    if (_recActive) return; // 干录进行中忽略（同 _setLoop）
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
    // 手动改了 AB：书签选中态不再成立（AB 不再等于该书签的段落）。
    _activeBookmark = null;
    _schedulePracticeSave();
    setState(() {});
  }

  /// 灵动岛上的回放钮（2026-12-11 用户定）。设好 AB 段 = 回 A 点重新
  /// 开始循环：播放中回到 A；暂停中恢复并从 A 起（含预备拍）；停止态按
  /// AB 优先的起播规则从 A 起播。没设 AB 段 = 整曲从头重新播放：播放中 /
  /// 暂停中都先打一小节预备拍；停止态忽略插针，从曲首起播。
  void _replay() {
    if (_rendering || _recActive) return; // 干录进行中忽略（会挪播放位置）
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

  // —— 练琴现场记忆（V1.4 2.2）：倍速 / AB / 插针变更后防抖写入本曲
  // practiceStateJson，离开页面立即写一次。书签与现场记忆共用同一份
  // _practice，写回不会互相覆盖；录音记录原样保留。
  PracticeState? _practice;
  Timer? _practiceTimer;

  /// 当前选中的分段书签（点击即高亮；手动改 AB 后取消）。
  String? _activeBookmark;

  /// 半秒防抖：连续改动合并成一次写入。
  void _schedulePracticeSave() {
    if (_practice == null || _repo == null) return;
    _practiceTimer?.cancel();
    _practiceTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_savePracticeNow());
    });
  }

  /// 当前生效的深色护眼档位与柔光亮度：浅色强制原色；深色关全局开关时
  /// 忽略单曲覆盖（不清除已存值）；开启时单曲值 ?? 全局值。
  ({DarkScoreTone tone, double brightness}) _effectiveDarkFilter(
      bool dark) {
    if (!dark) {
      return (
        tone: DarkScoreTone.raw,
        brightness: _theme.darkScoreSoftBrightness
      );
    }
    final st = _practice;
    if (!_theme.allowPerScoreDarkTone) {
      return (
        tone: _theme.darkScoreTone,
        brightness: _theme.darkScoreSoftBrightness
      );
    }
    return (
      tone: DarkScoreTone.tryParse(st?.darkTone) ?? _theme.darkScoreTone,
      brightness: st?.darkSoftBrightness ?? _theme.darkScoreSoftBrightness,
    );
  }

  void _onDarkToneChanged(DarkScoreTone tone) {
    final st = _practice;
    if (st == null) return;
    setState(() => st.darkTone = tone.storage);
    unawaited(_savePracticeNow());
  }

  void _onDarkSoftBrightnessChanged(double v) {
    final st = _practice;
    if (st == null) return;
    setState(() {
      st.darkSoftBrightness =
          v.clamp(darkSoftBrightnessMin, darkSoftBrightnessMax).toDouble();
    });
    _schedulePracticeSave();
  }

  void _resetDarkTone() {
    final st = _practice;
    if (st == null) return;
    setState(() {
      st.darkTone = null;
      st.darkSoftBrightness = null;
    });
    unawaited(_savePracticeNow());
  }

  /// 当前插针 / 播放位置（秒）：播放 / 暂停中取实时位置，停止态取插针。
  double _practicePos() {
    final active = _activePlayer;
    if (active.playing || active.paused) return active.positionSeconds.value;
    return _needleSeconds ?? 0.0;
  }

  /// 原地切歌代际令牌：切歌时自增，已在途的起播 / 干录启动在 await 后
  /// 据此作废，不再把旧曲声音或状态落到新曲上。
  int _switchGen = 0;

  /// 立即把现场记忆写进本曲练琴状态（书签 / 录音记录不动）。
  /// [forState]/[forScoreId] 用于把录音会话收尾时的回调绑定在原曲上；
  /// [posOverride] 用于停播前先取好的位置（停止态取不到插针）。
  Future<void> _savePracticeNow({
    PracticeState? forState,
    int? forScoreId,
    double? posOverride,
  }) async {
    _practiceTimer?.cancel();
    _practiceTimer = null;
    final st = forState ?? _practice;
    final repo = _repo;
    if (st == null || repo == null) return;
    st.lastRate = _statePlayer.rate;
    st.lastLoopA = _loopA;
    st.lastLoopB = _loopB;
    // 没设 AB 段不记位置（2026-12-16 用户定：重开从头播）。
    st.lastPosSeconds = (_loopA != null && _loopB != null)
        ? (posOverride ?? _practicePos())
        : null;
    try {
      await repo.savePracticeState(forScoreId ?? _currentScoreId, st);
    } catch (_) {
      // 写库失败不打断页面（下次变更再试）。
    }
  }

  // —— AB 段干录自检（V1.4 3.1）——
  // 流程控制在 ab_record_session.dart（宿主接口由本页实现）；面板是
  // rec_panel.dart 的 RecPanel，数据经构造参数传入。会话懒创建：真录音
  // 器一构造就会异步探录音插件，不点"自录"不碰它（现有测试零影响）。
  AbRecordSession? _recSession;

  /// 干录录音器（测试注入优先；真录音器懒构造）。
  late final AbRecorder _rec = widget.recorder ?? AbRecorder();

  bool _recOpen = false; // 面板展开态（独立于工具翼）
  bool _recOverlayTick = false; // 回放叠轻打点开关（本次打开页面期间记忆）
  List<PracticeRecording> _recList = const []; // 面板列表（已对照实际文件）

  // 回听：句柄与音源（停止时释放）；叠打点的前瞻调度游标。
  SoundHandle? _recPlayHandle;
  AudioSource? _recPlaySrc;
  String? _recPlayingFile;
  final List<SoundHandle> _overlayVoices = [];
  AudioSource? _overlayDownSrc;
  AudioSource? _overlayTickSrc;
  Timer? _overlayTimer;
  List<(Duration, AudioSource)> _overlayBeats = const [];
  int _overlayPtr = 0;
  Duration? _overlayBase;

  // 静音播放：预备拍窗口；临时改掉的音量 / 打点模式（收尾恢复）。
  bool _recSilentPlaying = false;
  bool _recCountInGate = false;
  Timer? _recCountInTimer;
  double? _recSavedVolume;
  TickMode? _recSavedTickMode;
  bool _recMuted = false;
  // 合成音色干录路径（采样不可用的回退）：窗口结束回调要起播合成
  // 播放器；预备拍打点的声部句柄与音源（收尾释放）。
  // _recSynthFallback 从采样起播失败那一刻置位（装载完成前 _synthRecPending
  // 还没置位，positionSeconds 的预备拍兜底靠它识别合成路径）。
  bool _synthRecPending = false;
  bool _recSynthFallback = false;
  final List<SoundHandle> _recCountInVoices = [];
  AudioSource? _recCountInDownSrc;
  AudioSource? _recCountInTickSrc;

  /// 干录进行中（含预备拍阶段）：暂停 / 改位置 / AB / 倍速 / 打点模式
  /// 都会打断或污染这次录音，一律先收录音或直接忽略。（沉浸全屏不在此
  /// 列：2026-12-15 起沉浸保留播放条，录音可在全屏里继续。）
  bool get _recActive =>
      (_recSession?.phase ?? AbRecordPhase.idle) != AbRecordPhase.idle;

  /// 点"🎙 自录"：展开 / 收起面板；首次展开时创建会话。
  void _toggleRecPanel() {
    setState(() => _recOpen = !_recOpen);
    if (_recOpen) {
      _ensureRecSession();
      unawaited(_refreshRecList());
    }
  }

  /// 干录会话懒创建：练琴状态与仓库就绪才有挂靠对象（面板可先展开，
  /// 数据加载完再补建——见 _reload 尾部）。
  AbRecordSession? _ensureRecSession() {
    if (_recSession != null) return _recSession;
    final st = _practice;
    if (st == null || _repo == null || !mounted) return null;
    final sid = _currentScoreId;
    final s = AbRecordSession(
      host: this,
      recorder: _rec,
      state: st,
      onStateDirty: () {
        // 按会话创建时的曲 id 落盘：切歌后的收尾也不能写到新曲。
        if (mounted) setState(() {});
        unawaited(_savePracticeNow(forState: st, forScoreId: sid));
      },
    );
    s.addListener(_onRecChanged);
    _recSession = s;
    return s;
  }

  void _onRecChanged() {
    if (!mounted) return;
    setState(() {});
    unawaited(_refreshRecList());
  }

  /// 面板列表：练琴状态记录与目录实际文件对照后的可用录音（新到旧）。
  Future<void> _refreshRecList() async {
    final s = _recSession;
    if (s == null) return;
    final sid = _currentScoreId;
    final list = await s.loadRecordings();
    // 等待期间切歌 / 换会话：旧结果不能覆盖新曲列表。
    if (!mounted || !identical(s, _recSession) || sid != _currentScoreId) {
      return;
    }
    setState(() => _recList = list);
  }

  // —— AbRecordHost 实现（流程控制只通过它与页面交互）——

  @override
  double? get loopA => _loopA;

  @override
  double? get loopB => _loopB;

  @override
  String get scoreDir => _repo!.files.dirFor(_currentScoreId).path;

  @override
  String get recordingsDir =>
      p.join(_repo!.files.dirFor(_currentScoreId).path, 'recordings');

  /// 播放头位置（谱面秒）：干录静音播放进行中才有效。预备拍窗口内报
  /// "A 前一点"——采样路径播放器在预备拍期间把位置钉在起播点 A（预备
  /// 拍不占谱面时间轴），合成路径合成播放器尚未起播；两条路径预备拍
  /// 都不报真实位置，会话须等真到 A 才开录音。预备拍窗口结束后从
  /// 当前实际在播放的播放器读（采样 / 合成音色 whichever 在响）；停止 /
  /// 意外结束 = null，会话据此收尾，不留进行中的录音。
  @override
  double? get positionSeconds {
    if (!_recSilentPlaying) return null;
    if (_recCountInGate) {
      // 合成路径：预备拍窗口由墙钟衔接（页面自己打点），窗口结束前
      // 一律"A 之前"。
      if (_recSynthFallback) return (_loopA ?? 0) - 0.01;
      // 采样路径：预备拍是否结束以播放器实际状态为准（正常由
      // onCountInEnding 抢在音乐起播前收口；这里兜底预备拍被取消/
      // 重锚掉的异常态），不再用墙钟估计。
      if (!_samplePlayer.inCountIn) {
        _endRecCountIn();
      } else {
        return (_loopA ?? 0) - 0.01;
      }
    }
    final active = _activePlayer;
    if (!active.playing) return null;
    return active.positionSeconds.value;
  }

  /// 开始干录的静音播放：先停掉回听（回放声会被录进麦克风）与进行中的
  /// 普通播放；摘掉播放器上的 AB 两点（这一次不做循环，到 B 点由流程
  /// 控制停，谱面标记不受影响）；预备拍要听得见——临时把打点切到
  /// 声音+视觉（用户原设置收尾恢复）；从 A 点起播（播放器自带"起播前
  /// 打一小节预备拍"，节律随当前倍速）。谱面声音的静音在预备拍结束时
  /// 做（见 _endRecCountIn），预备拍本身不受影响。
  @override
  Future<void> startSilentPlayback() async {
    final ir = _ir;
    final a = _loopA;
    if (ir == null) throw StateError('没有谱面数据');
    if (a == null) throw StateError('A 点未设置');
    final gen = _switchGen;
    await _stopRecPlayback();
    if (!mounted) return;
    if (gen != _switchGen) return;
    await _stopPlay();
    if (!mounted) return;
    if (gen != _switchGen) return;
    _samplePlayer.loopA = null;
    _samplePlayer.loopB = null;
    _player.loopA = null;
    _player.loopB = null;
    _recSavedVolume = _theme.scoreVolume;
    _recSavedTickMode = _tickMode;
    if (_tickMode != TickMode.full) {
      setState(() => _tickMode = TickMode.full);
      await _samplePlayer.setTickMode(TickMode.full);
      if (!mounted) return;
      if (gen != _switchGen) {
        await _restoreRecAudio();
        return;
      }
    }
    _recSilentPlaying = true;
    _recMuted = false;
    _recSynthFallback = false;
    _recCountInGate = true;
    _recCountInTimer?.cancel();
    _recCountInTimer = null;
    // 采样路径：预备拍何时结束以播放器实际状态为准——播放器在预备拍
    // 收尾（音乐即将起播）时回调，页面在那一刻静音并放开位置闸；
    // positionSeconds 轮询兜底。不再按 A 点小节估墙钟——混合拍号 /
    // 弱起的谱上墙钟与播放器的预备拍不等长，会提前静音或晚开录。
    _samplePlayer.onCountInEnding = _onSampleCountInEnd;
    try {
      final ok = await _samplePlayer.play(ir, startAt: a);
      if (!mounted) return;
      if (gen != _switchGen) {
        if (identical(_ir, ir)) await _samplePlayer.stop();
        await _restoreRecAudio();
        return;
      }
      if (!ok) {
        // 页面已关闭（dispose 会停掉采样播放器，play 以 false 返回）：
        // 不再降级到合成音色——dispose 收尾已恢复现场。
        // 走合成路径：摘掉采样预备拍回调。合成路径没有播放器自带的
        // 预备拍：谱声从现在起就静音（合成播放器尚未起播，位置由
        // _recSynthFallback 报"A 之前"），预备拍打点由页面自己排
        //（_scheduleSynthCountIn），墙钟窗口（= A 点所在小节一整小节）
        // 结束回调起播合成播放器（_endRecCountIn → _beginSynthPlayback）。
        _recSynthFallback = true;
        _samplePlayer.onCountInEnding = null;
        final reason = _samplePlayer.lastFailReason;
        if (reason != null) {
          showTip(context,
              Text('采样音色不可用（$reason），已切换合成音色干录'),
              duration: const Duration(seconds: 3));
        }
        final rendered = renderScore(ir);
        if (rendered.seconds == 0) {
          throw StateError('这份谱还没有可演奏的音符');
        }
        _recMuted = true;
        _applyVolume(0); // 谱声静音（打点声独立排入引擎，不受影响）
        final barSec = _recCountInBarSeconds(ir, a);
        _recCountInTimer = Timer(
            Duration(milliseconds: (barSec * 1000).round()), _endRecCountIn);
        await _scheduleSynthCountIn(ir, a, barSec);
        if (!mounted) return;
        if (gen != _switchGen) {
          await _restoreRecAudio();
          return;
        }
        await _player.load(rendered);
        if (!mounted) return; // dispose 会停播并释放已装载的合成音色
        if (gen != _switchGen) {
          await _player.stop();
          await _restoreRecAudio();
          return;
        }
        _synthRecPending = true;
      }
    } catch (_) {
      await _restoreRecAudio();
      rethrow;
    }
  }

  /// 采样路径预备拍收尾回调（播放器实际状态驱动）：抢在 A 点第一个音
  /// 出声之前静音并放开"预备中"位置闸。合成路径不走这里（回调已摘掉）。
  void _onSampleCountInEnd() {
    if (!_recSilentPlaying || !_recCountInGate || _recSynthFallback) return;
    _endRecCountIn();
  }

  /// A 点所在小节一整小节的秒数（小节级拍号，随当前倍速）。
  double _recCountInBarSeconds(ScoreIr ir, double a) {
    final m = _measureAtSeconds(a);
    final ms = ir.tracks.first.measures;
    final global = measureQuarterBeats(ir.timeSignature);
    final quarters =
        measureQuarterBeats(ms[m].timeSignature, fallback: global);
    return quarters * 60.0 / (ir.tempo * _statePlayer.rate);
  }

  /// 预备拍窗口结束：采样路径在此谱面声音静音（音符 + 打点全压 0，纯
  /// 干录），此后会话轮询到真实播放头 ≥ A 即开录音；合成音色路径谱声
  /// 在回退时就已静音，窗口结束 = 起播合成播放器（gate 保持到起播
  /// 完成，会话仍看到"A 之前"）。采样路径由播放器的预备拍收尾回调或
  /// positionSeconds 兜底触发；合成路径由墙钟窗口定时器触发。
  void _endRecCountIn() {
    if (_synthRecPending) {
      unawaited(_beginSynthPlayback());
      return;
    }
    _recCountInGate = false;
    if (_recSilentPlaying && !_recMuted) {
      _recMuted = true;
      _applyVolume(0);
    }
  }

  /// 干录合成路径的窗口结束起播：从 A 点起播合成播放器（装载在回退时
  /// 已完成）。起播失败 → 恢复现场（位置变 null，会话自行收尾）。
  Future<void> _beginSynthPlayback() async {
    if (!_recSilentPlaying || !_synthRecPending) return;
    final ir = _ir;
    final gen = _switchGen;
    _synthRecPending = false;
    try {
      await _player.start();
      if (!mounted || gen != _switchGen) {
        if (mounted && identical(_ir, ir)) await _player.stop();
        return;
      }
      await _player.seekToSecond(_loopA ?? 0);
      if (gen != _switchGen) return;
      _recCountInGate = false;
      if (mounted) setState(() {});
    } catch (_) {
      await _restoreRecAudio();
    }
  }

  /// 合成音色干录路径的预备拍打点：页面现成的 click 音源（小节首拍
  /// 重音、其余强拍——与采样路径打点同一对声音）按 A 点小节拍数钉进
  /// 引擎时钟前瞻调度。打点是独立声部，不走播放器音量——谱声静音不
  /// 影响预备拍出声。打点装不上（引擎不可用等）时预备拍静默推进，
  /// 起播流程不受影响。音源与声部句柄在 _restoreRecAudio 释放。
  Future<void> _scheduleSynthCountIn(
      ScoreIr ir, double a, double barSec) async {
    final sound = widget.recSound ?? SoundEngine.I;
    final m = _measureAtSeconds(a);
    final sig =
        ir.tracks.first.measures[m].timeSignature ?? ir.timeSignature;
    final perBar = metronomeBeatsPerBar(sig);
    if (perBar <= 0) return;
    try {
      _recCountInDownSrc = await sound.loadPcm(click(0));
      _recCountInTickSrc = await sound.loadPcm(click(1));
    } catch (_) {
      return; // 音源装载失败：不打底拍，预备拍静默推进
    }
    try {
      // 设备空闲约 0.5s 自停、时钟冻结：预备拍先显式拉起并保持运行。
      await sound.startDevice();
    } catch (_) {}
    sound.setDeviceKeepAlive(true);
    final base = sound.engineNow() + const Duration(milliseconds: 50);
    final beat = Duration(microseconds: (barSec / perBar * 1e6).round());
    for (var b = 0; b < perBar; b++) {
      try {
        _recCountInVoices.add(sound.scheduleAt(
            b == 0 ? _recCountInDownSrc! : _recCountInTickSrc!,
            atTime: base + beat * b));
      } catch (_) {}
    }
  }

  /// 干录收尾恢复：音量、打点模式、播放器上的 AB 两点；合成路径的
  /// 预备拍一并收摊（未响的打点停掉、音源释放、设备恢复空闲自停）。
  /// 出错与正常停止共用。
  Future<void> _restoreRecAudio() async {
    _recSilentPlaying = false;
    _recCountInGate = false;
    _synthRecPending = false;
    _recSynthFallback = false;
    _recCountInTimer?.cancel();
    _recCountInTimer = null;
    _recMuted = false;
    _samplePlayer.onCountInEnding = null;
    final vol = _recSavedVolume;
    if (vol != null) _applyVolume(vol);
    _recSavedVolume = null;
    final m = _recSavedTickMode;
    if (m != null) {
      if (m != _tickMode) {
        _tickMode = m;
        await _samplePlayer.setTickMode(m);
      }
      _recSavedTickMode = null;
    }
    final sound = widget.recSound ?? SoundEngine.I;
    for (final h in _recCountInVoices) {
      try {
        await sound.stop(h);
      } catch (_) {}
    }
    _recCountInVoices.clear();
    final down = _recCountInDownSrc;
    final tick = _recCountInTickSrc;
    _recCountInDownSrc = null;
    _recCountInTickSrc = null;
    if (down != null) {
      try {
        await sound.disposeSource(down);
      } catch (_) {}
    }
    if (tick != null) {
      try {
        await sound.disposeSource(tick);
      } catch (_) {}
    }
    sound.setDeviceKeepAlive(false); // 预备拍拉住的设备恢复空闲自停
    _syncLoopToPlayers();
    if (mounted) setState(() {});
  }

  /// 停止干录的静音播放并恢复音量 / 打点设置 / AB 两点；重复调用安全。
  /// 两条路径都停：合成音色路径在响的是合成播放器（未播放时 stop 幂等）。
  @override
  Future<void> stopPlayback() async {
    if (!_recSilentPlaying) return;
    await _samplePlayer.stop();
    await _player.stop();
    await _restoreRecAudio();
  }

  /// 相对路径（recordings/xxx.wav）→ 本机绝对路径；历史数据存了绝对
  /// 路径时原样返回。
  String _absRecPath(String rel) {
    final norm = rel.replaceAll('/', Platform.pathSeparator);
    if (File(norm).isAbsolute) return norm;
    return p.join(_repo!.files.dirFor(_currentScoreId).path, norm);
  }


  /// 回听一条录音：读回 PCM 交给引擎；再点同一条 = 停止，换一条先停
  /// 上一条；离开页面时停（dispose）。开关打开且节拍位置可取得时叠
  /// 轻打点（见 _startOverlayTicks）。每次回放带一个递增编号：装载是
  /// 异步的，期间用户连点别的录音 / 停止 / 离开页面时，编号对不上
  /// 的后续步骤一律作废并释放已装载的声音——不在旧回放上出声，也
  /// 不留下停不下来的打点定时器。
  int _recPlayGen = 0;

  Future<void> _playRecTake(PracticeRecording r) async {
    final again = _recPlayingFile == r.file;
    await _stopRecPlayback(); // 同时递增代际：作废在途的回听装载
    if (again) return;
    final gen = ++_recPlayGen;
    final sound = widget.recSound ?? SoundEngine.I;
    try {
      final data = await _rec.readForPlayback(_absRecPath(r.file));
      // 编号不符 = 这次回放已被换歌/停止作废；页面已关闭同理。
      if (gen != _recPlayGen || !mounted) return;
      final src = await sound.loadPcm(data.samples);
      if (gen != _recPlayGen || !mounted) {
        // 作废 / 离开页面：释放刚装载的声音，不出声。
        try {
          await sound.disposeSource(src);
        } catch (_) {}
        return;
      }
      // 设备空闲自停（引擎时钟随之冻结）：回放前显式拉起。
      await sound.startDevice();
      if (gen != _recPlayGen || !mounted) {
        try {
          await sound.disposeSource(src);
        } catch (_) {}
        return;
      }
      // 叠打点的时间基准在装载 click 之前取好（= 回放起点）：装载
      // 之后再取会把全部拍往后推一个装载耗时，最前面的几拍错位。
      final base = sound.engineNow();
      _recPlayHandle = sound.play(src);
      _recPlaySrc = src;
      _recPlayingFile = r.file;
      if (_recOverlayTick) unawaited(_startOverlayTicks(sound, r, gen, base));
      if (mounted) setState(() {});
    } catch (e) {
      // 编号不符 = 这次回放已被作废：错误属于被放弃的那次，不当前
      // 回放的面前弹提示、也不动它的状态。
      if (gen == _recPlayGen) {
        await _stopRecPlayback();
        if (mounted) {
          showTip(context, Text('回放失败：$e'));
        }
      }
    }
  }

  /// 回放叠轻打点：从录音的 A 点起按**谱面拍位**取拍时刻（页面现成的
  /// 秒 ↔ 拍换算：startSecondsForBeat，含延长记号顺延；线性谱回落
  /// per-measure 四分拍累计），再按录音时的倍速折算成录音内的秒——
  /// 倍速 = AB 谱面跨度 ÷ 录音实长（B 点没存退回当前倍速）。节拍位置
  /// 取不到（无谱面数据 / 没记 A 点）就不叠打点。调度照节拍器引擎的
  /// 前瞻窗口做法：30ms 定时器把 2s 内的拍钉到引擎时钟，小节首拍重音、
  /// 音量压到 0.25（比正常打点轻）。
  Future<void> _startOverlayTicks(
      SoundEngine sound, PracticeRecording r, int gen, Duration base) async {
    final ir = _ir;
    final a0 = r.loopA;
    if (ir == null || a0 == null) return;
    final realSec = r.durationMs / 1000.0;
    final rate = (r.loopB != null && r.loopB! > a0 && realSec > 0)
        ? (r.loopB! - a0) / realSec
        : _statePlayer.rate;
    if (realSec <= 0 || rate <= 0) return;
    final ms = ir.tracks.first.measures;
    final global = measureQuarterBeats(ir.timeSignature);
    final span = realSec * rate;
    final axis = _axisPlayer;
    final beats = <(double, bool)>[];
    for (var m = 0; m < ms.length; m++) {
      final sig = ms[m].timeSignature;
      final perBar = metronomeBeatsPerBar(sig ?? ir.timeSignature);
      if (perBar <= 0) continue;
      final quarters = measureQuarterBeats(sig, fallback: global);
      final perBeat = quarters / perBar;
      final linearBase = _linearMeasureBeat(ir, m);
      for (var b = 0; b < perBar; b++) {
        final t = axis.startSecondsForBeat(m, b * perBeat) ??
            (linearBase + b * perBeat) * 60.0 / ir.tempo;
        if (t >= a0 - 1e-6 && t < a0 + span) {
          beats.add(((t - a0) / rate, b == 0));
        }
      }
    }
    if (beats.isEmpty) return;
    beats.sort((x, y) => x.$1.compareTo(y.$1));
    AudioSource? down;
    AudioSource? tick;
    try {
      down = await sound.loadPcm(click(0));
      tick = await sound.loadPcm(click(1));
    } catch (_) {
      // 音源装载失败：不叠打点，回放本身继续。
      if (down != null) unawaited(sound.disposeSource(down));
      return;
    }
    // 装载期间这次回放已被停止/换条（编号不符）或页面已离开：释放
    // 刚装载的音源退出——否则打点定时器照常启动，停不下来也没有
    // 对应的回放在响。
    if (gen != _recPlayGen || !mounted || _recPlayingFile != r.file) {
      unawaited(sound.disposeSource(down));
      unawaited(sound.disposeSource(tick));
      return;
    }
    _overlayDownSrc = down;
    _overlayTickSrc = tick;
    _overlayBase = base;
    _overlayBeats = [
      for (final bt in beats)
        (
          Duration(microseconds: (bt.$1 * 1e6).round()),
          bt.$2 ? down : tick,
        ),
    ];
    _overlayPtr = 0;
    _overlayTimer = Timer.periodic(
        const Duration(milliseconds: 30), (_) => _overlayPump(sound));
  }

  /// 前瞻调度一步（节拍器引擎同款 2s 窗口）：把窗口内的拍钉到引擎时钟；
  /// 回放句柄失效（播完）即收摊。
  void _overlayPump(SoundEngine sound) {
    final base = _overlayBase;
    final h = _recPlayHandle;
    if (base == null) return;
    // 回放已停止（句柄空）或已播完（句柄失效）：打点随收摊退出，不
    // 留空转的定时器。
    if (h == null || !sound.getIsValidVoiceHandle(h)) {
      unawaited(_stopRecPlayback());
      return;
    }
    final now = sound.engineNow();
    final horizon = now + const Duration(seconds: 2);
    while (_overlayPtr < _overlayBeats.length) {
      final (off, src) = _overlayBeats[_overlayPtr];
      final at = base + off;
      if (at > horizon) break;
      _overlayPtr++;
      if (at < now) continue; // 已错过的拍不补响（节拍器引擎同款）
      try {
        _overlayVoices.add(sound.scheduleAt(src, atTime: at, volume: 0.25));
      } catch (_) {}
    }
  }

  /// 停回听：停句柄、取消未响的叠打点、释放音源；重复调用安全。
  Future<void> _stopRecPlayback() async {
    // 递增代际：在途的 loadPcm 完成后编号对不上，不会再播旧录音。
    _recPlayGen++;
    _overlayTimer?.cancel();
    _overlayTimer = null;
    _overlayBase = null;
    _overlayBeats = const [];
    _overlayPtr = 0;
    final sound = widget.recSound ?? SoundEngine.I;
    for (final h in _overlayVoices) {
      try {
        await sound.stop(h);
      } catch (_) {}
    }
    _overlayVoices.clear();
    final down = _overlayDownSrc;
    final tick = _overlayTickSrc;
    _overlayDownSrc = null;
    _overlayTickSrc = null;
    if (down != null) {
      try {
        await sound.disposeSource(down);
      } catch (_) {}
    }
    if (tick != null) {
      try {
        await sound.disposeSource(tick);
      } catch (_) {}
    }
    final h = _recPlayHandle;
    final src = _recPlaySrc;
    _recPlayHandle = null;
    _recPlaySrc = null;
    _recPlayingFile = null;
    if (h != null) {
      try {
        await sound.stop(h);
      } catch (_) {}
    }
    if (src != null) {
      try {
        await sound.disposeSource(src);
      } catch (_) {}
    }
    // 不 setState：回听状态不进 UI（面板行无播放中样式）；dispose 收尾
    // 路径上同步 setState 会撞上已拆解的 element。
  }

  /// 自录面板（PlayBar 承载展示；数据全部来自会话与页面状态）。
  Widget _buildRecPanel() {
    final s = _recSession;
    return RecPanel(
      phase: s?.phase ?? AbRecordPhase.idle,
      canStart: s?.canStart ?? false,
      recordings: _recList,
      overlayTick: _recOverlayTick,
      error: s?.error,
      onStart: () => unawaited(s?.startRecording()),
      onStop: () => unawaited(s?.stopRecording()),
      onPlay: (r) => unawaited(_playRecTake(r)),
      onDelete: (r) async {
        // 删掉正在回听的条目：先停回放再删。
        if (_recPlayingFile == r.file) await _stopRecPlayback();
        await s?.deleteRecording(r);
      },
      onOverlayTickChanged: (v) => setState(() => _recOverlayTick = v),
    );
  }

  // —— 第 3 行分段书签（V1.4 2.2）：胶囊右对齐单独占一行，单手 /
  // 平板点按友好；最多 4 个，数据存在本曲练琴状态里。
  /// 点击书签：立即应用 AB 与倍速，插针定位到 A 点。干录进行中忽略
  ///（书签会改写 AB、倍速与播放位置）。
  Future<void> _applyBookmark(PracticeBookmark b) async {
    if (_rendering || _recActive) return;
    final total = _scoreTotalSeconds();
    // 书签可能存的是重新解析前的曲谱：越界的范围不写进 AB（曲谱里
    // 没有这段可播），提示后保持现状。
    if (total > 0 && (b.loopA > total || b.loopB > total)) {
      showTip(context, Text('这个书签的范围已经超出曲谱，没有应用'));
      return;
    }
    _loopA = b.loopA;
    _loopB = b.loopB;
    _normalizeLoop();
    _syncLoopToPlayers();
    _loopDirty = true;
    _activeBookmark = b.name;
    unawaited(_onRateChanged(b.rate));
    final active = _activePlayer;
    final target =
        (active.playing || active.paused) ? active : _samplePlayer;
    await target.seekToSecond(b.loopA);
    _setPlayheadFromSeconds(b.loopA);
    if (mounted) setState(() {});
    _schedulePracticeSave();
  }

  /// 点 ×：删除书签。
  void _deleteBookmark(PracticeBookmark b) {
    final st = _practice;
    if (st == null) return;
    st.removeBookmark(b.name);
    if (_activeBookmark == b.name) _activeBookmark = null;
    setState(() {});
    unawaited(_savePracticeNow());
  }

  /// 长按 / 右键：重命名书签（同名替换位置不变）。已有同名书签时提示
  /// 并保留原名——两个同名书签会让选中态 / 删除按名字对不上。
  Future<void> _renameBookmark(PracticeBookmark b) async {
    final st = _practice;
    if (st == null) return;
    final name = await _askBookmarkName(b.name, '重命名分段书签');
    if (name == null || name.isEmpty || name == b.name || !mounted) return;
    if (st.bookmarks.any((e) => e.name == name && !identical(e, b))) {
      showTip(context, Text('已有同名书签，保留原名'));
      return;
    }
    final i = st.bookmarks.indexWhere((e) => e.name == b.name);
    if (i < 0) return;
    st.bookmarks[i] = PracticeBookmark(
        name: name, loopA: b.loopA, loopB: b.loopB, rate: b.rate);
    if (_activeBookmark == b.name) _activeBookmark = name;
    setState(() {});
    unawaited(_savePracticeNow());
  }

  /// 「+ 存当前 AB」：命名（默认 = 段落的小节范围）后保存。
  Future<void> _saveBookmarkFromAb() async {
    final st = _practice;
    final a = _loopA, b = _loopB;
    if (st == null || a == null || b == null || b <= a) return;
    final defaultName = _rangeLabel(a, b);
    final name = await _askBookmarkName(defaultName, '保存分段书签');
    if (name == null || !mounted) return;
    final finalName = name.isEmpty ? defaultName : name;
    st.upsertBookmark(PracticeBookmark(
        name: finalName, loopA: a, loopB: b, rate: _statePlayer.rate));
    _activeBookmark = finalName;
    setState(() {});
    unawaited(_savePracticeNow());
  }

  /// 书签命名小输入框；取消返回 null，确认返回去除首尾空白的文本。
  /// 控制器由对话框自身持有、在 State.dispose 释放（2026-12-15 走查 #3：
  /// 局部 controller 在 showDialog 后从未释放）。
  Future<String?> _askBookmarkName(String initial, String title) =>
      showDialog<String>(
        context: context,
        builder: (_) => _BookmarkNameDialog(initial: initial, title: title),
      );

  /// 秒 → 0 起小节序号（线性谱面轴；反复展开谱按线性拍计，与
  /// _linearMeasureBeat 同一套 per-measure 四分拍换算）。
  int _measureAtSeconds(double secs) {
    final ir = _ir;
    if (ir == null) return 0;
    final beat = _linearBeatAt(secs);
    final ms = ir.tracks.first.measures;
    final global = measureQuarterBeats(ir.timeSignature);
    var acc = 0.0;
    for (var i = 0; i < ms.length; i++) {
      final len = measureQuarterBeats(ms[i].timeSignature, fallback: global);
      if (beat < acc + len) return i;
      acc += len;
    }
    return math.max(0, ms.length - 1);
  }

  /// 谱面总时长（秒，**展开轴**口径 + 1.2s 尾音）：现场记忆恢复的合理性
  /// 检查用。按反复展开后的走向累计（结尾有反复的谱取最后一遍的末尾
  /// ——后一遍里合法的 AB / 位置此前会被"第一次出现的位置"当成超时长
  /// 丢掉）；延长记号顺延与播放器 durationSeconds 同口径计入。停止态
  /// durationSeconds 尚未装载（0，play 才有），自己算。
  double _scoreTotalSeconds() {
    final ir = _ir;
    if (ir == null) return 0;
    final ms = ir.tracks.first.measures;
    if (ms.isEmpty) return 0;
    final global = measureQuarterBeats(ir.timeSignature);
    final order = expandMeasures(ms);
    var beats = 0.0;
    for (final m in (order.isEmpty ? List<int>.generate(ms.length, (i) => i) : order)) {
      beats += measureQuarterBeats(ms[m].timeSignature, fallback: global);
      for (final fm in ms[m].fermatas) {
        beats += fm.length;
      }
    }
    return beats * 60.0 / ir.tempo + 1.2;
  }

  /// AB 段的小节范围标签（如 m2–3）：B 点落在大节线上算上一小节的
  /// 结束（循环终点不含下一小节）。
  String _rangeLabel(double a, double b) {
    final m1 = _measureAtSeconds(a) + 1;
    final m2 = _measureAtSeconds(math.max(a, b - 0.001)) + 1;
    return 'm$m1–$m2';
  }

  String _bookmarkRangeLabel(PracticeBookmark b) => _rangeLabel(b.loopA, b.loopB);

  /// 第 3 行书签栏：尾部右对齐；书签多时横向滚动（reverse 贴右缘）。
  /// 无书签且 AB 未成段时整行不占位。
  Widget _bookmarkRow(GuitarBarPalette p) {
    final st = _practice;
    if (st == null) return const SizedBox.shrink();
    final abFormed = _loopA != null && _loopB != null && _loopB! > _loopA!;
    final children = <Widget>[
      for (final b in st.bookmarks) _bookmarkPill(p, b),
      if (abFormed && st.bookmarks.length < PracticeState.maxBookmarks)
        _addBookmarkPill(p),
    ];
    if (children.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 16, right: 12, top: 2),
      // 行内空白不当成谱面空白（不触发沉浸切换），只把焦点还给快捷键。
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _shortcutFocus.requestFocus,
        child: SizedBox(
          height: 30,
          child: Align(
            alignment: Alignment.centerRight,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(mainAxisSize: MainAxisSize.min, children: children),
            ),
          ),
        ),
      ),
    );
  }

  Widget _bookmarkPill(GuitarBarPalette p, PracticeBookmark b) {
    final active = _activeBookmark == b.name;
    return Material(
      key: Key('bookmark-pill-${b.name}'),
      color: active ? p.dataHue.withValues(alpha: 0.12) : p.panel,
      shape: StadiumBorder(
          side: BorderSide(color: active ? p.dataHue : p.border)),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_applyBookmark(b)),
        onLongPress: () => unawaited(_renameBookmark(b)),
        onSecondaryTap: () => unawaited(_renameBookmark(b)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(b.name,
                style: TextStyle(
                    fontSize: 12,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    color: active ? p.dataHue : p.ink)),
            const SizedBox(width: 6),
            Text('${_bookmarkRangeLabel(b)} · ${b.rate.toStringAsFixed(2)}x',
                style: TextStyle(
                    fontSize: 11,
                    color:
                        active ? p.dataHue.withValues(alpha: 0.85) : p.muted)),
            // 删除钮：点它不触发应用（内层手势优先命中）。
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              key: Key('bookmark-del-${b.name}'),
              onTap: () => _deleteBookmark(b),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 4, 0, 4),
                child: Icon(Icons.close, size: 12, color: p.muted),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  /// 虚线边框的「+ 存当前 AB」胶囊。
  Widget _addBookmarkPill(GuitarBarPalette p) {
    return CustomPaint(
      key: const Key('bookmark-add'),
      foregroundPainter: _DashedPillBorder(p.muted),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_saveBookmarkFromAb()),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Text('+ 存当前 AB',
              style: TextStyle(fontSize: 12, color: p.muted)),
        ),
      ),
    );
  }

  // —— 快捷键（V1.4 3.4，Windows 键盘；平板蓝牙踏板铺垫）——

  /// GTP 谱小节步进（←/→/PageUp/PageDown）：定位到上一 / 下一小节
  /// 起始拍。播放 / 暂停中即时 seek；停止态只挪插针。干录进行中忽略。
  Future<void> _stepMeasure(int delta) async {
    final ir = _ir;
    if (ir == null || _rendering || _recActive) return;
    final active = _activePlayer;
    final live = active.playing || active.paused;
    final pos = live ? active.positionSeconds.value : (_needleSeconds ?? 0.0);
    final measures = ir.tracks.first.measures;
    final m = _measureAtSeconds(pos) + delta;
    if (m < 0 || m >= measures.length) return;
    final axis = _axisPlayer;
    final start = axis.startSecondsForBeat(m, 0) ??
        _linearMeasureBeat(ir, m) * 60.0 / ir.tempo;
    final target = live ? active : _samplePlayer;
    await target.seekToSecond(start);
    _setPlayheadFromSeconds(start);
    if (mounted) setState(() {});
  }

  /// 倍速微调（- / =）：±0.05x，边界与播放条步进器一致（0.25–2.0）。
  void _nudgeRate(double delta) {
    if (_rendering || _recActive) return;
    final r = double.parse(
        (_statePlayer.rate + delta).clamp(0.25, 2.0).toStringAsFixed(2));
    unawaited(_onRateChanged(r));
  }

  /// ←/→/PageUp/PageDown 分发（V1.4 3.4）：GTP 步进小节；PDF/图片谱翻页。
  void _stepOrPage(int delta) {
    if (_row?.sourceType != 'gtp') {
      _viewerKey.currentState?.turnPage(delta);
      return;
    }
    unawaited(_stepMeasure(delta));
  }

  /// 空格分发（V1.4 3.4）：PDF/图片谱已设速度时切换本曲节拍器，其余走
  /// 播放/暂停。
  void _onSpaceKey() {
    final row = _row;
    if (row != null && row.sourceType != 'gtp' && row.bpm != null) {
      unawaited(_toggleBpmMetro());
      return;
    }
    unawaited(_togglePlay());
  }

  /// 沉浸全屏切换（F 键 / GTP 谱面空白点击；顶栏入口已按用户要求移除）。
  /// 只隐藏顶部
  /// 标题栏，播放条保留（2026-12-15 用户定），故干录可在全屏里继续、
  /// 停止钮仍可见，无需进全屏前强制停录。进全屏收起工具翼求干净视野。
  void _toggleImmersive() {
    setState(() {
      _immersive = !_immersive;
      _immersiveBarExpanded = false; // 进/出沉浸都回到圆球默认态
      if (_immersive) {
        _drawerOpen = false; // 不带着工具翼进全屏
        _scoreTreeOpen = false; // 曲单抽屉随顶栏一起隐藏（规格 3.1）
        _scoreTreePinned = false;
        _scoreTreeOnStage = false;
      }
    });
  }

  // —— 左侧可收起曲单树（2026-12-16 规格第三章）——
  bool _scoreTreeOpen = false;
  bool _scoreTreePinned = false;
  // 关闭时先播完滑出动画再 Offstage（不在树外，避免隐藏输入框干扰页面）。
  bool _scoreTreeOnStage = false;
  bool _treeLoaded = false;
  bool _switchingScore = false;
  List<ScoreCollection> _treeCollections = const [];
  List<Score> _treeScores = const [];
  Map<int, List<int>> _treeScoreCollections = const {};
  Map<int, List<int>> _treeCollectionScoreIds = const {};

  Future<void> _loadScoreTree() async {
    final repo = _repo;
    if (repo == null) return;
    try {
      final collections = await repo.listCollections();
      final scores = await repo.listScores();
      final membership = await repo.collectionIdsByScore();
      final idsByCol = <int, List<int>>{};
      for (final c in collections) {
        idsByCol[c.id] = await repo.scoreIdsInCollection(c.id);
      }
      if (!mounted) return;
      setState(() {
        _treeCollections = collections;
        _treeScores = scores;
        _treeScoreCollections = membership;
        _treeCollectionScoreIds = idsByCol;
        _treeLoaded = true;
      });
    } catch (_) {
      // 读取失败维持上一份树数据（不打断详情页）。
    }
  }

  void _toggleScoreTree() {
    if (_scoreTreeOpen) {
      setState(() {
        _scoreTreeOpen = false;
        _scoreTreePinned = false;
      });
      return;
    }
    _closePlayBarDrawer();
    setState(() {
      _scoreTreeOpen = true;
      _scoreTreeOnStage = true;
    });
    unawaited(_loadScoreTree());
  }

  void _closeScoreTree() {
    if (!_scoreTreeOpen && !_scoreTreePinned) return;
    setState(() {
      _scoreTreeOpen = false;
      _scoreTreePinned = false;
      if (_immersive) _scoreTreeOnStage = false;
    });
  }

  void _toggleScoreTreePin() {
    setState(() {
      if (_scoreTreePinned) {
        _scoreTreePinned = false;
        _scoreTreeOpen = false;
      } else {
        _scoreTreePinned = true;
        _scoreTreeOpen = true;
        _scoreTreeOnStage = true;
      }
    });
  }

  String _treeTuningLabel(Score s) {
    try {
      final tuning = context.read<TuningState>();
      final ref = resolveTuning(s.tuning, tuning);
      return ref.isUnset ? '' : ref.label;
    } catch (_) {
      return (s.tuning ?? '').replaceAll(',', '-');
    }
  }

  /// 原地切歌（规格 3.3）：先安全清理旧曲、落盘现场记忆，再换内部
  /// scoreId 重载新曲（导航栈不叠加，← 一步回曲谱库）。
  Future<void> _switchScore(int id) async {
    if (id == _currentScoreId || _switchingScore) return;
    _switchingScore = true;
    // 代际令牌自增：已在途的起播 / 干录启动在 await 后据此作废。
    _switchGen++;
    // 停播前先取当前播放位置：停止态 _practicePos() 恒 0，会覆盖插针。
    final practicePos = _practicePos();
    try {
      if (!_scoreTreePinned) {
        setState(() {
          _scoreTreeOpen = false;
          _scoreTreePinned = false;
        });
      }
      // 1) 安全清理：干录收尾（必须等收尾任务跑完，旧录音才不漏存、
      // pruneOld 也不会落到新曲目录）→ 停谱面播放/回听/节拍器 → 保存现场记忆。
      final rec = _recSession;
      if (rec != null) {
        await rec.release();
        rec.removeListener(_onRecChanged);
      }
      _recSession = null;
      _recCountInTimer?.cancel();
      _recCountInTimer = null;
      await _stopRecPlayback();
      await _samplePlayer.stop();
      await _player.stop();
      if (_recSilentPlaying) await _restoreRecAudio();
      if (_metroOn) {
        if (mounted) setState(() => _metroOn = false);
        await _metro.stop();
      }
      await _savePracticeNow(posOverride: practicePos);
      if (!mounted) return;
      // 2) 清理旧曲会话与页面态，换曲重载。
      _practiceTimer?.cancel();
      _practiceTimer = null;
      _recList = const [];
      // BPM 防抖属于旧曲：先把未提交值写给旧曲并清理控制器，防止 600ms
      // 后落到新曲上。
      _flushBpmCommit();
      _closeMetaCard();
      _disposeMetaCard();
      _loopA = null;
      _loopB = null;
      _loopDirty = false;
      _activeBookmark = null;
      _syncLoopToPlayers();
      _samplePlayer.progressiveOn = false;
      _player.progressiveOn = false;
      _samplePlayer.rate = 1.0;
      _player.rate = 1.0;
      setState(() {
        _currentScoreId = id;
        _row = null;
        _ir = null;
        _pages = null;
        _practice = null;
        _viewerKey = GlobalKey<SourceViewerState>();
        _rendering = false;
        _playheadBeat.value = 0;
      });
      await _reload();
      if (_recOpen) unawaited(_refreshRecList());
    } finally {
      _switchingScore = false;
    }
  }

  /// 快捷键动作 → 处理函数（绑定键位由 ShortcutSettings 提供，可改）。
  /// 调参类（调速 / AB / 打点 / 重播）在圆球态短时唤醒展开并 5 秒自动
  /// 缩回；走带 / 翻页类保持圆球不展开（2026-12-16 规格 3.2）。
  VoidCallback _shortcutHandler(ScoreShortcut a) {
    final base = switch (a) {
      ScoreShortcut.play => _onSpaceKey,
      ScoreShortcut.replay => _replay,
      ScoreShortcut.stop => () => unawaited(_stopPlay()),
      ScoreShortcut.prev => () => _stepOrPage(-1),
      ScoreShortcut.next => () => _stepOrPage(1),
      ScoreShortcut.loopA => _onLoopA,
      ScoreShortcut.loopB => _onLoopB,
      ScoreShortcut.rateDown => () => _nudgeRate(-0.05),
      ScoreShortcut.rateUp => () => _nudgeRate(0.05),
      ScoreShortcut.tick => _toggleTickMode,
      ScoreShortcut.immersive => _toggleImmersive,
      ScoreShortcut.escape => _onEscapeKey,
    };
    const wake = <ScoreShortcut>{
      ScoreShortcut.rateDown,
      ScoreShortcut.rateUp,
      ScoreShortcut.loopA,
      ScoreShortcut.loopB,
      ScoreShortcut.tick,
      ScoreShortcut.replay,
    };
    if (!wake.contains(a)) return base;
    return () {
      if (_immersive && !_immersiveBarExpanded) {
        setState(() => _immersiveBarExpanded = true);
      }
      base();
      _resetImmersiveAutoCollapse();
    };
  }

  /// Esc：优先收起曲单树 → 工具翼 → 退出沉浸态 → 返回上一页。
  void _onEscapeKey() {
    if (_scoreTreeOpen || _scoreTreePinned) {
      _closeScoreTree();
      return;
    }
    if (_drawerOpen) {
      _closePlayBarDrawer();
      return;
    }
    if (_immersive) {
      setState(() {
        _immersive = false;
        _immersiveBarExpanded = false;
      });
      return;
    }
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.pop();
  }

  /// 谱面之外的空白点击：只收起工具翼 / 自录面板（沉浸切换只由谱面空白
  /// TabView.onBlankTap、顶栏图标与 F 键触发——透明工具翼后面的点穿
  /// 不当谱面空白）。
  void _onBodyBlankTap() {
    _shortcutFocus.requestFocus();
    if (_drawerOpen || _recOpen) {
      _closePlayBarDrawer();
      _closeRecPanel();
      return;
    }
    if (_row?.sourceType == 'gtp' && _ir != null) {
      _toggleImmersive();
    }
  }

  /// 顶栏空白点击：收起浮层，并把 PDF/图片谱的竖看（连续滚动）拉回顶部。
  /// 横看分页与 GTP 谱没有纵向查看滚动，自然无操作。
  void _onTopBarBlankTap() {
    _closePlayBarDrawer();
    _closeRecPanel();
    if (_isSheetSource) _scrollViewerToTop();
  }

  void _scrollViewerToTop() {
    final root = _viewerKey.currentContext;
    if (root == null) return;
    ScrollPosition? pos;
    void visit(Element e) {
      if (pos != null) return;
      if (e is StatefulElement && e.state is ScrollableState) {
        final s = e.state as ScrollableState;
        if (s.widget.axisDirection == AxisDirection.down &&
            s.position.hasPixels) {
          pos = s.position;
          return;
        }
      }
      e.visitChildren(visit);
    }

    root.visitChildElements(visit);
    final p = pos;
    if (p == null || !p.hasContentDimensions || !p.hasViewportDimension) {
      return;
    }
    p.animateTo(0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic);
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
        showTip(context, Text('链接无效：$url'));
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
        showTip(context, Text('无法打开链接（系统未响应）'));
      }
      return;
    }
    if (!launched && mounted) {
      showTip(context, Text('无法打开链接：$url'));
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
        showTip(context, Text('保存失败：$e'));
      }
      return;
    }
    try {
      final fresh = await repo.getScore(row.id);
      if (mounted && _currentScoreId == row.id) setState(() => _row = fresh);
    } catch (_) {} // 回读失败不影响已写入的结果
  }

  // —— PDF/图片谱顶栏胶囊与参数卡（V1.4 3.3 第 1 条）——
  // 全部收进 AppBar actions，谱面画布保持纯净；GTP 谱不显示（保持原样）。

  /// 本曲节拍器（构造不触引擎）。离开页面时 dispose 统一停止。
  late final MetronomeEngine _metro =
      widget.metronome ?? MetronomeEngine(SoundEngine.I);

  /// 节拍器开启意图（engine.running 不是监听源，页面自记一份）。
  bool _metroOn = false;

  /// 胶囊锚点（参数卡定位用）。
  final GlobalKey _tunePillKey = GlobalKey();
  final GlobalKey _bpmPillKey = GlobalKey();

  /// 参数卡路由（showGeneralDialog；点卡外空白关闭）。null = 没开。
  ///
  /// 用路由而不是手动 OverlayEntry：下拉菜单（DropdownButton 的弹出菜单
  /// 也是路由）压不到手动 OverlayEntry 之上——卡片会盖住菜单，菜单项点
  /// 不到（实测）。
  Future<void>? _metaCardRoute;
  NavigatorState? _metaCardNav;

  /// 参数卡里的 BPM 输入框控制器（开卡时创建，下次开卡或页面销毁时释放）。
  TextEditingController? _metaBpmCtrl;

  /// BPM 输入的落库防抖：每敲一个键写一次库太频，停手 600ms 或按回车 /
  /// 点步进钮时才提交。
  Timer? _metaBpmDebounce;

  /// 输入告一段落：立即提交待写的 BPM（防抖等待中的值）。
  void _flushBpmCommit() {
    _metaBpmDebounce?.cancel();
    _metaBpmDebounce = null;
    final v = int.tryParse(_metaBpmCtrl?.text ?? '');
    if (v != null) _commitBpm(v);
  }

  /// 卡片内容版本号：写库刷新 _row 后自增，卡片随行数据重建（对话框
  /// 不随页面 setState 重建）。
  final ValueNotifier<int> _metaVersion = ValueNotifier(0);

  /// 是否 PDF/图片谱（顶栏胶囊只对这两类显示）。
  bool get _isSheetSource {
    final t = _row?.sourceType;
    return t == 'pdf' || t == 'image';
  }

  /// 打开参数卡：锚定在触发胶囊的下方、右对齐；点卡外空白关闭。
  void _openMetaCard(GlobalKey anchor) {
    if (_metaCardRoute != null || !mounted) return;
    // 上次开卡留下的控制器（卡已关、TextField 已卸载）此时释放。
    _metaBpmCtrl?.dispose();
    _metaBpmCtrl = TextEditingController(text: _row?.bpm?.toString() ?? '');
    _metaCardNav = Navigator.of(context, rootNavigator: true);
    _metaCardRoute = showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭参数卡',
      // 无遮罩变暗：参数卡是顶栏的轻浮层，不是模态对话框。
      barrierColor: Colors.transparent,
      pageBuilder: (ctx, animation, secondary) {
        // 全屏 Stack + 绝对定位：卡片锚在触发胶囊下方、右对齐。
        final pillBox =
            anchor.currentContext?.findRenderObject() as RenderBox?;
        final size = MediaQuery.of(ctx).size;
        var left = 8.0;
        var top = 60.0;
        if (pillBox != null && pillBox.attached && pillBox.hasSize) {
          final pr = pillBox.localToGlobal(Offset.zero);
          const cardW = 300.0;
          left = math.max(
              8,
              math.min(pr.dx + pillBox.size.width - cardW,
                  size.width - cardW - 8));
          top = pr.dy + pillBox.size.height + 6;
        }
        return Stack(children: [
          Positioned(left: left, top: top, child: _metaCard()),
        ]);
      },
    ).whenComplete(() {
      _metaCardRoute = null;
      _metaCardNav = null;
      if (mounted) _shortcutFocus.requestFocus();
    });
  }

  /// 关闭参数卡（点卡外空白由路由 barrier 自己收，这里供跳转前主动关）。
  void _closeMetaCard() {
    _metaCardNav?.pop();
  }

  /// 页面销毁收尾：参数卡路由随导航树一起拆，这里只清引用；输入控制器
  /// 仅在卡片已关（TextField 已卸载）时释放，避免"先 dispose 后摘
  /// listener"的断言（卡片开着时对象随树销毁，交给 GC）。
  void _disposeMetaCard() {
    _metaBpmDebounce?.cancel();
    _metaBpmDebounce = null;
    final open = _metaCardRoute != null;
    _metaCardNav = null;
    _metaCardRoute = null;
    if (!open) _metaBpmCtrl?.dispose();
    _metaBpmCtrl = null;
  }

  /// 参数卡内改动统一收尾：写库 → 刷新行（胶囊随之更新）→ 重建浮层。
  Future<void> _updateMetaRow(
      Future<void> Function(ScoreRepository repo, int id) write) async {
    final repo = _repo;
    final row = _row;
    if (repo == null || row == null) return;
    try {
      await write(repo, row.id);
      final fresh = await repo.getScore(row.id);
      if (fresh != null && mounted && _currentScoreId == row.id) {
        setState(() => _row = fresh);
        // 参数卡随行数据重建（对话框不随页面 setState 重建）。
        _metaVersion.value++;
      }
    } catch (e) {
      if (mounted) {
        showTip(context, Text('保存失败：$e'));
      }
    }
  }

  /// BPM 输入框 / 加减步进后的提交：合法（30–240）才写库；节拍器在打时
  /// 即时改速度（引擎相位连续重排）。
  void _commitBpm(int v) {
    final clamped = v.clamp(30, 240);
    unawaited(_updateMetaRow((repo, id) => repo.updateBpm(id, clamped)));
    if (_metroOn) {
      _metro.cfg = MetronomeConfig(
          bpm: clamped.toDouble(), beatsPerBar: 4, subdivision: 1);
    }
  }

  /// 把选中的调弦写进曲谱（音名序列，与预设 id 无关）。
  void _applyScoreTuning(TuningPreset t) {
    unawaited(_updateMetaRow((repo, id) =>
        repo.updateTuning(id, t.strings.map((n) => n.name).join(','))));
  }

  /// 调弦选择面板（调音器同款分组折叠浮层）：选中即写曲谱；面板里的
  /// 新建 / 编辑 / 删除管理的是全局调弦预设库（与调音器一致）。
  Future<void> _openTuningPicker(
      BuildContext cardCtx, TuningPreset? matched) async {
    final tuning = context.read<TuningState>();
    final mq = MediaQuery.of(cardCtx);
    await showDialog<void>(
      context: cardCtx,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      builder: (dlg) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
          width: (mq.size.width * 0.9).clamp(320.0, 420.0),
          height: (mq.size.height * 0.72).clamp(420.0, 640.0),
          child: PresetSheet(
            state: tuning,
            // 高亮跟曲谱的调弦走（与调音器当前调弦无关）。
            isSelected: (t) => matched?.id == t.id,
            onSelect: (t) {
              _applyScoreTuning(t);
              Navigator.pop(dlg);
            },
            // 新建自定义调弦：保存即写入曲谱（预设外调弦的添加入口）。
            onCreate: () async {
              final created = await showPresetEditor(dlg, tuning);
              if (created != null) {
                _applyScoreTuning(created);
                if (dlg.mounted) Navigator.pop(dlg);
              }
            },
            onDuplicate: (t) => showPresetEditor(dlg, tuning, base: t),
            onEdit: (t) => showPresetEditor(dlg, tuning, editing: t),
            onDelete: (t) => confirmDeletePreset(dlg, tuning, t),
          ),
        ),
      ),
    );
  }

  /// 参数卡本体：panel 底、1px 描边、圆角 12；调弦预设 / 变调夹 / 速度
  /// / 去调音器四行，紧凑不溢出。行数据刷新后经 _metaVersion 重建。
  Widget _metaCard() => ValueListenableBuilder<int>(
        valueListenable: _metaVersion,
        builder: (ctx, _, _) => _metaCardBody(),
      );

  Widget _metaCardBody() {
    final p = context.palette;
    final row = _row;
    final tuning = context.read<TuningState>();
    final notes = [
      for (final n in (row?.tuning ?? '').split(',')) n.trim()
    ].where((n) => n.isNotEmpty).toList();
    final ref = resolveTuning(row?.tuning, tuning);
    final matched = notes.isEmpty ? null : tuning.findPreset(notes);
    final capo = row?.capo ?? 0;
    return Material(
      key: const Key('meta-card'),
      color: p.panel,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: p.border)),
      child: Container(
        width: 300,
        padding: const EdgeInsets.all(12),
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('曲目练琴参数（PDF/图片）',
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.ink)),
          const SizedBox(height: 10),
          _metaRow(
            p,
            '调弦预设',
            // 多级选择（2026-12-15 用户反馈：预设太多，平铺下拉找不到；
            // 预设外的调弦没法添加）：点开调音器同款的分组折叠面板，
            // 面板里能新建自定义调弦，保存即写入曲谱。
            _tuningPickField(
              p,
              key: const Key('meta-tuning-dd'),
              label:
                  matched?.name ?? (ref.isUnset ? '未设置调弦' : ref.label),
              muted: matched == null,
              onTap: () => _openTuningPicker(context, matched),
            ),
          ),
          _metaRow(
            p,
            '变调夹',
            GbarDropdown<int>(
              key: const Key('meta-capo-dd'),
              isExpanded: true,
              value: capo,
              items: [
                const DropdownMenuItem(value: 0, child: Text('无变调夹')),
                for (var i = 1; i <= 12; i++)
                  DropdownMenuItem(
                      value: i,
                      child: Text('$i 品',
                          style: TextStyle(fontSize: 13, color: p.ink))),
              ],
              onChanged: (v) {
                if (v == null) return;
                unawaited(_updateMetaRow(
                    (repo, id) => repo.updateCapo(id, v == 0 ? null : v)));
              },
            ),
          ),
          _metaRow(p, '速度',
              Row(children: [
            _metaStepBtn(p, Icons.remove, () => _stepBpm(-1)),
            const SizedBox(width: 8),
            SizedBox(
              width: 64,
              child: TextField(
                controller: _metaBpmCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: p.ink),
                decoration:
                    const InputDecoration(isDense: true),
                onSubmitted: (_) => _flushBpmCommit(),
                onChanged: (_) {
                  // 落库防抖：停手 600ms 后提交一次（此前每个键写一次库）。
                  _metaBpmDebounce?.cancel();
                  _metaBpmDebounce = Timer(const Duration(milliseconds: 600),
                      _flushBpmCommit);
                },
              ),
            ),
            const SizedBox(width: 8),
            _metaStepBtn(p, Icons.add, () => _stepBpm(1)),
            const SizedBox(width: 6),
            Text('BPM', style: TextStyle(fontSize: 12, color: p.muted)),
          ])),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              // 没设调弦时无可带去的调弦：按钮置灰。
              onPressed: ref.isUnset
                  ? null
                  : () {
                      _closeMetaCard();
                      unawaited(_jumpToTuner());
                    },
              style: OutlinedButton.styleFrom(
                  side: BorderSide(color: p.controlBorder),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10))),
              child: Text('去调音器照着调 ›',
                  style: TextStyle(
                      fontSize: 13,
                      color: ref.isUnset ? p.muted : p.ink)),
            ),
          ),
        ]),
      ),
    );
  }

  /// 参数卡的调弦选择触发钮：外观对齐 GbarDropdown（panel 底、10px 圆角、
  /// 1px 控件描边），点开的是分组选择面板（_openTuningPicker）不是平铺下拉。
  Widget _tuningPickField(GuitarBarPalette p,
      {Key? key,
      required String label,
      required bool muted,
      VoidCallback? onTap}) {
    return Material(
      key: key,
      color: p.panel,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: p.controlBorder)),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(children: [
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13, color: muted ? p.muted : p.ink)),
            ),
            const SizedBox(width: 4),
            Icon(Icons.expand_more, size: 18, color: p.ink),
          ]),
        ),
      ),
    );
  }

  /// 参数卡一行：左侧灰标签 + 右侧控件。
  Widget _metaRow(GuitarBarPalette p, String label, Widget child) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          SizedBox(
              width: 60,
              child: Text(label,
                  style: TextStyle(fontSize: 12, color: p.muted))),
          Expanded(child: child),
        ]),
      );

  /// BPM 加减步进钮（±1，clamp 30–240）。
  Widget _metaStepBtn(GuitarBarPalette p, IconData icon, VoidCallback onTap) =>
      InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 16, color: p.ink),
        ),
      );

  /// 步进按钮取数：输入框里的合法值优先，其次已存值，都没有从 100 起。
  void _stepBpm(int delta) {
    final typed = int.tryParse(_metaBpmCtrl?.text ?? '');
    final base = typed ?? _row?.bpm ?? 100;
    final v = (base + delta).clamp(30, 240);
    _metaBpmCtrl?.text = '$v';
    _metaBpmDebounce?.cancel(); // 步进即时提交，待发的防抖不必再写
    _metaBpmDebounce = null;
    _commitBpm(v);
  }

  /// 调弦 + 变调夹胶囊：已设显示"调弦名 · Capo N ›"，未设灰色"设置调弦"。
  Widget _tuningPill(GuitarBarPalette p) {
    final row = _row;
    final tuning = context.watch<TuningState>();
    final ref = resolveTuning(row?.tuning, tuning);
    final hasCapo = (row?.capo ?? 0) > 0;
    final set = !ref.isUnset;
    final label = set
        ? '${ref.label}${hasCapo ? ' · Capo ${row!.capo}' : ''} ›'
        : '设置调弦';
    final ink = set ? p.ink : p.muted;
    return KeyedSubtree(
      key: _tunePillKey,
      child: Material(
        key: const Key('pill-tuning'),
        color: p.panel,
        shape: StadiumBorder(
            side: BorderSide(color: set ? p.border : p.controlBorder)),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openMetaCard(_tunePillKey),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              // 内置图标而不是"🎛"字符：缺字形的字体下会显示成方框。
              Icon(Icons.tune, size: 13, color: ink),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(fontSize: 12, color: ink)),
            ]),
          ),
        ),
      ),
    );
  }

  /// BPM 节拍器胶囊：已设速度显示"● N BPM"（圆点随拍变色），未设"设 BPM"。
  /// 单击启停；未设速度时打开参数卡。
  Widget _bpmPill(GuitarBarPalette p) {
    final bpm = _row?.bpm;
    return KeyedSubtree(
      key: _bpmPillKey,
      child: Material(
        key: const Key('pill-bpm'),
        color: p.panel,
        shape: StadiumBorder(
            side: BorderSide(
                color: bpm == null ? p.controlBorder : p.border)),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () =>
              bpm == null ? _openMetaCard(_bpmPillKey) : _toggleBpmMetro(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              _bpmDot(p),
              const SizedBox(width: 5),
              Text(bpm == null ? '设 BPM' : '$bpm BPM',
                  style: TextStyle(
                      fontSize: 12,
                      color: bpm == null ? p.muted : p.ink,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ),
        ),
      ),
    );
  }

  /// 胶囊里的小圆点：运行中随拍变色（每小节第一拍红、其余琥珀），停止
  /// 态灰色。拍号不知道按每小节 4 拍。
  Widget _bpmDot(GuitarBarPalette p) => ValueListenableBuilder<int>(
        valueListenable: _metro.currentTick,
        builder: (ctx, tick, _) {
          Color c;
          if (!_metroOn || tick < 0) {
            c = p.muted;
          } else {
            c = tick % _metro.cfg.beatsPerBar == 0 ? p.negative : p.dataHue;
          }
          return Container(
            key: const Key('bpm-dot'),
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: c, shape: BoxShape.circle),
          );
        },
      );

  /// 节拍器启停（BPM 胶囊 / 空格键）：按当前已存速度打点。
  Future<void> _toggleBpmMetro() async {
    final bpm = _row?.bpm;
    if (bpm == null) return;
    if (_metroOn) {
      setState(() => _metroOn = false);
      await _metro.stop();
      if (mounted) setState(() {});
      return;
    }
    setState(() => _metroOn = true);
    _metro.cfg = MetronomeConfig(
        bpm: bpm.toDouble(), beatsPerBar: 4, subdivision: 1);
    try {
      await _metro.start();
    } catch (e) {
      if (mounted) {
        setState(() => _metroOn = false);
        showTip(context, Text('节拍器启动失败：$e'));
      }
    }
    if (mounted) setState(() {});
  }

  Widget _detailBarButton({
    Key? key,
    required IconData icon,
    String? label,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final p = context.palette;
    final color = active ? p.dataHue : p.ink;
    return Tooltip(
      message: tooltip,
      // InkWell 矩形水波覆盖整块（图标+文字）；InkResponse 的圆形半径
      // 盖不住带文字的按钮（2026-12-17 用户反馈悬停阴影只是个圆）。
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            height: 40,
            padding: EdgeInsets.symmetric(horizontal: label == null ? 8 : 6),
            alignment: Alignment.center,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 20, color: color),
              if (label != null) ...[
                const SizedBox(width: 3),
                Text(label,
                    style: TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w500, color: color)),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  /// 多页 PDF/图片谱：打开排序对话框调整页序并落盘，重排后刷新查看器。
  Future<void> _reorderPages() async {
    final repo = _repo;
    final pages = _pages;
    if (repo == null || pages == null || pages.length < 2) return;
    _closePlayBarDrawer();
    final result = await showDialog<List<File>>(
      context: context,
      builder: (_) => ImageOrderDialog(
        files: pages,
        title: '调整页面顺序',
        confirmLabel: '保存新顺序（${pages.length} 页）',
      ),
    );
    if (result == null || !mounted) return;
    final order = [
      for (final f in result) pages.indexWhere((x) => x.path == f.path)
    ];
    var changed = false;
    for (var i = 0; i < order.length; i++) {
      if (order[i] != i) {
        changed = true;
        break;
      }
    }
    if (!changed) return;
    try {
      await repo.reorderPages(_currentScoreId, order);
      // 路径不变内容已变：清图片缓存并重建查看器，避免显示旧页图。
      // 排序对话框的缩略图带 cacheWidth，缓存键是包了一层的 ResizeImage。
      for (final f in pages) {
        await FileImage(f).evict();
        await ResizeImage(FileImage(f), width: 128).evict();
      }
      if (!mounted) return;
      setState(() => _viewerKey = GlobalKey<SourceViewerState>());
      await _reload();
      if (mounted) {
        showTip(context, const Text('页面顺序已更新'));
      }
    } catch (e) {
      if (mounted) {
        showTip(context, Text('保存失败：$e'));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final showPlayBar = _ir != null;
    final screenWide = MediaQuery.sizeOf(context).width >= 900;
    final pinnedActive = _scoreTreeOpen && _scoreTreePinned && screenWide;
    // 窗口缩窄 <900：图钉固定模式自动退回浮层收起（规格 3.2）。
    if (_scoreTreePinned && !screenWide) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scoreTreePinned) {
          setState(() {
            _scoreTreePinned = false;
            _scoreTreeOpen = false;
          });
        }
      });
    }
    // 沉浸态小圆球：默认收起；但自录面板开着 / 干录进行中时保持完整
    // 播放条（停止录音的钮不能藏）。
    final immersiveBall =
        _immersive && !_immersiveBarExpanded && !_recOpen && !_recActive;
    // 安全条件变化时维护自动缩回计时：开翼 / 自录 / 悬停拖拽 → 取消；
    // 全部解除且仍展开 → 重新计 5 秒。岛内交互另走重置入口。
    final safe = _autoCollapseSafe;
    if (safe != _lastAutoCollapseSafe) {
      _lastAutoCollapseSafe = safe;
      if (safe) {
        _resetImmersiveAutoCollapse();
      } else {
        _cancelImmersiveAutoCollapse();
      }
    }
    // 沉浸态（2026-11-30 用户需求"单击应用内全屏"）：只隐藏顶部标题栏，
    // 谱面/查看器撑满——不是窗口最大化。底部播放条保留（2026-12-15 用户
    // 定：全屏看谱仍要能控制播放/倍速/AB；沉浸省的是顶部空间，播放条是
    // 贴底浮动岛，不占顶部）。
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // 曲谱文件名称居中（2026-11-08 用户反馈）。
        appBar: _immersive
            ? null
            : TappableAppBar(
            // 点顶栏（非按钮处，含标题文字）：收起工具翼 / 自录面板，
            // PDF/图片竖看回顶部。
            onTap: _onTopBarBlankTap,
            child: AppBar(
            centerTitle: true,
            leadingWidth: 96,
            leading: Row(children: [
              _detailBarButton(
                  key: const Key('detail-back'),
                  icon: Icons.arrow_back,
                  tooltip: '返回',
                  onTap: () {
                    _closePlayBarDrawer();
                    Navigator.of(context).maybePop();
                  }),
              _detailBarButton(
                  key: const Key('score-tree-toggle'),
                  icon: Icons.menu,
                  label: '曲单',
                  tooltip: '曲单',
                  active: _scoreTreeOpen || _scoreTreePinned,
                  onTap: _toggleScoreTree),
            ]),
            title: Text(_row?.title ?? '曲谱'), actions: [
          // PDF/图片谱顶栏胶囊（V1.4 3.3 第 1 条）：调弦+Capo 与 BPM
          // 节拍器开关，放在"打开链接/编辑备注"图标左侧；GTP 谱不加。
          if (_row != null && _isSheetSource) ...[
            // 页面排序只对图片谱：PDF 不需要调序（2026-12-23 用户定）。
            if (_row?.sourceType == 'image' && (_pages?.length ?? 0) >= 2) ...[
              IconButton(
                  key: const Key('detail-reorder-pages'),
                  tooltip: '页面排序',
                  icon: const Icon(Icons.swap_vert, size: 22),
                  onPressed: _reorderPages),
              const SizedBox(width: 4),
            ],
            _tuningPill(p),
            const SizedBox(width: 8),
            _bpmPill(p),
            const SizedBox(width: 8),
          ],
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
          ],
          ),
        ),
        // 快捷键承接（V1.4 3.4；2026-12-16 起绑定可在设置页改）：焦点在
        // 输入框 / 对话框时按键到不了这里。绑定读 ShortcutSettings（按
        // 平台各存一份）；未挂 Provider 的环境（部分测试）回默认绑定。
        body: CallbackShortcuts(
          bindings: {
            // PgUp / PgDn 默认别名放前面：用户把某动作改绑到 PgUp/PgDn
            // （如蓝牙踏板）时后写的设置条目覆盖别名，真正生效。
            const SingleActivator(LogicalKeyboardKey.pageUp):
                _shortcutHandler(ScoreShortcut.prev),
            const SingleActivator(LogicalKeyboardKey.pageDown):
                _shortcutHandler(ScoreShortcut.next),
            for (final e in (context.watch<ShortcutSettings?>()?.bindings ??
                    kDefaultScoreShortcuts)
                .entries)
              SingleActivator(e.value): _shortcutHandler(e.key),
          },
          child: Focus(
            focusNode: _shortcutFocus,
            autofocus: true,
            child: Stack(children: [
              AnimatedPadding(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                padding: EdgeInsets.only(
                    left: pinnedActive ? scoreTreeDrawerWidth : 0),
                child: (_pages == null)
                    ? const Center(child: CircularProgressIndicator())
                    : Stack(children: [
                // 谱面 / 查看器。点谱面之外的空白（调弦信息条四周、并排间隙
                // 等）收起工具翼；谱面内部由 TabView.onBlankTap 区分音符与
                // 空白——点音符只插针，GTP 空白按沉浸规则处理。
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () {
                      _closePlayBarDrawer();
                      _closeRecPanel();
                    },
                    child: _scoreScrollGuard(LayoutBuilder(builder: (ctx, box) {
                    final wide = box.maxWidth >= 900; // 与 root.dart 宽窄阈值一致
                    final isGtp = _row?.sourceType == 'gtp';
                    final filter = _effectiveDarkFilter(identical(p, darkPalette));
                    final viewer = SourceViewer(
                      key: _viewerKey,
                      pagePngs: _pages!,
                      darkTone: filter.tone,
                      darkSoftBrightness: filter.brightness,
                      allowToneControl: _theme.allowPerScoreDarkTone,
                      onDarkToneChanged: _onDarkToneChanged,
                      onDarkSoftBrightnessChanged:
                          _onDarkSoftBrightnessChanged,
                      onResetDarkTone: _resetDarkTone,
                      // 单击查看器：工具翼展开着的时候，先只收起工具翼，不
                      // 切换沉浸态（否则一次单击既收起又进全屏）；进入沉浸态
                      // 时工具翼一并收起，不带着它进全屏。
                      onToggleImmersive: () {
                        if (_drawerOpen) {
                          _closePlayBarDrawer();
                          return;
                        }
                        if (_recOpen) {
                          _closeRecPanel();
                          return;
                        }
                        _toggleImmersive();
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
                            // 第 3 行：分段书签栏（V1.4 2.2）——单独占
                            // 一行、尾部右对齐；无书签且 AB 未成段时不占位。
                            _bookmarkRow(p),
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
                                  // 点谱面空白：工具翼展开收翼；GTP 再点
                                  // 切沉浸（点音符不收起）。
                                  onBlankTap: _onBodyBlankTap,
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
                    })),
                  ),
                ),
                // 灵动岛播放条浮层（有谱面数据即显示，含沉浸态）：贴底
                // 进度线 + 角落岛身；工具翼收起时不挡底下的谱面。
                // 沉浸态默认收成小圆球，点球展开（2026-12-15 用户需求）；
                // 圆球↔播放条用缩放+淡入淡出过渡，锚在停靠角。
                if (showPlayBar)
                  Positioned.fill(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 220),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: ScaleTransition(
                          scale: Tween<double>(begin: 0.7, end: 1)
                              .animate(anim),
                          alignment: _corner == PlayBarCorner.left
                              ? Alignment.bottomLeft
                              : Alignment.bottomRight,
                          child: child,
                        ),
                      ),
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.bottomCenter,
                        children: [...previous, ?current],
                      ),
                      child: immersiveBall
                          ? KeyedSubtree(
                              key: const ValueKey('immersive-ball'),
                              child: LayoutBuilder(builder: (ctx, box) {
                                final size = box.biggest;
                                final pad = MediaQuery.paddingOf(ctx);
                                final pos = _ballPosition(size, pad);
                                return SizedBox.fromSize(
                                  size: size,
                                  child: Stack(children: [
                                    AnimatedPositioned(
                                      duration: _ballDragging
                                          ? Duration.zero
                                          : const Duration(milliseconds: 220),
                                      curve: Curves.easeOutCubic,
                                      left: pos.dx,
                                      top: pos.dy,
                                      child: _immersivePlayBall(size, pad),
                                    ),
                                  ]),
                                );
                              }),
                            )
                          : KeyedSubtree(
                              key: const ValueKey('immersive-bar'),
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: _playBar(
                                  onCollapse:
                                      (_immersive && !_recOpen && !_recActive)
                                          ? _collapseToBall
                                          : null,
                                  onInteraction: _resetImmersiveAutoCollapse,
                                  onHoverOrDragChanged: (v) =>
                                      setState(() => _barInteracting = v)),
                              ),
                            ),
                    ),
                  ),
              ]), // 内容 Stack 闭合
              ),
              // 左侧可收起曲单树（规格 3.2）：浮层覆盖 + 右侧点击遮罩；
              // 图钉开启且宽屏时变并排侧栏（沉浸态随 AppBar 一起隐藏）。
              if (!_immersive && _scoreTreeOpen && !pinnedActive)
                Positioned.fill(
                  child: GestureDetector(
                    key: const Key('score-tree-backdrop'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _closeScoreTree,
                    child: ColoredBox(
                        color: Colors.black.withValues(alpha: 0.12)),
                  ),
                ),
              AnimatedPositioned(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                left: _scoreTreeOpen ? 0 : -scoreTreeDrawerWidth,
                top: 0,
                bottom: 0,
                width: scoreTreeDrawerWidth,
                onEnd: () {
                  if (mounted && !_scoreTreeOpen && _scoreTreeOnStage) {
                    setState(() => _scoreTreeOnStage = false);
                  }
                },
                child: Offstage(
                  offstage: !_scoreTreeOnStage || _immersive,
                  child: IgnorePointer(
                    ignoring: !_scoreTreeOpen,
                    child: ScoreTreeDrawer(
                      collections: _treeCollections,
                      scores: _treeScores,
                      collectionScoreIds: _treeCollectionScoreIds,
                      scoreCollections: _treeScoreCollections,
                      currentScoreId: _currentScoreId,
                      initialCollectionId: widget.initialCollectionId,
                      tuningLabel: _treeTuningLabel,
                      onPickScore: (id) => unawaited(_switchScore(id)),
                      open: _scoreTreeOpen,
                      pinned: pinnedActive,
                      canPin: screenWide,
                      loaded: _treeLoaded,
                      onTogglePin: _toggleScoreTreePin,
                    ),
                  ),
                ),
              ),
            ]), // 外层 Stack 闭合
          ), // Focus
        ), // CallbackShortcuts
      ), // Scaffold + GbarBackground child 闭合
    );
  }

  /// 查看器底部留出灵动岛的高度：查看器右下角的页号 / 工具条不能被停在
  /// 右下角的岛身盖住。
  Widget _viewerWithReserve(Widget viewer) =>
      Padding(padding: const EdgeInsets.only(bottom: 60), child: viewer);

  /// 灵动岛播放条（浮在谱面之上，2026-12-10 重设计；取代原 bottomSheet
  /// 底栏）：有谱面数据才显示；进度由 position notifier 50ms 驱动，
  /// playing/paused 态经 setState 切换（_togglePlay/_stopPlay）。
  Widget _playBar(
      {VoidCallback? onCollapse,
      VoidCallback? onInteraction,
      ValueChanged<bool>? onHoverOrDragChanged}) {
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
              showTip(context,
                  Text(
                      '渐进提速已开：当前 ${target.rate.toStringAsFixed(2)}x，'
                      '${fromA ? '从 A 点重新开始，' : ''}'
                      '每 3 遍 +5% 到原速自动停'),
                  duration: const Duration(seconds: 2));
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
          // 自录自检（V1.4 3.1）：面板展开态由页面管，面板本体页面构建。
          recOpen: _recOpen,
          onToggleRec: _toggleRecPanel,
          recActive: (_recSession?.phase ?? AbRecordPhase.idle) !=
              AbRecordPhase.idle,
          recPanel: _recOpen ? _buildRecPanel() : null,
          onCollapse: onCollapse,
          onInteraction: onInteraction,
          onHoverOrDragChanged: onHoverOrDragChanged,
        ),
      );
  }

  /// 沉浸态小圆球播放钮（2026-12-15 用户需求）：外圈进度环 + 中心播放/
  /// 暂停图标，点它展开为正常播放条；按住拖动可改位置（桌面鼠标与触摸
  /// 同阈值 6px，位移不足算点击）。停靠角跟随岛身偏好。
  Widget _immersivePlayBall(Size size, EdgeInsets pad) {
    final p = context.palette;
    final active = _activePlayer;
    return ListenableBuilder(
      listenable: active.positionSeconds,
      builder: (ctx, _) {
        final stopped = !active.playing && !active.paused;
        final duration = stopped && _samplePlayer.durationSeconds > 0
            ? _samplePlayer.durationSeconds
            : active.durationSeconds;
        final position =
            stopped ? (_needleSeconds ?? 0.0) : active.positionSeconds.value;
        final ratio =
            duration > 0 ? (position / duration).clamp(0.0, 1.0) : 0.0;
        return MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: RawGestureDetector(
            key: const Key('immersive-play-ball'),
            behavior: HitTestBehavior.opaque,
            gestures: {
              _BallDragRecognizer:
                  GestureRecognizerFactoryWithHandlers<_BallDragRecognizer>(
                () => _BallDragRecognizer(),
                (g) => g
                  ..dragStartBehavior = DragStartBehavior.down
                  ..onStart = ((_) => setState(() => _ballDragging = true))
                  ..onUpdate = ((d) {
                    final max = _ballTravel(size, pad);
                    setState(
                        () => _ballDx = (_ballDx + d.delta.dx).clamp(-max, max));
                  })
                  ..onEnd = ((d) => _onBallDragEnd(d, size, pad)),
              ),
              TapGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                () => TapGestureRecognizer(),
                (g) => g
                  ..onTap = (() => setState(() => _immersiveBarExpanded = true)),
              ),
            },
            child: SizedBox(
              width: _ballSize,
              height: _ballSize,
              child: Stack(alignment: Alignment.center, children: [
                CircularProgressIndicator(
                  value: ratio,
                  strokeWidth: 2.5,
                  color: p.dataHue,
                  backgroundColor: p.border,
                ),
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: p.overlay,
                    border: Border.all(color: p.controlBorder),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(
                            alpha: identical(p, darkPalette) ? 0.45 : 0.14),
                        blurRadius: 12,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  // 播放控制语义图标（去歧义）：播放中律动条；暂停 / 未播放
                  // 用 tune 表达"点开播放控制条"，不用易误解的 ▶ / <>。
                  child: Icon(
                    active.playing && !active.paused
                        ? Icons.graphic_eq
                        : Icons.tune,
                    size: 18,
                    color: active.playing && !active.paused
                        ? p.dataHue
                        : p.ink,
                  ),
                ),
              ]),
            ),
          ),
        );
      },
    );
  }
}

/// 圆球拖拽识别器：触摸与鼠标都要移动超过 [kIslandDragSlop] 才算拖拽，
/// 位移小于阈值抬起仍算点击（展开播放条）。
class _BallDragRecognizer extends PanGestureRecognizer {
  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) => globalDistanceMoved.abs() > kIslandDragSlop;
}

/// 胶囊虚线边框（「+ 存当前 AB」）：4px 实 4px 空，沿圆角路径分段描。
class _DashedPillBorder extends CustomPainter {
  _DashedPillBorder(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(
        Offset.zero & size, Radius.circular(size.height / 2));
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = color;
    for (final metric in path.computeMetrics()) {
      var pos = 0.0;
      while (pos < metric.length) {
        canvas.drawPath(
            metric.extractPath(pos, math.min(pos + 4, metric.length)), paint);
        pos += 8;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedPillBorder old) => old.color != color;
}

/// 书签命名对话框：控制器由对话框自身持有，退场动画结束后随 State
/// 一同释放（2026-12-15 走查 #3）。确认返回去首尾空白的文本。
class _BookmarkNameDialog extends StatefulWidget {
  const _BookmarkNameDialog({required this.initial, required this.title});
  final String initial;
  final String title;

  @override
  State<_BookmarkNameDialog> createState() => _BookmarkNameDialogState();
}

class _BookmarkNameDialogState extends State<_BookmarkNameDialog> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _ctrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: '书签名称'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, null),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
              child: const Text('保存')),
        ],
      );
}