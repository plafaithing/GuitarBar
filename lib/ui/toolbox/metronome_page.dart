import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../audio/metronome_engine.dart';
import '../../audio/sound_engine.dart';
import '../../data/database.dart';
import '../gbar_background.dart';
import '../../ui/gbar_dropdown.dart';
import '../../ui/theme.dart';

class MetronomePage extends StatefulWidget {
  const MetronomePage({super.key});
  @override
  State<MetronomePage> createState() => _MetronomePageState();
}

class _MetronomePageState extends State<MetronomePage> {
  late final MetronomeEngine _engine = MetronomeEngine(SoundEngine.I);
  final _taps = <DateTime>[];
  Timer? _stepTimer;

  // —— 参数持久化（规格书 2.3）：settings 表键 metronomeBpm/Beats/Sub。
  // 无 provider 的测试环境（_db 为 null）照常工作，只是不落盘。
  AppDatabase? _db;
  Timer? _persistTimer;

  static const _timeSigs = [(2, '2/4'), (3, '3/4'), (4, '4/4'), (6, '6/8')];
  static const _subs = [(1, '四分'), (2, '八分'), (3, '三连音'), (4, '十六分')];

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  /// 进页面读回上次设置；读不到（首次使用/测试环境）保持默认。
  Future<void> _loadSettings() async {
    final AppDatabase db;
    try {
      db = context.read<AppDatabase>();
    } catch (_) {
      return; // 测试环境没有 provider：保持默认参数
    }
    final rows = await (db.select(db.settings)
            ..where((t) => t.key.isIn(const [
                  'metronomeBpm',
                  'metronomeBeats',
                  'metronomeSub',
                ])))
        .get();
    if (!mounted) return;
    _db = db;
    final map = {for (final r in rows) r.key: r.value};
    final bpm = double.tryParse(map['metronomeBpm'] ?? '');
    final beats = int.tryParse(map['metronomeBeats'] ?? '');
    final sub = int.tryParse(map['metronomeSub'] ?? '');
    if (bpm == null && beats == null && sub == null) return;
    final cfg = _engine.cfg;
    setState(() {
      _engine.cfg = MetronomeConfig(
          bpm: (bpm ?? cfg.bpm).clamp(30, 240).toDouble(),
          beatsPerBar: beats ?? cfg.beatsPerBar,
          subdivision: sub ?? cfg.subdivision);
    });
  }

