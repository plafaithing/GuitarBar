import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../audio/guitar_audition.dart';
import '../../audio/synth.dart';
import '../../core/music/chord_catalog.dart';
import '../../core/music/fingering.dart';
import '../../core/music/note.dart';
import '../../state/tuning_state.dart';
import '../theme.dart';
import 'neck_colors.dart';

/// 和弦类型的中文显示名（与浏览目录同源）；目录里没有的后缀返回 null。
String? chordTypeName(String suffix) {
  for (final cat in chordCategories) {
    for (final sub in cat.subtypes) {
      if (sub.suffix == suffix) return sub.name;
    }
  }
  return null;
}

/// 按一套调弦生成一个和弦（根音 + 类型后缀）的全部指法。
List<ChordVoicing> chordVoicings(
    List<Note> strings, int rootPc, String suffix) {
  final c = browseChord(rootPc, suffix);
  return FingeringGenerator(strings)
      .generate(rootPc: c.rootPc, toneClasses: chordToneClasses(c));
}

/// 指法卡片的网格排布（和弦库结果网格、反查弹窗、指板音阶页共用）：
/// 420px 列宽上限自动算列——900px 宽 3 列、720px 宽 2 列、窄屏 1 列；
/// 固定行高容纳标题 + 指法图 + 可折行的按钮。
const voicingGridDelegate = SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: 420,
  mainAxisExtent: 344,
  mainAxisSpacing: 12,
  crossAxisSpacing: 12,
);

/// 一张指法卡片（2026-12 第三轮抽成共用组件）：和弦库浏览页的结果、
/// 反查弹窗、指板音阶页的"查看指法"都是它。可以同时 / 琶音 / 下扫 /
/// 上扫试听；点指法图上的弦可以听这根弦的单音。
///
/// [audition] / [source]：共享试听入口和本页面的来源 id（页面退出或关闭
/// 弹窗时按来源停止）。[color] 是卡片底色，默认与页面卡片一致。
class ChordVoicingCard extends StatelessWidget {
  const ChordVoicingCard({
    super.key,
    required this.voicing,
    required this.index,
    required this.displayName,
    required this.typeName,
    required this.rootPc,
    required this.audition,
    required this.source,
    this.color,
  });

  final ChordVoicing voicing;

  /// 第几种指法（从 0 起；第一种固定从 1 品起显示）。
  final int index;
  final String displayName;
  final String? typeName;

  /// 和弦根音（0–11）；指法图上用它标出根音所在的弦。
  final int? rootPc;
  final GuitarAudition audition;
  final String source;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final state = context.read<TuningState>();
    final v = voicing;
    return Card(
      color: color ?? palette.panel,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          // 卡片标题：和弦名 + 中文类型名 + 第几种指法（多张指法卡一眼可辨）。
          Text.rich(
            TextSpan(children: [
              TextSpan(
                  text: displayName,
                  style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: palette.ink)),
              if (typeName != null)
                TextSpan(
                    text: '  $typeName',
                    style: TextStyle(fontSize: 12, color: palette.muted)),
              TextSpan(
                  text: '  指法 ${index + 1}',
                  style: TextStyle(fontSize: 12, color: palette.muted)),
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          // 点弦试听：点指法图上某根弦，发这根弦的单音。
          GestureDetector(
            onTapUp: (d) =>
                _onDiagramTap(d.localPosition, v.frets, state, palette),
            child: SizedBox(
                width: 220,
                height: 180,
                child: CustomPaint(
                    painter: ChordDiagramPainter(
                        frets: v.frets,
                        preferLowFret: index == 0,
                        rootString: _rootStringOf(
                            v.frets, state.current.strings, rootPc),
                        palette: palette))),
          ),
          // 试听按钮：窄屏折行不溢出。
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              FilledButton.tonal(
                  onPressed: () => _playChord(state, v, PlayMode.pluckAll),
                  child: const Text('同时')),
              FilledButton.tonal(
                  onPressed: () => _playChord(state, v, PlayMode.arpeggio),
                  child: const Text('琶音')),
              FilledButton.tonal(
                  onPressed: () => _playChord(state, v, PlayMode.strumDown),
                  child: const Text('下扫')),
              FilledButton.tonal(
                  onPressed: () => _playChord(state, v, PlayMode.strumUp),
                  child: const Text('上扫')),
            ],
          ),
        ]),
      ),
    );
  }

  /// 根音所在弦：最低的、音高等于 [rootPc] 的发音弦（原位低音优先）。
  static int? _rootStringOf(
      List<int?> frets, List<Note> strings, int? rootPc) {
    if (rootPc == null) return null;
    for (var i = 0; i < frets.length && i < strings.length; i++) {
      final f = frets[i];
      if (f != null && (strings[i].midi + f) % 12 == rootPc) return i;
    }
    return null;
  }

  /// 指法图命中：按与 [ChordDiagramPainter] 同源的几何取最近的弦，发它
  /// 的单音。
  void _onDiagramTap(
      Offset local, List<int?> frets, TuningState state, GuitarBarPalette p) {
    const left = 30.0;
    final stringGap = (220 - 10 - left) / 5;
    if (local.dx < left - stringGap / 2) return;
    final s = ((local.dx - left) / stringGap).round().clamp(0, 5);
    final f = frets[s];
    if (f == null) return;
    unawaited(audition.playNote(
        source: source,
        stringNumber: 6 - s,
        midi: state.current.strings[s].midi + f,
        a4: state.a4));
  }

  void _playChord(TuningState state, ChordVoicing v, PlayMode mode) {
    unawaited(audition.playVoicing(
        source: source,
        tuning: state.current.strings,
        frets: v.frets,
        mode: mode,
        a4: state.a4));
  }
}

