import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';

import '../../audio/mic_pitch_stream.dart';
import '../../audio/sound_engine.dart';
import '../../audio/synth.dart';
import '../../core/music/note.dart';
import '../../core/music/tuning.dart';
// drift 生成的数据类 TuningPreset 与 core/music/tuning.dart 重名，hide 之。
import '../../data/database.dart' hide TuningPreset;
import '../../state/theme_settings.dart';
import '../../state/tuning_jump.dart';
import '../../state/tuning_state.dart';
import '../scores/score_detail_page.dart';
import '../scores/scores_page.dart';
import '../../ui/theme.dart';
import 'guitar_headstock.dart';
import 'preset_editor.dart';
import 'preset_sheet.dart';

enum _TunerMode { guitar, chromatic }

class TunerPage extends StatefulWidget {
  const TunerPage({super.key});
  @override
  State<TunerPage> createState() => _TunerPageState();
}

class _TunerPageState extends State<TunerPage> {
  _TunerMode _mode = _TunerMode.guitar;
  int? _lockedString;
  bool _micOn = false;
  double? _freq;
  StreamSubscription<double?>? _sub;
  // 单例（关机序列引用同一实例）：_mic 字段已移除。
  // 最近一次麦克风打开错误（诊断行常驻显示，避免 SnackBar 一闪而过）。
  String? _lastError;
  // 输入设备（D2）：'' = 系统默认设备；选择持久化到 settings(key: micDeviceId)。
  List<InputDevice> _devices = [];
  String _selectedDeviceId = '';
  // 设备列表轮询（D4）：2s 一次，有变化才重建；插拔耳机实时可见。
  Timer? _devicePollTimer;
  // T1：未检测提示「弹拨任意琴弦开始调音」2 秒后自动淡出。
  Timer? _hintTimer;
  bool _showHint = true;
  // 最近一次有效检测的音名/音分（2026-11-13 渐隐防黑胶囊）：声音断续
  // 时 targetNote 短暂 null——渐隐动画若切空内容，深色胶囊只剩 padding
  // 撑壳（~48x16 黑点闪现）。缓存上次音名让胶囊带着内容淡出。
  Note? _lastNote;
  int _lastCents = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_initDevices());
    _devicePollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_refreshDevices());
    });
    _hintTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _showHint = false);
    });
  }

  @override
  void dispose() {
    _devicePollTimer?.cancel();
    _hintTimer?.cancel();
    _sub?.cancel();
    unawaited(MicPitchStream.I.stop()); // 单例复用：页面销毁只停流，释放留给关机序列
    super.dispose();
  }

  Future<void> _toggleMic() async {
    if (_micOn) {
      await _sub?.cancel();
      _sub = null;
      await MicPitchStream.I.stop();
      _micOn = false;
      _freq = null;
    } else {
      try {
        MicPitchStream.I.currentDeviceName = _deviceDisplayName(_selectedDeviceId);
        final stream = await MicPitchStream.I.start(
            deviceId: _selectedDeviceId.isEmpty ? null : _selectedDeviceId);
        _sub = stream.listen(
          (f) {
            if (mounted) {
              setState(() {
                _freq = f;
                // 用户立即调音（音高流出值）→ 引导提示即刻消失
                //（2026-11-20 用户需求：不与观感抢戏；timer 一并撤）。
                if (f != null && _showHint) {
                  _showHint = false;
                  _hintTimer?.cancel();
                }
              });
            }
          },
          // 错误契约（见 MicPitchStream）：错误原样转发、结束时收到 done。
          onError: (Object _) {
            if (mounted) setState(() => _freq = null);
          },
          onDone: () {
            if (mounted) {
              _micOn = false;
              setState(() {});
            }
          },
        );
        _micOn = true;
        _lastError = null; // 重开成功，清掉上次的错误
      } on StateError catch (e) {
        _lastError = e.message;
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(e.message)));
        }
      } on Exception catch (e) {
        // 打开设备失败（权限/设备被占用/虚拟声卡异常等，多为 PlatformException）：
        // 错误存入诊断行常驻显示，不让异常静默飞走。
        _lastError = e.toString();
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text('麦克风打开失败: $e'),
              duration: const Duration(seconds: 5)));
        }
      }
    }
    if (mounted) setState(() {});
  }

  /// 读取已保存设备 + 系统输入设备列表；保存的设备已消失则回系统默认。
  Future<void> _initDevices() async {
    final db = context.read<AppDatabase>();
    final row = await (db.select(db.settings)
            ..where((t) => t.key.equals('micDeviceId')))
        .getSingleOrNull();
    final saved = row?.value ?? '';
    final devices = await MicPitchStream.I.listDevices();
    if (!mounted) return;
    final exists = saved.isEmpty || devices.any((d) => d.id == saved);
    setState(() {
      _devices = devices;
      _selectedDeviceId = exists ? saved : '';
    });
    // T2：打开软件即自动开始调音（持久化设备/系统默认；切换设备走
    // _onDeviceChanged 的 stop→重开，无需再动）。
    if (mounted && !_micOn) await _toggleMic();
  }

  /// 切换输入设备：立即持久化；若在监听则先停再用新设备重开。
  Future<void> _onDeviceChanged(String? deviceId) async {
    if (deviceId == null) return;
    setState(() => _selectedDeviceId = deviceId);
    final db = context.read<AppDatabase>();
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'micDeviceId', value: deviceId));
    if (!mounted || !_micOn) return;
    await _sub?.cancel();
    _sub = null;
    await MicPitchStream.I.stop();
    if (!mounted) return;
    _micOn = false;
    _freq = null;
    setState(() {});
    await _toggleMic();
  }

  String _deviceDisplayName(String id) {
    if (id.isEmpty) return '系统默认设备';
    for (final d in _devices) {
      if (d.id == id) return d.label;
    }
    return '未知设备';
  }

  /// 设备列表实时刷新（D4）：重新枚举输入设备，id 集合有变化才 setState；
  /// 选中设备被拔则回退系统默认（监听中的流会自然 done，不强制切流）。
  Future<void> _refreshDevices() async {
    final devices = await MicPitchStream.I.listDevices();
    if (!mounted) return;
    if (devices.map((d) => d.id).toSet() == _devices.map((d) => d.id).toSet()) {
      return; // 无变化不重建
    }
    final removed = _selectedDeviceId.isNotEmpty &&
        !devices.any((d) => d.id == _selectedDeviceId);
    setState(() {
      _devices = devices;
      if (removed) _selectedDeviceId = '';
    });
    if (removed) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('设备已移除，已回退系统默认')));
    }
  }

  (int, int)? _nearestString() {
    if (_freq == null) return null;
    final strings = context.read<TuningState>().current.strings;
    final a4 = context.read<TuningState>().a4;
    int best = -1, bestCents = 1 << 30;
    for (var i = 0; i < strings.length; i++) {
      final c = centsOff(_freq!, strings[i].frequency(a4));
      if (c.abs() < bestCents.abs()) {
        bestCents = c;
        best = i;
      }
    }
    return (best, bestCents);
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<TuningState>();
    int cents = 0;
    int autoIdx = -1; // 自动认弦命中的弦（未锁定时高亮用）
    Note? targetNote;
    if (_freq != null) {
      if (_mode == _TunerMode.chromatic) {
        targetNote =
            Note(69 + (12 * math.log(_freq! / state.a4) / math.ln2).round());
        cents = centsOff(_freq!, targetNote.frequency(state.a4));
      } else {
        final idx = _lockedString ?? (_nearestString()?.$1 ?? -1);
        autoIdx = idx;
        if (idx >= 0) {
          targetNote = state.current.strings[idx];
          cents = centsOff(_freq!, targetNote.frequency(state.a4));
        }
      }
    }
    final inTune = _freq != null && cents.abs() <= 3;
    // 当前命中弦（锁定优先，-1 = 未命中），弦块高亮/到位点用它。
    final hitIdx = _lockedString ?? autoIdx;
    // 缓存有效检测（渐隐防黑胶囊，见 _lastNote 声明处注释）。
    if (targetNote != null) {
      _lastNote = targetNote;
      _lastCents = cents;
    }

    // 页面高度自适应：琴头（网格区）吃掉剩余竖向空间，让设备栏自然
    // 贴到可视底部——窄屏（pad 竖屏比例）时 body 位于底部导航之上，
    // 即"菜单栏上方"（Scaffold 自动扣除）。窗口太矮时整页滚动不溢出。
    // 2026-11-05 用户反馈：网格区域高度 +10%，随屏幕自适应放大缩小。
    // （此前为修 label 遮挡把系数压到 0.46——遮挡已改 hintText 方案，
    // 现恢复贴底自适应。）
    // 2026-11-05 二次重构（用户走查：headHeight 撑不满视口，设备栏悬在
    // 中间）——设备栏改 **Stack 钉底**：任何屏幕比例贴可视底部，pad 竖屏
    // 时 body 位于底部导航上方（Scaffold 自动扣除）。滚动内容底部预留
    // 96px；琴头网格区随屏幕自适应（0.52 系数）。
    return LayoutBuilder(builder: (context, viewport) {
      final headHeight =
          ((viewport.maxHeight - 170) * 0.52).clamp(280.0, 720.0);
      // 设备栏实际占位（2026-11-12 用户二轮：吉他和设备栏之间尽量减少
      // 空间、增大网格）：底偏移 12 + 下拉行 48（诊断行开启 +40）。
      // 旧预留 96 + 底距 24 → 吉他到设备栏 ~60px 空隙，收紧后 ~12px，
      // 让出的空间全给网格区。
      // 2026-11-12 二轮：去掉 kDebugMode 守卫——release 版里它恒 false，
      // 用户开「调试模式」开关也永远看不到诊断行（实测"没什么变化"的
      // 根因）。开关（debugDiagnostics）是唯一判据，release 也生效。
      final diagnostics =
          context.watch<ThemeSettingsState>().debugDiagnostics;
      final devBarHeight = 48.0 + (diagnostics ? 40.0 : 0.0);
      const devBarBottom = 12.0;
      // 调弦直达（2026-12-01）：有会话时设备栏上方多一行「保存调弦 /
      // 返回曲谱」。保存钮仅当暂存还在时显示——保存流程走完后消失
      //（用户定稿）；返回钮随会话存在。
      final jump = context.watch<TuningJump>();
      final jumpBarHeight = jump.active ? 48.0 : 0.0;
      final devAreaHeight = devBarHeight + jumpBarHeight;
      // 网格区（表盘）高度 = **吃掉全部剩余视口**（2026-11-12 用户诉求：
      // 「吉他下方至设备栏中间空白很多」→ 放大音准方块区、吉他下移填
      // 充空白——旧 0.14 系数 + 200 封顶在 pad 竖屏留 ~109px 底部空白）。
      // 剩余 = 视口 − 设备栏占位 − 滚动 padding(28: 顶24 底4) − 固定行区
      // (228) − 琴头。窗口矮时 clamp 下限 120 → 整页滚动（保底不溢出）。
      final gaugeHeight =
          (viewport.maxHeight - (devBarBottom + devAreaHeight + 12) - 28 - 228 - headHeight)
              .clamp(120.0, 480.0);
      return SizedBox(
        height: viewport.maxHeight,
        child: Stack(children: [
          Positioned.fill(
            bottom: devBarBottom + devAreaHeight + 12,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 4),
              child: Column(children: [
        Row(children: [
          SegmentedButton<_TunerMode>(
            segments: const [
              ButtonSegment(value: _TunerMode.guitar, label: Text('吉他模式')),
              ButtonSegment(value: _TunerMode.chromatic, label: Text('半音调音器')),
            ],
            selected: {_mode},
            onSelectionChanged: (s) => setState(() => _mode = s.first),
          ),
          const Spacer(),
          IconButton(
              onPressed: () => _showA4Dialog(context, state),
              tooltip: 'A4 参考音高',
              icon: Text('A4=${state.a4.toStringAsFixed(0)}',
                  style: TextStyle(
                      fontSize: 14,
                      color: context.palette.muted,
                      fontFeatures: const [FontFeature.tabularFigures()]))),
          IconButton(
              // 右上 = 一键新建自定义（编辑器）；左上入口 = 选/管预设。
              onPressed: () async {
                final created = await showPresetEditor(context, state);
                if (created != null && mounted) {
                  await _afterCreate(this.context, state, created);
                }
              },
              tooltip: '新建自定义调弦',
              icon: Icon(Icons.add_circle_outline,
                  color: context.palette.ink)),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: InkWell(
                onTap: () => _showPresetSheet(context, state),
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  // 热区 ≥44px 高。
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(state.current.group.label,
                            style: TextStyle(
                                fontSize: 12,
                                color: context.palette.muted)),
                        const SizedBox(height: 2),
                        Row(mainAxisSize: MainAxisSize.min, children: [
                          Text(state.current.name,
                              style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: context.palette.ink)),
                          const SizedBox(width: 4),
                          Icon(Icons.expand_more,
                              size: 16, color: context.palette.muted),
                        ]),
                      ]),
                ),
              ),
            ),
          ),
          // 自动/手动开关（行尾）：开 = 自动认弦；关 = 手动（锁定当前
          // 命中的弦，未检测则锁 6 弦，随后可点钮换弦）。标签随状态切字。
          Text(_lockedString == null ? '自动' : '手动',
              style:
                  TextStyle(fontSize: 12, color: context.palette.muted)),
          Switch(
            value: _lockedString == null,
            onChanged: (auto) => setState(() => _lockedString = auto
                ? null
                : (autoIdx >= 0 ? autoIdx : 0)),
            // 样式继承主题 SwitchTheme（positive 绿轨 + 白 thumb），零本地覆盖。
          ),
        ]),
        const SizedBox(height: 8),
        // 网格区（T3/T4/T5）：调弦名行下方到琴头上方——小方格网格底 +
        // 中央参考竖线（基准）+ 固定目标环/小尖 + 随偏差滑动的指示线。
        // 2026-11-13 用户诉求：环/pill 组**垂直居中**于网格——网格区吃满
        // 剩余视口变高后内容挤上部，下半空（MainAxisAlignment.center）。
        Stack(children: [
          Positioned.fill(
            child: CustomPaint(
                painter: _GridPainter(ink: context.palette.ink)),
          ),
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
            _gaugeArea(cents.toDouble(), inTune, _freq != null,
                height: gaugeHeight),
            const SizedBox(height: 8),
            _statusPill(targetNote, cents),
          ]),
        ]),
        const SizedBox(height: 12),
        if (_mode == _TunerMode.guitar)
          SizedBox(
            height: headHeight,
            child: GuitarHeadstock(
              labels: [for (final n in state.current.strings) n.name],
              hitIndex: hitIdx,
              lockedIndex: _lockedString,
              hasPitch: _freq != null,
              cents: cents,
              onTapString: (i) => _onStringTap(state, i),
            ),
          ),
        const SizedBox(height: 4),
      ]),
            ),
          ),
          // 调弦直达按钮行（2026-12-01）：钉在设备栏正上方，仅会话活跃时。
          if (jump.active)
            Positioned(
              left: 24,
              right: 24,
              bottom: devBarBottom + devBarHeight + 8,
              child: _jumpBar(context, state, jump),
            ),
          // 设备栏钉底层（2026-11-05 重构）：贴可视底部，诊断行跟随。
          Positioned(
            left: 24,
            right: 24,
            bottom: devBarBottom,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              // 输入设备选择（长期保留）：默认设备是虚拟声卡时可一键切到真麦。
              Row(children: [
                Icon(Icons.mic_none, size: 16, color: context.palette.muted),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _selectedDeviceId,
                    // hint 占位（labelText 浮动样式与选中设备名重叠"文字
                    // 遮挡"；hint 不浮动绝不重叠）+ 放弃 isDense 给足行高。
                    decoration: InputDecoration(
                      hintText: '输入设备',
                      hintStyle: TextStyle(
                          fontSize: 14, color: context.palette.muted),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                    ),
                    style: TextStyle(
                        fontSize: 14, color: context.palette.ink),
                    dropdownColor: context.palette.panel,
                    // 展开时强制刷新一次，保证点开看到的永远是最新列表。
                    onTap: () => unawaited(_refreshDevices()),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('系统默认设备')),
                      for (final d in _devices)
                        DropdownMenuItem(
                            value: d.id,
                            child: Text(d.label,
                                overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: (id) => unawaited(_onDeviceChanged(id)),
                  ),
                ),
              ]),
              // 诊断行（I2）：默认隐藏，个人中心「调试模式」开关打开才显示。
              if (diagnostics) ...[
                const SizedBox(height: 4),
                Text(
                    'chunks:${MicPitchStream.I.chunkCount}  窗:${MicPitchStream.I.windowCount}  cs:${MicPitchStream.I.lastChunkSamples}  ws:${MicPitchStream.I.lastWindowSamples}  rms:${MicPitchStream.I.lastRms.toStringAsFixed(6)}  dev:${MicPitchStream.I.currentDeviceName ?? '-'}  on:$_micOn',
                    style: TextStyle(
                        fontSize: 12,
                        color: context.palette.muted,
                        fontFeatures: const [FontFeature.tabularFigures()])),
                Text(
                    'fmt:${MicPitchStream.I.currentFormatText}  静音窗:${MicPitchStream.I.zeroWindows}  hex:${MicPitchStream.I.lastChunkHex}',
                    style: TextStyle(
                        fontSize: 12,
                        color: context.palette.muted,
                        fontFeatures: const [FontFeature.tabularFigures()])),
                if (_lastError != null)
                  Text('err: $_lastError（重进调音页或重启应用重试）',
                      style: TextStyle(
                          fontSize: 12,
                          color: context.palette.negative,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                if (MicPitchStream.I.callbackErr.isNotEmpty) ...[
                  Text('cberr: ${MicPitchStream.I.callbackErr}',
                      style: TextStyle(
                          fontSize: 12,
                          color: context.palette.negative,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                  Text(MicPitchStream.I.callbackErrSt,
                      style: TextStyle(
                          fontSize: 10, color: context.palette.muted)),
                ],
              ],
            ]),
          ),
        ]),
      );
    });
  }

  /// 仪表区（高 96）：♭/♯ 两端；滑动目标环（不透明实底随 |cents| 渐变，
  /// 内写音分数）+ 环下小尖整体沿顶部虚拟轨道左右平滑滑动（±50 音分映射
  /// 全宽）——滑到与固定中央基准轴（网格层）重合即调准（环变绿）。
  Widget _gaugeArea(double cents, bool inTune, bool hasFreq,
      {required double height}) {
    return SizedBox(
      // 高度由页面层按屏幕自适应传入（2026-11-05：连续缩放）。
      height: height,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: cents.clamp(-50.0, 50.0)),
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
        builder: (context, anim, _) => LayoutBuilder(
            builder: (context, constraints) {
          final w = constraints.maxWidth;
          const margin = 40.0; // ♭/♯ 字宽留白
          final x = w / 2 + (anim / 50) * (w / 2 - margin);
          // 内容带（♭♯ 20 + 环 44 + 尖 8 ≈ 76）在 gauge 高度里垂直居中
          // （2026-11-13 用户诉求：环在网格居中——旧 top 0/24/68 固定
          // 顶部，gauge 撑高后内容挤上部）。
          final contentTop = (height - 76) / 2;
          return Stack(fit: StackFit.expand, children: [
            Positioned(
                top: contentTop,
                left: 0,
                right: 0,
                child: Padding(
                  // ♭/♯ 分居两端（无连线：轨道为虚拟滑动范围）。
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('♭',
                            style: TextStyle(
                                fontSize: 20, color: context.palette.muted)),
                        Text('♯',
                            style: TextStyle(
                                fontSize: 20, color: context.palette.muted)),
                      ]),
                )),
            // 滑动目标环 + 环下小尖：与中央基准轴重合即准。
            Positioned(top: contentTop + 24, left: x - 22, child: _targetRing(anim, hasFreq)),
            Positioned(top: contentTop + 68, left: x - 6, child: _needleTip()),
          ]);
        }),
      ),
    );
  }

  /// 目标环（V1）：不透明实底随 |cents| 渐变——未检测 surface 白/暗板；
  /// ≤3 positive 绿；3~25 绿→黄插值；>25 黄→红。数字色按填充亮度自适应
  /// （亮底 ink / 暗底白）；描边 3.5px 主题 ink（暗板即白描边）。
  Widget _targetRing(double animCents, bool hasFreq) {
    final abs = animCents.abs();
    final p = context.palette;
    final Color fill;
    if (!hasFreq) {
      fill = p.surface;
    } else if (abs <= 3) {
      fill = p.positive;
    } else if (abs <= 25) {
      fill = Color.lerp(p.positive, const Color(0xFFE6B800), (abs - 3) / 22)!;
    } else {
      fill = Color.lerp(const Color(0xFFE6B800), p.negative,
          ((abs - 25) / 25).clamp(0.0, 1.0))!;
    }
    final numColor = fill.computeLuminance() > 0.5 ? p.ink : Colors.white;
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: fill,
          border: Border.all(color: p.ink, width: 3.5)),
      alignment: Alignment.center,
      child: Text(hasFreq ? '${abs.round().clamp(0, 50)}' : '--',
          style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: numColor,
              fontFeatures: const [FontFeature.tabularFigures()])),
    );
  }

  Widget _needleTip() => SizedBox(
      width: 12,
      height: 8,
      child: CustomPaint(painter: _TipPainter(ink: context.palette.ink)));

  /// 状态 pill（页面主答元素）：固定深色胶囊（浅深两主题下都是深底白字，
  /// GuitarTuna 同款）——未检测显示引导文案 2 秒后淡出，检测中显示当前
  /// 音名 40px/600 白字 + 音分小字。
  Widget _statusPill(Note? targetNote, int cents) {
    return Center(
      child: AnimatedOpacity(
        opacity: targetNote != null || _showHint ? 1 : 0,
        duration: const Duration(milliseconds: 300),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          decoration: BoxDecoration(
              color: const Color(0xE6141414),
              borderRadius: BorderRadius.circular(32)),
          // 渲染分支（2026-11-13 防黑胶囊 + 2026-11-20 提示分支同病补
          // 修）：提示**保持文字内容渐隐**（此前 hint 超时切 shrink →
          // 300ms 渐隐期壳剩 padding 黑矩形一闪——用户实证）；声音断
          // 续（targetNote 短暂 null）用**上次音名**渲染——渐隐动画带
          // 着内容淡出，不闪空壳。
          child: Builder(builder: (context) {
            final note = targetNote ?? _lastNote;
            final c = targetNote != null ? cents : _lastCents;
            if (note == null) {
              // 提示文字恒渲染（可见性由外层 AnimatedOpacity 管：
              // _showHint false → opacity 0，文字带着内容淡出，壳随
              // 文字宽收缩；弹弦即刻消失路径同款）。
              return Text('弹拨任意琴弦开始调音',
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                      color: Colors.white));
            }
            return Row(mainAxisSize: MainAxisSize.min, children: [
              Text(note.label(flats: _preferFlats(note)),
                  style: TextStyle(
                      fontSize: 40,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                      fontFeatures: const [
                        FontFeature.tabularFigures()
                      ])),
              const SizedBox(width: 10),
              Text(
                  '${c.abs()} 音分 ${c > 0 ? '偏高' : c < 0 ? '偏低' : ''}',
                  style: TextStyle(
                      fontSize: 12,
                      color: Colors.white70,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]);
          }),
        ),
      ),
    );
  }


  /// 点弦块：播放参考音 + 锁定该弦；已锁定再点仅重复播音，解锁走「自动」按钮。
  void _onStringTap(TuningState state, int i) {
    unawaited(_playReference(state, i));
    if (_lockedString != i) setState(() => _lockedString = i);
  }

  /// 播放第 i 弦参考音（pluck 0.8 满幅直接播）；播完 1.3s 后释放音源，
  /// 连点各自短生命周期，不累积音源。
  Future<void> _playReference(TuningState state, int i) async {
    final src = await SoundEngine.I
        .loadPcm(pluck(state.current.strings[i].frequency(state.a4)));
    SoundEngine.I.play(src);
    unawaited(Future<void>.delayed(const Duration(milliseconds: 1300))
        .then((_) => SoundEngine.I.disposeSource(src)));
  }

  bool _preferFlats(Note n) =>
      ['A#', 'C#', 'D#', 'F#', 'G#'].contains(n.name.substring(0, n.name.length - 1));

  void _showA4Dialog(BuildContext context, TuningState state) {
    double v = state.a4;
    showDialog(context: context, builder: (_) => AlertDialog(
      title: const Text('A4 参考音高'),
      content: StatefulBuilder(builder: (context, setD) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${v.toStringAsFixed(1)} Hz'),
          Slider(value: v, min: 430, max: 450, divisions: 40,
              label: v.toStringAsFixed(1),
              onChanged: (x) => setD(() => v = x)),
        ],
      )),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () { state.setA4(v); Navigator.pop(context); },
            child: const Text('确定')),
      ],
    ));
  }

  /// 调弦直达按钮行：右对齐「返回曲谱」，其左「保存调弦」。
  /// 保存钮仅当暂存还在（保存流程走完后消失——用户定稿）。
  Widget _jumpBar(BuildContext context, TuningState state, TuningJump jump) {
    final p = context.palette;
    final hasStaging = state.staging != null;
    return Row(mainAxisAlignment: MainAxisAlignment.end, children: [
      if (hasStaging)
        OutlinedButton.icon(
          onPressed: () => _saveStaging(context, state),
          icon: const Icon(Icons.bookmark_add_outlined, size: 18),
          label: const Text('保存调弦'),
          style: OutlinedButton.styleFrom(
            foregroundColor: p.ink,
            side: BorderSide(color: p.controlBorder),
            minimumSize: const Size(0, 40),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
          ),
        ),
      if (hasStaging) const SizedBox(width: 10),
      FilledButton.icon(
        onPressed: () => _returnToScore(context, state, jump),
        icon: const Icon(Icons.queue_music_outlined, size: 18),
        label: const Text('返回曲谱'),
        style: FilledButton.styleFrom(
          backgroundColor: p.primary,
          foregroundColor: p.ground,
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    ]);
  }

  /// 「保存调弦」：编辑器（名称预填曲名、音高锁定）→ 确定后暂存改名转正。
  /// 取消/关闭编辑器 = 没保存，暂存保持原样（仍可再点保存或返回）。
  ///
  /// 编辑器确认时若撞上已有同音高调弦 → **智能复用**（不新建、切到已有
  /// 的、暂存清掉）：此时返回条目 id ≠ 暂存 id，弹提示告知用户发生了
  /// 什么——这是全流程唯一"看起来保存成功、实际没新建"的静默分支
  /// （复核建议：提示加在调用方层，文案避开"保存"字样——本次没有新
  /// 条目入库）。
  Future<void> _saveStaging(BuildContext context, TuningState state) async {
    final s = state.staging;
    if (s == null) return;
    final title = s.name.substring(
        0, s.name.length - TuningState.stagingSuffix.length);
    final saved = await showPresetEditor(context, state,
        editing: s, lockNotes: true, initialName: title);
    if (saved == null || saved.id == s.id) return; // 正常转正或取消
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('已有同音高的调弦，已为你切换：「${saved.name}」'),
        behavior: SnackBarBehavior.floating));
  }

  /// 「返回曲谱」：清会话 + 删未保存的暂存，重新打开该曲谱详情页。
  /// 详情页重建时按当前调弦刷新左上角（watch TuningState）。
  /// 清理**先于**导航完成：详情页加载会读调弦状态，不让两者赛跑。
  ///
  /// 路由栈还原为 [主界面, 曲谱库, 详情页]（与用户原来进入的路径一致）
  /// ——只 push 详情页的话，用户在曲谱里按返回会直接回主界面、跳过曲谱库。
  Future<void> _returnToScore(
      BuildContext context, TuningState state, TuningJump jump) async {
    final id = jump.scoreId;
    if (id == null) return;
    jump.end();
    await state.clearStaging();
    if (!context.mounted) return;
    final nav = Navigator.of(context, rootNavigator: true);
    nav.push(MaterialPageRoute(builder: (_) => const ScoresPage()));
    // 连续两次 push 需隔一帧（Navigator 不允许在同一帧内对未就绪的路由
    // 再 push）；曲谱库的入场动画被详情页立即盖住，视觉上直达曲谱。
    await WidgetsBinding.instance.endOfFrame;
    if (!context.mounted) return;
    nav.push(MaterialPageRoute(builder: (_) => ScoreDetailPage(scoreId: id)));
  }

  /// 预设面板「新建」后的联动（用户定稿）：用户新建的调弦与暂存**音高
  /// 一致** = 用户自行保存了它 → 删暂存、当前切到用户新建的、底部提示。
  /// 保存钮随暂存消失而消失（_jumpBar 按 staging 判定）。
  Future<void> _afterCreate(
      BuildContext context, TuningState state, TuningPreset created) async {
    final s = state.staging;
    if (s == null) return;
    final a = [for (final n in s.strings) n.name];
    final b = [for (final n in created.strings) n.name];
    if (a.length != b.length || !_listEq(a, b)) return;
    // 先切换再删暂存：反过来 clearStaging 会把 current 打回 Standard 一帧
    //（闪一下）再 select。先 select 后，删暂存时 current 已不是它、不动。
    await state.select(created);
    await state.clearStaging();
    if (!context.mounted) return;
    // 文案（2026-12-01 用户定稿）：说清"它取代了暂存、就是保存的调弦"
    // ——旧文案"已保存为你新建的"没说清这层。保存钮随暂存清掉而消失，
    // 用户不需要再点保存。
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '与你暂存的调弦相同，已用「${created.name}」作为保存的调弦'),
        behavior: SnackBarBehavior.floating));
  }

  static bool _listEq(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 预设选择浮层：尺寸随窗口取（宽 320~420、高 420~640），超出内部滚动。
  /// 删除确认走公共 confirmDeletePreset（三处入口统一）。
  void _showPresetSheet(BuildContext context, TuningState state) {
    final mq = MediaQuery.of(context);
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
            // 新建成功后做"自建同调弦 = 用户自行保存"联动（_afterCreate）。
            onCreate: () async {
              final created = await showPresetEditor(dialogContext, state);
              if (created != null && mounted) {
                await _afterCreate(this.context, state, created);
              }
            },
            onDuplicate: (t) async {
              final created =
                  await showPresetEditor(dialogContext, state, base: t);
              if (created != null && mounted) {
                await _afterCreate(this.context, state, created);
              }
            },
            // 编辑后同样联动（复核补充）：把已有预设改成与暂存同音高，
            // 语义上也是"用户保存了这个调弦"。被编辑的若就是暂存本身
            // （转正），_afterCreate 里 staging 已为 null、直接返回，不误删。
            onEdit: (t) async {
              final saved =
                  await showPresetEditor(dialogContext, state, editing: t);
              if (saved != null && mounted) {
                await _afterCreate(this.context, state, saved);
              }
            },
            onDelete: (t) => confirmDeletePreset(dialogContext, state, t),
          ),
        ),
      ),
    );
  }
}