  /// 参数变化即持久化（防抖 400ms：长按步进每 100ms 一次，不逐次写库）。
  void _persist() {
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 400), _writeSettings);
  }

  Future<void> _writeSettings() async {
    final db = _db;
    if (db == null) return;
    final cfg = _engine.cfg;
    try {
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(
              key: 'metronomeBpm', value: cfg.bpm.round().toString()));
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(
              key: 'metronomeBeats', value: cfg.beatsPerBar.toString()));
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(
              key: 'metronomeSub', value: cfg.subdivision.toString()));
    } catch (_) {
      // 卸载瞬间 db 可能已关闭（关机序列/测试 teardown 先走）：落盘失败
      // 不致命，静默放弃。
    }
  }

  @override
  void dispose() {
    _stepTimer?.cancel();
    // 防抖未落盘的最后一次改动随手写掉（db 不依赖本页 context）。
    _persistTimer?.cancel();
    unawaited(_writeSettings());
    _engine.stop(); // Task 11 审查要求：离开页面必须停引擎
    super.dispose();
  }

  Future<void> _toggle() async {
    try {
      _engine.running ? await _engine.stop() : await _engine.start();
    } catch (e) {
      // 设备起不来必须可见，不能停在"看起来在播、实际无声"。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('启动失败：$e')));
      }
    }
    if (mounted) setState(() {});
  }

  /// 步进（T1）：单击 ±1、长按 100ms 连续；clamp 到转盘域 30–240。
  void _stepBpm(int d) {
    final cfg = _engine.cfg;
    setState(() => _engine.cfg = MetronomeConfig(
        bpm: (cfg.bpm + d).clamp(30, 240).toDouble(),
        beatsPerBar: cfg.beatsPerBar,
        subdivision: cfg.subdivision));
    _persist();
  }

  /// 步进圆钮（40px 圆、1.5px ink 描边、透明底；长按连续步进）。运行中
  /// 不再禁用——引擎已改为前瞻逐拍调度，实时变速。
  Widget _stepButton(IconData icon, int d) {
    return GestureDetector(
      onTap: () => _stepBpm(d),
      onLongPressStart: (_) {
        _stepTimer?.cancel();
        _stepTimer = Timer.periodic(
            const Duration(milliseconds: 100), (_) => _stepBpm(d));
      },
      onLongPressEnd: (_) => _stepTimer?.cancel(),
      onLongPressCancel: () => _stepTimer?.cancel(),
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: context.palette.ink, width: 1.5)),
        alignment: Alignment.center,
        child: Icon(icon, size: 20, color: context.palette.ink),
      ),
    );
  }

  /// 转盘角度 → BPM 反算（点按/拖动共用）。底部开口区返回 null：
  /// 点按按封顶 240 处理（原语义），拖动按"不越界"处理（保持当前值）。
  double? _bpmFromLocal(Offset local, double dial) {
    final c = dial / 2;
    final v = local - Offset(c, c);
    var a = math.atan2(v.dy, v.dx); // [-π, π]，顺时针为正
    const start = 2 * math.pi * 120 / 360; // 左下起点（30 BPM）
    const sweep = 2 * math.pi * 300 / 360; // 300° 弧
    while (a < start) {
      a += 2 * math.pi;
    }
    if (a > start + sweep) return null; // 底部开口区
    return 30 + (a - start) / sweep * 210;
  }

  /// 转盘点按（T2 v1）：角度反算 BPM（30–240 线性映射 300° 弧），取整；
  /// 开口区封顶 240（原语义）。
  void _dialTapUp(TapUpDetails d, double dial) {
    _setBpm(_bpmFromLocal(d.localPosition, dial) ?? 240.0);
  }

  /// 圆球拖动（2026-11-05 用户需求）：从指示圈附近按下才进入拖动模式，
  /// 拖动中连续反算 BPM（抓取阈值 24px，覆盖圆球半径 10 + 手指容差）。
  bool _draggingBall = false;

  void _dialPanStart(DragStartDetails d, double dial) {
    final c = dial / 2;
    final radius = dial / 2 - 18;
    final a = _MetronomeDialPainter.angleOf(_engine.cfg.bpm);
    final marker = Offset(c, c) +
        Offset(math.cos(a), math.sin(a)) * (radius - 5);
    _draggingBall =
        (d.localPosition - marker).distance <= 24;
    if (_draggingBall) _bpmFromLocal(d.localPosition, dial); // 预热无副作用
  }

  void _dialPanUpdate(DragUpdateDetails d, double dial) {
    if (!_draggingBall) return;
    final bpm = _bpmFromLocal(d.localPosition, dial);
    if (bpm != null) _setBpm(bpm);
  }

  void _setBpm(double raw) {
    final cfg = _engine.cfg;
    setState(() => _engine.cfg = MetronomeConfig(
        bpm: raw.round().clamp(30, 240).toDouble(),
        beatsPerBar: cfg.beatsPerBar,
        subdivision: cfg.subdivision));
    _persist();
  }

  void _tap() {
    _taps.add(DateTime.now());
    if (_taps.length > 8) _taps.removeAt(0);
    final bpm = bpmFromTaps(_taps);
    if (bpm > 0) {
      setState(() => _engine.cfg = MetronomeConfig(
          bpm: bpm.clamp(30, 240).toDouble(),
          beatsPerBar: _engine.cfg.beatsPerBar,
          subdivision: _engine.cfg.subdivision));
      _persist();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final cfg = _engine.cfg;
    // 转盘直径：可用宽 0.9，上限 340（页面竖向预算内）。
    return GbarBackground(
      // 光晕包在页面最外层：顶栏和内容区贯通，不再被顶栏截断。
      child: Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: const Text('节拍器')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        // 竖向可滚动：矮窗口（如桌面 600px 高）下转盘 + 参数区放不下时
        // 不溢出（规格书交付标准 3：跨屏幕零溢出）。
        child: SingleChildScrollView(
          child: Column(children: [
          // T1 步进行：− / 大号 BPM / +，下方小字。运行中照常可步进。
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            _stepButton(Icons.remove, -1),
            const SizedBox(width: 24),
            Text(cfg.bpm.toStringAsFixed(0),
                style: TextStyle(
                    fontSize: 56,
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                    fontFeatures: const [FontFeature.tabularFigures()])),
            const SizedBox(width: 24),
            _stepButton(Icons.add, 1),
          ]),
          Text('每分钟节拍数',
              style: TextStyle(fontSize: 12, color: palette.muted)),
          const SizedBox(height: 16),
          // T2 转盘（currentTick 驱动：已过刻度按小节进度点亮 dataHue、
          // 循环回绕；停止时恒 0 全 muted）+ 中央播放键（1.2 第 2 条：
          // 中心按钮 / 已过刻度 / 指示圈统一 dataHue，小节首拍强闪光
          // negative，不再大面积用绿）。
          ValueListenableBuilder<int>(
            valueListenable: _engine.currentTick,
            builder: (_, tick, _) => LayoutBuilder(builder: (context, c) {
              final dial = math.min(c.maxWidth * 0.9, 340.0);
              // tick 为细分粒度序号：小节内进度 = (beat + 细分进度) / 拍数。
              final beatInBar =
                  tick < 0 ? 0 : (tick ~/ cfg.subdivision) % cfg.beatsPerBar;
              final subInBeat = tick < 0 ? 0 : tick % cfg.subdivision;
              final beatProgress = tick < 0
                  ? 0.0
                  : (beatInBar + subInBeat / cfg.subdivision) / cfg.beatsPerBar;
              final flashIsDownbeat =
                  tick >= 0 && beatInBar == 0 && subInBeat == 0;
              // F2：闪光衰减——key 绑 currentTick，每次 tick 变化重启动画
              // （begin 1.0 → end 0.0）；停止时 tick 不变、动画走完停在 0
              // （全 muted）。
              return SizedBox(
                width: dial,
                height: dial,
                child: GestureDetector(
                  // 运行中照常点按/拖圆球调 BPM（前瞻调度实时生效）。
                  onTapUp: (d) => _dialTapUp(d, dial),
                  onPanStart: (d) => _dialPanStart(d, dial),
                  onPanUpdate: (d) => _dialPanUpdate(d, dial),
                  onPanEnd: (_) => _draggingBall = false,
                  child: Stack(fit: StackFit.expand, children: [
                    TweenAnimationBuilder<double>(
                      key: ValueKey(tick),
                      tween: Tween(begin: 1.0, end: 0.0),
                      duration:
                          Duration(milliseconds: (60000 / cfg.bpm).round()),
                      builder: (_, flash, _) => CustomPaint(
                        painter: _MetronomeDialPainter(
                            bpm: cfg.bpm.clamp(30, 240).toDouble(),
                            beatProgress: beatProgress,
                            flash: flash,
                            flashIsDownbeat: flashIsDownbeat,
                            palette: palette),
                      ),
                    ),
                    Center(
                      child: IconButton(
                        onPressed: _toggle,
                        iconSize: 96, // 2026-11-05 用户反馈：放大 1 倍
                        constraints: const BoxConstraints(
                            minWidth: 160, minHeight: 160),
                        padding: EdgeInsets.zero,
                        icon: Icon(
                            _engine.running ? Icons.pause : Icons.play_arrow,
                            color: palette.dataHue),
                      ),
                    ),
                  ]),
                ),
              );
            }),
          ),
          const SizedBox(height: 16),
          // 拍号 / 细分 / Tap / 静音小节：Wrap 折行防窄屏溢出（规格书 2.3）；
          // 下拉统一 GbarDropdown（1.3），运行中不再禁用。
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 16,
            runSpacing: 12,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('拍号', style: TextStyle(fontSize: 12, color: palette.muted)),
              GbarDropdown<int>(
                value: cfg.beatsPerBar,
                items: [
                  for (final (b, l) in _timeSigs)
                    DropdownMenuItem(value: b, child: Text(l))
                ],
                onChanged: (b) {
                  if (b == null) return;
                  setState(() => _engine.cfg = MetronomeConfig(
                      bpm: cfg.bpm,
                      beatsPerBar: b,
                      subdivision: cfg.subdivision));
                  _persist();
                },
              ),
              Text('细分', style: TextStyle(fontSize: 12, color: palette.muted)),
              GbarDropdown<int>(
                value: cfg.subdivision,
                items: [
                  for (final (s, l) in _subs)
                    DropdownMenuItem(value: s, child: Text(l))
                ],
                onChanged: (s) {
                  if (s == null) return;
                  setState(() => _engine.cfg = MetronomeConfig(
                      bpm: cfg.bpm,
                      beatsPerBar: cfg.beatsPerBar,
                      subdivision: s));
                  _persist();
                },
              ),
              OutlinedButton.icon(
                  onPressed: _tap,
                  icon: const Icon(Icons.back_hand, size: 16),
                  label: const Text('Tap 点速')),
              // 静音小节（规格书 2.3）：每 4 小节静音第 4 小节，只亮灯不出声。
              Row(mainAxisSize: MainAxisSize.min, children: [
                Text('每 4 小节静音第 4 小节',
                    style: TextStyle(fontSize: 12, color: palette.muted)),
                Switch(
                    value: _engine.muteFourthBar,
                    onChanged: (v) =>
                        setState(() => _engine.muteFourthBar = v)),
              ]),
            ],
          ),
        ]),
        ),
      ),
      ),
    );
  }
}