/// 弹窗显示一个和弦的指法卡片（与和弦库浏览页是同一套卡片，可以试听）；
/// 点弹窗外面关闭。弹窗试听用独立来源 id，关闭时停止本弹窗的声音。
Future<void> showChordVoicings(BuildContext context,
    {required String displayName,
    String? typeName,
    required int rootPc,
    required String suffix,
    required GuitarAudition audition}) async {
  const source = 'chord-voicings';
  final state = context.read<TuningState>();
  final voicings = chordVoicings(state.current.strings, rootPc, suffix);
  final p = context.palette;
  final mq = MediaQuery.of(context);
  try {
    await showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(typeName == null ? displayName : '$displayName  $typeName'),
        content: SizedBox(
          width: (mq.size.width * 0.72).clamp(320.0, 880.0),
          // 高窗口下放得下两整行卡片（每行 344 + 间距 12）。
          height: (mq.size.height * 0.74).clamp(300.0, 720.0),
          child: GridView.builder(
            gridDelegate: voicingGridDelegate,
            itemCount: voicings.length,
            itemBuilder: (_, i) => ChordVoicingCard(
                voicing: voicings[i],
                index: i,
                displayName: displayName,
                typeName: typeName,
                rootPc: rootPc,
                audition: audition,
                source: source,
                // 弹窗底色与页面卡片同色，卡片换成表面色才分得开。
                color: p.surface),
          ),
        ),
      ),
    );
  } finally {
    audition.stop(source);
  }
}

/// 横按连杆覆盖的弦区间（painter 与测试共用；规格书 2.4"相邻弦或跨越弦"）：
/// 最低按指品位 [barreFret] 出现在 ≥2 根弦上，就从最低一根横跨到最高一根
/// ——2 根相邻弦即原短杆做法；非相邻或 ≥3 根即跨越弦指型（如 Bm x24432
/// 横跨 5–1 弦），中间更高的品位照常画圆点。**跨度内不得夹空弦**——杆会
/// 把空弦压住（x2x0x2 只画两个圆点）；不弹的弦夹在中间不影响。
/// 返回 (最低弦, 最高弦) 下标（低→高，0 起）；不构成横按返回 null。
(int, int)? chordBarreSpan(List<int?> frets, int barreFret) {
  if (barreFret <= 0) return null;
  final at = <int>[
    for (var s = 0; s < frets.length && s < 6; s++)
      if (frets[s] != null && frets[s]! == barreFret) s
  ];
  if (at.length < 2) return null;
  // 两端之间要弹的弦都必须按在横按品位或更高（barreFret 已是最低按指
  // 品位，故实际只排除空弦 0）；不弹（null）不影响。
  for (var s = at.first + 1; s < at.last; s++) {
    final f = frets[s];
    if (f != null && f < barreFret) return null;
  }
  return (at.first, at.last);
}

/// 竖向小指法图（和弦卡片里的那张图）。材质与指板页一致（2026-12 第三
/// 轮）：木色底、细品丝、从 6 弦（左）到 1 弦（右）由粗到细的琴弦；只有
/// 从 1 品起显示时顶部才是粗琴枕，高把位（如从 5 品起）顶部是普通品线。
class ChordDiagramPainter extends CustomPainter {
  ChordDiagramPainter({
    required this.frets,
    required this.preferLowFret,
    required this.rootString,
    required this.palette,
  });
  final List<int?> frets;

  /// 是否固定从 1 品起显示（卡片的第一种指法）；否则从最低按指品位起。
  final bool preferLowFret;