/// 网格线与移动指示线的统一线宽（A1：两者粗细完全一致）。
const _gridStroke = 1.0;

/// 网格背景（T3）：~24px 小方格，以水平中央为轴线条不透明度从中央向
/// 两侧线性衰减至 0（GuitarTuna 深底白网格的浅/暗主题等价物——ink 基线
/// 低透明度）。设计纠正轮：全高中央竖轴恢复且固定（1.5px ink@18%，比
/// 网格清晰的"正中央"基准轴，滑动目标环与之重合即调准）。
class _GridPainter extends CustomPainter {
  _GridPainter({required this.ink});

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    const spacing = 24.0;
    const centerAlpha = 0.10; // 网格基线：中心 10%，向两侧线性衰减
    final paint = Paint()..strokeWidth = _gridStroke;
    double alphaAt(double x) =>
        centerAlpha * (1 - ((x - size.width / 2).abs() / (size.width / 2)))
            .clamp(0.0, 1.0);

    // 竖线：以水平中央为一条网格线向两侧展开。
    final half = size.width / 2;
    final kMax = (half / spacing).ceil();
    for (var k = -kMax; k <= kMax; k++) {
      final x = half + k * spacing;
      if (x <= 0 || x >= size.width) continue;
      final a = alphaAt(x);
      if (a <= 0.004) continue;
      paint.color = ink.withValues(alpha: a);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    // 横线按 24px 分段，各段取其水平中心的透明度（相位从左缘起算）。
    for (var y = spacing; y < size.height; y += spacing) {
      for (var x = 0.0; x < size.width; x += spacing) {
        final a = alphaAt(x + spacing / 2);
        if (a <= 0.004) continue;
        paint.color = ink.withValues(alpha: a);
        canvas.drawLine(
            Offset(x, y),
            Offset(math.min(x + spacing, size.width), y),
            paint);
      }
    }

    // 固定中央基准轴（1.5px，比网格清晰、比滑动环浅）。
    canvas.drawLine(
        Offset(half, 0),
        Offset(half, size.height),
        Paint()
          ..strokeWidth = 1.5
          ..color = ink.withValues(alpha: 0.18));
  }

  @override
  bool shouldRepaint(_GridPainter oldDelegate) => oldDelegate.ink != ink;
}

/// 固定目标环下方的小尖（朝下小三角，GuitarTuna 定位针样式）。
class _TipPainter extends CustomPainter {
  _TipPainter({required this.ink});

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(_TipPainter oldDelegate) => oldDelegate.ink != ink;
}