/// 节拍器转盘（T2）：210 根密集细刻度覆盖 300°（底部 60° 开口），30–240
/// BPM 线性映射（30 左下起点、240 右下终点、顺时针经顶），五档主刻度标签，
/// 当前 BPM 处 dataHue 指示圈（20px、3px 描边、透明芯）。纯显示，点按
/// 反算在页面层。
class _MetronomeDialPainter extends CustomPainter {
  _MetronomeDialPainter({
    required this.bpm,
    required this.beatProgress,
    required this.flash,
    required this.flashIsDownbeat,
    required this.palette,
  });

  final double bpm;

  /// 当前小节内已过进度（0..1，拍级 + 细分折算）；0 = 停止/小节头
  /// （全 muted），随拍推进已过刻度点亮 dataHue、循环回绕。
  final double beatProgress;

  /// F2：拍闪光强度（0..1，Tween 1→0 按拍时长衰减；停止恒 0）。
  final double flash;

  /// F2：本次闪光是否小节头拍（negative 强闪光）——其余拍 dataHue。
  final bool flashIsDownbeat;

  final GuitarBarPalette palette;

  static const _start = 2 * math.pi * 120 / 360; // 左下起点（30 BPM）
  static const _sweep = 2 * math.pi * 300 / 360; // 300° 弧