  /// 根音所在弦（最低的根音发音弦；null = 按弦里没有根音音位）。
  final int? rootString;
  final GuitarBarPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final neck = NeckColors(palette);
    final fretted = frets.whereType<int>().where((f) => f > 0).toList();
    final minFret = preferLowFret || fretted.isEmpty
        ? 1
        : math.max(1, fretted.reduce((a, b) => a < b ? a : b));
    const visibleFrets = 5;
    final left = 30.0, right = size.width - 10;
    final top = 40.0, gap = (size.height - top - 10) / visibleFrets;
    final stringGap = (right - left) / 5;
    // 指板底色：从最左一根弦的外侧到最右一根弦的外侧。
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTRB(left - 9, top, right + 8, top + gap * visibleFrets),
            const Radius.circular(4)),
        Paint()..color = neck.bg);
    // 品线；最上面一条按起始把位决定是琴枕还是普通品线。
    final fretPaint = Paint()
      ..color = neck.fret
      ..strokeWidth = 1.0;
    for (var f = 1; f <= visibleFrets; f++) {
      final y = top + gap * f;
      canvas.drawLine(Offset(left - 9, y), Offset(right + 8, y), fretPaint);
    }
    canvas.drawLine(
        Offset(left - 9, top),
        Offset(right + 8, top),
        minFret == 1
            ? (Paint()
                ..color = palette.ink
                ..strokeWidth = 3.8)
            : (Paint()
                ..color = neck.edge
                ..strokeWidth = 1.2));
    // 琴弦：左边是 6 弦（最粗），往右到 1 弦逐渐变细。
    for (var s = 0; s < 6; s++) {
      final x = left + stringGap * s;
      canvas.drawLine(
          Offset(x, top),
          Offset(x, top + gap * visibleFrets),
          Paint()
            ..color = neck.string
            ..strokeWidth = 2.1 - s * 0.20);
    }
    if (!preferLowFret && fretted.isNotEmpty) {
      // 起始品位标在指板左上方（这一行不画在木色底上）。
      final tp = TextPainter(
          text: TextSpan(
              text: '$minFret品',
              style: TextStyle(
                  fontFamily: kUiFontFamily,
                  fontFamilyFallback: kUiFontFallback,
                  fontSize: 12,
                  color: palette.muted)),
          textDirection: TextDirection.ltr)
        ..layout();
      tp.paint(canvas, Offset(2, top + gap * 0.5));
    }
    // 横按（规格书 2.4）：最低按指品位出现在 ≥2 根弦 → 一条圆角连杆从
    // 最低横跨到最高一根（含跨越弦指型，中间更高品位照常画点）。品位取
    // 实际最低按指品位而非显示窗口起点——卡 1 固定从 1 品起窗，横按杆
    // 仍应落在真实品位行上。
    final barreFret =
        fretted.isEmpty ? 0 : fretted.reduce((a, b) => a < b ? a : b);
    final barreSpan = chordBarreSpan(frets, barreFret);
    final barreStrings = <int>{};
    const barH = 15.0, dotR = 9.0;
    if (barreSpan != null) {
      final (a, b) = barreSpan;
      final row = barreFret - minFret;
      if (row >= 0 && row < visibleFrets) {
        final y = top + gap * (row + 0.5);
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                Rect.fromLTRB(left + stringGap * a - dotR, y - barH / 2,
                    left + stringGap * b + dotR, y + barH / 2),
                const Radius.circular(barH / 2)),
            Paint()..color = palette.ink);
      }
      // 被连杆替代的圆点：跨度内所有按在横按品位上的弦。
      for (var s = a; s <= b; s++) {
        if (frets[s] == barreFret) barreStrings.add(s);
      }
    }
    // 构成音普通圆点用墨色——根音才是数据色（对齐指板页
    // "根音 dataHue、其余 ink"的语言，规格书 1.2/2.4）。
    final dot = Paint()..color = palette.ink;
    for (var s = 0; s < 6; s++) {
      final f = frets[s];
      final x = left + stringGap * s;
      if (f == null) {
        canvas.drawLine(
            Offset(x - 5, 22),
            Offset(x + 5, 32),
            Paint()
              ..color = palette.negative
              ..strokeWidth = 2);
        canvas.drawLine(
            Offset(x - 5, 32),
            Offset(x + 5, 22),
            Paint()
              ..color = palette.negative
              ..strokeWidth = 2);
      } else if (f == 0) {
        canvas.drawCircle(Offset(x, 27), 5, Paint()..color = palette.positive);
      } else {
        final row = f - minFret;
        if (row >= 0 && row < visibleFrets && !barreStrings.contains(s)) {
          canvas.drawCircle(Offset(x, top + gap * (row + 0.5)), dotR, dot);
        }
      }
    }
    // 根音点最后画在最上层：实心 dataHue + 一圈指板底色——把根音从横按
    // 杆 / 相邻标记里"抠"出来（规格书 2.4）。
    if (rootString != null && (frets[rootString!] ?? 0) > 0) {
      final row = frets[rootString!]! - minFret;
      if (row >= 0 && row < visibleFrets) {
        final c =
            Offset(left + stringGap * rootString!, top + gap * (row + 0.5));
        canvas.drawCircle(c, dotR + 4, Paint()..color = neck.bg);
        canvas.drawCircle(c, dotR, Paint()..color = palette.dataHue);
      }
    }
  }

  @override
  bool shouldRepaint(ChordDiagramPainter oldDelegate) =>
      oldDelegate.frets != frets ||
      oldDelegate.rootString != rootString ||
      oldDelegate.palette != palette;
}