  /// BPM → 弧上角度（canvas 角，顺时针为正）。
  static double angleOf(double bpm) =>
      _start + (bpm - 30) / 210 * _sweep;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 18;

    // 密集刻度环（已过段 dataHue + F2 整环闪光：全环向闪光色 lerp
    // （flash×0.8），按拍时长衰减回基准色，循环跳动）。
    // 2026-11-05 用户反馈：刻度放大——加长（10→15px）加粗（1.0→1.6，
    // 已过段 2.6），密集细线更醒目。
    final flashColor =
        flashIsDownbeat ? palette.negative : palette.dataHue;
    for (var i = 0; i < 210; i++) {
      final prog = i / 210;
      final lit = beatProgress > 0 && prog <= beatProgress;
      final base = lit ? palette.dataHue : palette.muted;
      final a = _start + i / 210 * _sweep;
      final dir = Offset(math.cos(a), math.sin(a));
      canvas.drawLine(
          center + dir * (radius - 15),
          center + dir * radius,
          Paint()
            ..strokeWidth = lit ? 2.6 : 1.6
            ..color = Color.lerp(base, flashColor, flash * 0.8)!);
    }

    // 主刻度标签（角度位置内侧）。
    for (final b in const [30.0, 75.0, 135.0, 195.0, 240.0]) {
      final a = angleOf(b);
      final pos = center + Offset(math.cos(a), math.sin(a)) * (radius - 28);
      final tp = TextPainter(
          text: TextSpan(
              text: b.toStringAsFixed(0),
              style: TextStyle(
                  fontSize: 12,
                  color: palette.muted,
                  fontFeatures: const [FontFeature.tabularFigures()])),
          textDirection: TextDirection.ltr)
        ..layout();
      tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
    }

    // 指示圈标记（当前 BPM 角度位置）。
    final a = angleOf(bpm);
    final marker = center + Offset(math.cos(a), math.sin(a)) * (radius - 5);
    canvas.drawCircle(
        marker,
        10,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = palette.dataHue);
  }

  @override
  bool shouldRepaint(_MetronomeDialPainter oldDelegate) =>
      oldDelegate.bpm != bpm ||
      oldDelegate.beatProgress != beatProgress ||
      oldDelegate.flash != flash ||
      oldDelegate.flashIsDownbeat != flashIsDownbeat ||
      oldDelegate.palette != palette;
}
