import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../audio/diag_log.dart';
import '../../build_info.dart';
import '../../core/score/dark_score_tone.dart';
import '../../core/score/ocr_text.dart';
import '../../core/stats.dart';
import '../../data/backup.dart';
import '../../data/database.dart';
import '../../data/file_export_channel.dart';
import '../../state/practice_timer.dart';
import '../../state/shortcut_settings.dart';
import '../../state/theme_settings.dart';
import '../../state/tuning_state.dart';
import '../../ui/theme.dart';
import '../../ui/tip_bar.dart';

/// 个人中心：练琴打卡（计时/统计/热力图/补卡）+ 外观/调试/播放设置 + 数据导出/导入。
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key, this.dataRoot});

  /// 恢复前快照的落盘目录（测试注入；生产不传，走 resolveDataRoot）。
  final Directory? dataRoot;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late final AppDatabase _db;
  final TextEditingController _minutesCtrl = TextEditingController();
  // H2/H4：热力图悬停或点选的日期（ValueNotifier 局部刷新，不 setState
  // 整页；触屏点选持续显示直到点其它格）。
  final ValueNotifier<DateTime?> _hoverDay = ValueNotifier(null);
  // 打卡明细展开态（默认收起，展开/收起整列表）。
  bool _showRecords = false;

  @override
  void initState() {
    super.initState();
    _db = context.read<AppDatabase>();
  }

  @override
  void dispose() {
    _minutesCtrl.dispose();
    _hoverDay.dispose();
    super.dispose();
  }

  /// 导出真机诊断日志（点按 / 准备 / 会话 / 路由事件的相对时间线）。iOS 弹
  /// 系统导出面板另存；桌面直接写到数据根 `diag/audition.log` 并提示路径。
  Future<void> _exportDiagLog(BuildContext context) async {
    final file = await DiagLog.I.attach();
    DiagLog.I.flush();
    if (isIOSPlatform) {
      final bytes =
          Uint8List.fromList(utf8.encode('${DiagLog.I.lines.join('\n')}\n'));
      await saveFileOnIOS(bytes, name: 'guitarbar-diag-${buildCommitLabel()}.log');
      return;
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(tipBar(Text(
        file == null ? '诊断日志写入失败' : '诊断日志已写入 ${file.path}')));
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeSettingsState>();
    final p = context.palette;
    // 窄屏（< 900）由 RootPage 顶栏提供「个人中心」标题，正文不再重复；
    // 宽屏（侧栏导航）才在正文里显示页标题。
    final showPageTitle = MediaQuery.sizeOf(context).width >= 900;
    // 宽屏约束（2026-12 规格书 2.6.3）：内容最宽 960 居中，与其他页面
    // 宽屏规范一致；窄屏不受影响。
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showPageTitle) ...[
              Text('个人中心', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 16),
            ],
            _groupLabel(p, '练习'),
            const SizedBox(height: 8),
            _practicePanel(p),
            const SizedBox(height: 24),
            _groupLabel(p, '偏好设置'),
            const SizedBox(height: 8),
            // 设置分组（surface 面板）。
            _panel(p, Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 外观行：窄宽度（小屏平板下半屏）下分段按钮放不下
                //（复核实测 360 宽溢出 53px）——上下排布；宽屏左右排布。
                LayoutBuilder(builder: (ctx, box) {
                  final textCol = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('外观',
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w500,
                                color: p.ink)),
                        const SizedBox(height: 2),
                        Text('跟随系统自动切换浅色/深色',
                            style: TextStyle(fontSize: 12, color: p.muted)),
                      ]);
                  final seg = SegmentedButton<ThemeMode>(
                    segments: const [
                      ButtonSegment(
                          value: ThemeMode.system, label: Text('跟随系统')),
                      ButtonSegment(
                          value: ThemeMode.light, label: Text('浅色')),
                      ButtonSegment(value: ThemeMode.dark, label: Text('深色')),
                    ],
                    selected: {theme.mode},
                    onSelectionChanged: (s) => theme.setMode(s.first),
                  );
                  if (box.maxWidth < 500) {
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          textCol,
                          const SizedBox(height: 8),
                          seg,
                        ]);
                  }
                  return Row(children: [
                    Expanded(child: textCol),
                    seg,
                  ]);
                }),
                const Divider(),
                const SizedBox(height: 4),
                // 界面缩放：整体放大字体与控件（iPad 默认 115%）。
                LayoutBuilder(builder: (ctx, box) {
                  final textCol = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('界面缩放',
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w500,
                                color: p.ink)),
                        const SizedBox(height: 2),
                        Text('整体放大字体与控件',
                            style: TextStyle(fontSize: 12, color: p.muted)),
                      ]);
                  final seg = SegmentedButton<double>(
                    segments: [
                      for (final s in ThemeSettingsState.uiScaleOptions)
                        ButtonSegment(
                            value: s, label: Text('${(s * 100).round()}%')),
                    ],
                    selected: {theme.uiScale},
                    onSelectionChanged: (s) => theme.setUiScale(s.first),
                  );
                  if (box.maxWidth < 500) {
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          textCol,
                          const SizedBox(height: 8),
                          seg,
                        ]);
                  }
                  return Row(children: [
                    Expanded(child: textCol),
                    seg,
                  ]);
                }),
                // 深色模式 PDF/图片谱护眼滤色：仅深色下显示，浅色模式整组隐藏。
                if (identical(p, darkPalette)) ...[
                  const Divider(),
                  const SizedBox(height: 4),
                  _darkScoreSettings(p, theme),
                ],
                const Divider(),
                const SizedBox(height: 4),
                // 调试模式行（I2）：控制调音页诊断行显隐。
                Row(children: [
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('调试模式',
                              style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w500,
                                  color: p.ink)),
                          const SizedBox(height: 2),
                          Text('显示调音器性能诊断数据',
                              style:
                                  TextStyle(fontSize: 12, color: p.muted)),
                        ]),
                  ),
                  Switch(
                    value: theme.debugDiagnostics,
                    onChanged: (_) => theme.toggleDebugDiagnostics(),
                  ),
                ]),
                // OCR 诊断（排查"识别不出调弦"用）：属于调试工具，放在调试
                // 模式下方，不再和数据导出/导入混在一起。
                Row(children: [
                  Expanded(
                    child: Text('查看最近一次页面识别引擎吐出的文字',
                        style: TextStyle(fontSize: 12, color: p.muted)),
                  ),
                  TextButton(
                      onPressed: _showOcrDiag, child: const Text('OCR 诊断')),
                ]),
                const Divider(),
                const SizedBox(height: 4),
                // 循环间预备拍（2026-12-02 用户需求，用户选定放设置页）：
                // AB 循环回到 A 点前是否再打一小节打点。开 = 每次回到 A
                // 前都打；关 = 每次开始播放后只在第一次回到 A 时打，之后
                // 直接续播（渐进提速换档时同样不再打）。曲谱页起播时读取
                // 同一设置。
                Row(children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                          Text('循环间预备拍',
                              style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w500,
                                  color: p.ink)),
                          const SizedBox(height: 2),
                          Text(
                              theme.countInOnLoops
                                  ? '每次回到 A 点前打一小节'
                                  : '只在第一次回到 A 点前打一小节',
                              style:
                                  TextStyle(fontSize: 12, color: p.muted)),
                        ]),
                  ),
                  Switch(
                    value: theme.countInOnLoops,
                    onChanged: theme.setCountInOnLoops,
                  ),
                ]),
                // 曲谱播放音量不在设置页（2026-12-08 用户需求）：它是播放
                // 时随时要调的，放在曲谱页的播放条上（同一份设置）。
              ],
            )),
            const SizedBox(height: 24),
            _shortcutsPanel(p),
            const SizedBox(height: 24),
            _groupLabel(p, '数据管理'),
            const SizedBox(height: 8),
            _dataPanel(p),
            const SizedBox(height: 24),
            // 构建标识（诊断包用）：同版本号的不同提交靠它区分。
            Text('构建 ${buildCommitLabel()}',
                style: TextStyle(fontSize: 12, color: p.muted)),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => unawaited(_exportDiagLog(context)),
              child: const Text('导出诊断日志'),
            ),
          ],
        ),
        ),
      ),
      ),
    );
  }

  // ---- 打卡区 ----

  Widget _groupLabel(GuitarBarPalette p, String text) => Text(text,
      style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
          color: p.muted));

  Widget _practicePanel(GuitarBarPalette p) {
    return _panel(p, Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // watch：表级响应式——停止落库/补卡/导入的任何变更自动重发，
        // 统计与热力图零手动刷新。主计时入口由全局顶栏按钮 / 侧栏计时卡
        // 提供（全页仅一处「开始练习」）；这里统计区显示本次练习的当前
        // 时长（计时中可在此停止，走同一套不足 30 秒确认）。
        StreamBuilder<List<PracticeSession>>(
          stream: _db.select(_db.practiceSessions).watch(),
          builder: (context, snap) {
            final rows = snap.data ?? const <PracticeSession>[];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _statBar(rows, p),
                const SizedBox(height: 16),
                Text('最近 90 天',
                    style: TextStyle(fontSize: 12, color: p.muted)),
                const SizedBox(height: 8),
                _heatmap(minutesPerDay(rows), p),
                const SizedBox(height: 12),
                // 打卡明细（2026-12 规格书 2.6.1）：默认收起；展开后单条
                // 可删——删错的补卡/误记录从这里清，删除经 watch 流自动
                // 重算统计、热力图与连续天数。
                InkWell(
                  onTap: () => setState(() => _showRecords = !_showRecords),
                  borderRadius: BorderRadius.circular(10),
                  child: Row(children: [
                    Icon(_showRecords ? Icons.expand_less : Icons.expand_more,
                        size: 18, color: p.muted),
                    const SizedBox(width: 6),
                    Text('最近练习记录',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: p.ink)),
                    const Spacer(),
                    Text('共 ${rows.length} 条',
                        style: TextStyle(fontSize: 12, color: p.muted)),
                  ]),
                ),
                if (_showRecords) ..._recordRows(rows, p),
              ],
            );
          },
        ),
        const Divider(),
        const SizedBox(height: 4),
        Row(children: [
          SizedBox(
            width: 96,
            child: TextField(
              controller: _minutesCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                  labelText: '分钟', isDense: true),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(onPressed: _makeUpSession, child: const Text('手动补卡')),
        ]),
      ],
    ));
  }

  Widget _statBar(List<PracticeSession> rows, GuitarBarPalette p) {
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    final monday = today0.subtract(Duration(days: today0.weekday - 1));
    final tomorrow = today0.add(const Duration(days: 1));
    // 今日、本周与热力图用同一份"每天多少分钟"（minutesPerDay），三处的
    // 数字才对得上。
    final minutes = minutesPerDay(rows);
    final baseStats = [
      ('今日（分）', (minutes[today0] ?? 0).toString()),
      ('连续（天）', streakDays(practiceDays(rows), now).toString()),
      (
        '本周（分）',
        [
          for (var i = 0; i < today0.weekday; i++)
            minutes[monday.add(Duration(days: i))] ?? 0
        ].fold(0, (a, b) => a + b).toString()
      ),
      (
        '30 天（时）',
        (totalSeconds(rows, today0.subtract(const Duration(days: 29)), tomorrow) /
                3600)
            .toStringAsFixed(1)
      ),
    ];
    // 窄宽度下放不下（复核实测 360 宽溢出 23px 的一处）——自动换行；
    // 宽屏仍一行均匀分布。「本次」在前面，显示正在进行的练习时长。
    return LayoutBuilder(builder: (ctx, box) {
      final statCols = [
        for (final s in baseStats)
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s.$1, style: TextStyle(fontSize: 12, color: p.muted)),
            // KPI 数值：displaySmall = 30/400 + tabular figures（主题角色内置）。
            Text(s.$2, style: Theme.of(context).textTheme.displaySmall),
          ]),
      ];
      // 本练习时长：计时中每秒随 Consumer 重建；计时中可在此停止。
      final currentCol = Consumer<PracticeTimer>(builder: (_, t, _) {
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            Text('本次', style: TextStyle(fontSize: 12, color: p.muted)),
            if (t.running) ...[
              const SizedBox(width: 6),
              TextButton(
                onPressed: () => unawaited(stopPracticeWithTip(context, t)),
                style: TextButton.styleFrom(
                    minimumSize: const Size(0, 24),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact),
                child: const Text('停止'),
              ),
            ],
          ]),
          Text(
            t.running ? _mmss(t.elapsedSeconds) : '0:00',
            style: Theme.of(context).textTheme.displaySmall?.copyWith(
                color: t.running ? p.dataHue : null,
                fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ]);
      });
      final cols = [currentCol, ...statCols];
      if (box.maxWidth < 500) {
        return Wrap(spacing: 24, runSpacing: 12, children: cols);
      }
      return Row(children: [
        for (final (i, c) in cols.indexed) ...[
          if (i > 0) const Spacer(),
          c,
        ],
      ]);
    });
  }

  /// 热力图：最近 90 天窗口、起始日对齐到周一（2026-12 规格书 2.6.2），
  /// 7 行固定对应周一至周日（窗口 90–96 天，最后一列仍是今天，无未来
  /// 日格）；列上方月份标签随横向滚动一起走，右下角补图例；H2 右侧
  /// 信息栏（悬停日详情 / 本周合计）不变。
  Widget _heatmap(Map<DateTime, int> minutes, GuitarBarPalette p) {
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    final rawStart = today0.subtract(const Duration(days: 89));
    final start = rawStart.subtract(Duration(days: rawStart.weekday - 1));
    final days = today0.difference(start).inDays + 1;
    // 列 = 周（7 行对应周一至周日），列数 = 窗口周数；月末列留空格补齐。
    final weeks = (days + 6) ~/ 7;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: 146, // 月份标签 16 + 4 + 7 行 × 16px + 6 × 2px 间距
                  child: SingleChildScrollView(
                    // 宽屏下周列放得下不滚；360 窄屏放不下时横向滚动
                    //（标签与列同步滚，对齐不破坏）。
                    scrollDirection: Axis.horizontal,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _monthLabels(start, weeks, p),
                          const SizedBox(height: 4),
                          Row(children: [
                            for (var c = 0; c < weeks; c++)
                              Padding(
                                padding: const EdgeInsets.only(right: 2),
                                child: Column(children: [
                                  for (var w = 0; w < 7; w++)
                                    _heatCell(
                                        c * 7 + w < days
                                            ? start.add(
                                                Duration(days: c * 7 + w))
                                            : null,
                                        c * 7 + w < days
                                            ? (minutes[start.add(Duration(
                                                    days: c * 7 + w))] ??
                                                0)
                                            : 0,
                                        p,
                                        isDark),
                                ]),
                              ),
                          ]),
                        ]),
                  ),
                ),
                const SizedBox(height: 6),
                // 图例（右下角）：少 □ ■ ■ ■ 多，四档同热力图配色。
                Align(
                  alignment: Alignment.centerRight,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('少', style: TextStyle(fontSize: 11, color: p.muted)),
                    _legendCell(0, p, isDark),
                    _legendCell(10, p, isDark),
                    _legendCell(30, p, isDark),
                    _legendCell(60, p, isDark),
                    const SizedBox(width: 1),
                    Text('多', style: TextStyle(fontSize: 11, color: p.muted)),
                  ]),
                ),
              ]),
        ),
        const SizedBox(width: 12),
        // 信息栏：悬停显示单日详情，未悬停显示本周合计。
        SizedBox(
          width: 150,
          child: ValueListenableBuilder<DateTime?>(
            valueListenable: _hoverDay,
            builder: (context, hover, _) {
              if (hover == null) {
                final weekMinutes = [
                  for (var i = 0; i < 7; i++)
                    minutes[today0.subtract(Duration(days: i))] ?? 0
                ].fold(0, (a, b) => a + b);
                return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('点选日期查看详情',
                          style:
                              TextStyle(fontSize: 12, color: p.muted)),
                      const SizedBox(height: 4),
                      Text('本周 $weekMinutes 分钟',
                          style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: p.ink,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ])),
                    ]);
              }
              final min = minutes[hover] ?? 0;
              final weekday = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'][
                  hover.weekday - 1];
              return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                        '${hover.year}-${hover.month.toString().padLeft(2, '0')}-${hover.day.toString().padLeft(2, '0')} $weekday',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: p.ink)),
                    const SizedBox(height: 4),
                    Text(min > 0 ? '$min 分钟' : '未练习',
                        style: TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w600,
                            color: _heatColor(min, p, isDark),
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ])),
                  ]);
            },
          ),
        ),
      ],
    );
  }

  /// 月份标签：月首所在的周列上方标月名（GitHub 热力图同款；同一列
  /// 出现两个月首时取靠后一个月）。
  Widget _monthLabels(DateTime start, int weeks, GuitarBarPalette p) {
    const pitch = 18.0; // 16px 列 + 2px 间距
    final labels = <int, int>{};
    for (var w = 0; w < weeks; w++) {
      for (var d = 0; d < 7; d++) {
        final day = start.add(Duration(days: w * 7 + d));
        final prev = day.subtract(const Duration(days: 1));
        if (w * 7 + d == 0 || day.month != prev.month) {
          labels[w] = day.month;
        }
      }
    }
    return SizedBox(
      height: 16,
      width: weeks * pitch,
      child: Stack(children: [
        for (final e in labels.entries)
          Positioned(
            left: e.key * pitch,
            child: Text('${e.value}月',
                style: TextStyle(fontSize: 11, color: p.muted)),
          ),
      ]),
    );
  }

  /// 色阶（2026-12 规格书 1.2.3 统一）：全档归入 dataHue 琥珀色阶，消除
  /// 浅色琥珀、深色变绿的割裂感。浅色 0 → rule；<20 → dataHue@0.3；
  /// <45 → @0.6；≥45 → 本色。深色 0 → surface；<20 → @0.28；<45 →
  /// @0.58；≥45 → 本色。
  Color _heatColor(int min, GuitarBarPalette p, bool isDark) {
    if (min == 0) return isDark ? p.surface : p.rule;
    if (isDark) {
      if (min < 20) return p.dataHue.withValues(alpha: 0.28);
      if (min < 45) return p.dataHue.withValues(alpha: 0.58);
    } else {
      if (min < 20) return p.dataHue.withValues(alpha: 0.3);
      if (min < 45) return p.dataHue.withValues(alpha: 0.6);
    }
    return p.dataHue;
  }

  /// 单日格（H3）：空格 1px palette.border 边框可见化（两主题皆可辨），
  /// 已练格维持色阶无边框；[day] 为 null = 窗口外补位格（末列空白，
  /// 不可见、不响应）。
  Widget _heatCell(DateTime? day, int min, GuitarBarPalette p, bool isDark) {
    final cell = Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        color: day == null ? null : _heatColor(min, p, isDark),
        borderRadius: BorderRadius.circular(3),
        border: day == null
            ? null
            : (min == 0 ? Border.all(color: p.border) : null),
      ),
    );
    if (day == null) return cell;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: GestureDetector(
        // H4：触屏点选（与鼠标悬停并存；点选持续显示直到点其它格）。
        onTap: () => _hoverDay.value = day,
        child: MouseRegion(
          onEnter: (_) => _hoverDay.value = day,
          onExit: (_) => _hoverDay.value = null,
          child: cell,
        ),
      ),
    );
  }

  /// 图例格：10px 小方块，四档颜色与热力图同源。
  Widget _legendCell(int min, GuitarBarPalette p, bool isDark) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: _heatColor(min, p, isDark),
            borderRadius: BorderRadius.circular(2),
            border: min == 0 ? Border.all(color: p.border) : null,
          ),
        ),
      );

  /// 打卡明细行（最新在前，最多 30 条防列表过长）：日期时段、时长、
  /// 备注 + 单条删除。
  List<Widget> _recordRows(List<PracticeSession> rows, GuitarBarPalette p) {
    final sorted = [...rows]..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    return [
      for (final r in sorted.take(30))
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Row(children: [
            Expanded(
              flex: 3,
              child: Text('${_dhm(r.startedAt)}–${_hm(r.endedAt)}',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13,
                      color: p.ink,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
            // 不足一分钟的记录按秒显示，不写成"0 分钟"。
            Text(
                r.durationSeconds < 60
                    ? '${r.durationSeconds} 秒'
                    : '${r.durationSeconds ~/ 60} 分钟',
                style: TextStyle(
                    fontSize: 12,
                    color: p.muted,
                    fontFeatures: const [FontFeature.tabularFigures()])),
            const SizedBox(width: 12),
            Expanded(
              flex: 2,
              child: Text(r.note ?? '',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: p.muted)),
            ),
            SizedBox(
              width: 36,
              height: 28,
              child: IconButton(
                tooltip: '删除此条记录',
                iconSize: 16,
                padding: EdgeInsets.zero,
                icon: Icon(Icons.delete_outline, color: p.muted),
                onPressed: () => unawaited(_deleteSession(r)),
              ),
            ),
          ]),
        ),
    ];
  }

  /// 删除单条打卡（清错误补卡/误记录的入口）；watch 流自动重算统计、
  /// 热力图与连续天数。
  Future<void> _deleteSession(PracticeSession r) async {
    await (_db.delete(_db.practiceSessions)..where((s) => s.id.equals(r.id)))
        .go();
  }

  String _hm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  String _dhm(DateTime t) =>
      '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} ${_hm(t)}';

  /// 手动补卡：选日期（当日 20:00 起算）+ 面板内输入分钟数。
  Future<void> _makeUpSession() async {
    final minutes = int.tryParse(_minutesCtrl.text.trim());
    if (minutes == null || minutes <= 0) {
      showTip(context, Text('请先输入有效的补卡分钟数'));
      return;
    }
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    final date = await showDatePicker(
        context: context,
        initialDate: today0,
        firstDate: today0.subtract(const Duration(days: 365)),
        lastDate: today0);
    if (date == null || !mounted) return;
    final start = DateTime(date.year, date.month, date.day, 20);
    await _db.into(_db.practiceSessions).insert(
        PracticeSessionsCompanion.insert(
            startedAt: start,
            endedAt: start.add(Duration(minutes: minutes)),
            durationSeconds: minutes * 60));
    _minutesCtrl.clear();
    // 落库 → practice_sessions 表的 watch 流自动重发，统计/热力图即时刷新。
  }

  // ---- 数据分组 ----

  void _showOcrDiag() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('OCR 诊断'),
        content: SizedBox(
          width: 520,
          height: 360,
          child: SingleChildScrollView(
            child: SelectableText(
              lastOcrText ?? '（本次运行还没有识别记录）',
              style: TextStyle(fontSize: 13, color: ctx.palette.ink),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _dataPanel(GuitarBarPalette p) {
    // 导出（只读）与导入（覆盖现有数据）分成两组、拉开距离，避免误点。
    // 窄宽度下按钮行放不下（复核实测 360 宽溢出 23px）——上下排布；
    // 宽屏左右排布。
    return _panel(p, LayoutBuilder(builder: (ctx, box) {
      final textCol = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('数据',
                style: TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w500, color: p.ink)),
            const SizedBox(height: 2),
            Text('JSON 备份（打卡/调弦/设置）或整库归档包（含曲谱与页图）',
                style: TextStyle(fontSize: 12, color: p.muted)),
          ]);
      final buttons = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton(
                      onPressed: _exportData, child: const Text('导出 JSON')),
                  // 整库归档（2026-12 规格书 2.6.4）：含曲谱源文件与页图，
                  // 供 Windows → iPad 完整迁移。
                  OutlinedButton(
                      onPressed: () => unawaited(_exportZip()),
                      child: const Text('导出归档包')),
                ]),
            const SizedBox(height: 10),
            Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('导入会覆盖现有数据',
                      style: TextStyle(fontSize: 12, color: p.negative)),
                  OutlinedButton(
                      onPressed: () => unawaited(_importData()),
                      child: const Text('导入 JSON')),
                  OutlinedButton(
                      onPressed: () => unawaited(_importZip()),
                      child: const Text('导入归档包')),
                ]),
          ]);
      // 阈值按按钮组的总宽取：iPad 竖屏 + 界面缩放 130% 时面板内宽约
      // 557px，放进 Row 会溢出（走查实测约 45px）。
      if (box.maxWidth < 660) {
        return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              textCol,
              const SizedBox(height: 8),
              buttons,
            ]);
      }
      return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(child: textCol),
        buttons,
      ]);
    }));
  }

  Future<void> _exportData() async {
    try {
      final ok = await exportToFile(_db);
      if (mounted && ok) {
        showTip(context, Text('已导出'));
      }
    } on PlatformException catch (e) {
      if (e.code == 'busy') return; // 导出面板已打开：忽略重复点击
      if (mounted) showTip(context, Text('导出失败: $e'));
    } catch (e) {
      if (mounted) showTip(context, Text('导出失败: $e'));
    }
  }

  /// 导入 JSON 备份：选文件 → 解析校验 → 确认对话框（列明影响范围）→
  /// 写恢复前快照 → 事务替换 → 刷新调弦/主题/快捷键状态 → 提示。
  /// 取消选择或取消确认都静默返回，不改数据。
  Future<void> _importData() async {
    try {
      final parsed = await pickBackupFile();
      if (parsed == null || !mounted) return;
      final curSessions =
          (await _db.select(_db.practiceSessions).get()).length;
      final curPresets = (await _db.select(_db.tuningPresets).get()).length;
      final curSettings = (await _db.select(_db.settings).get()).length;
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('导入 JSON 备份'),
          content: Text(
            '将覆盖现有数据：\n'
            '打卡记录 $curSessions 条（备份含 ${parsed.sessionCount} 条）\n'
            '自定义调弦 $curPresets 个（备份含 ${parsed.presetCount} 个）\n'
            '设置项 $curSettings 项（备份含 ${parsed.settingCount} 项）\n\n'
            '导入前会自动保存当前数据快照（backup-prerestore-<时间戳>.json）。'
            '${parsed.currentFallback ? '\n当前调弦在备份中无对应记录，导入后将回退为标准调弦。' : ''}',
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认导入')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      final report =
          await importJsonWithSnapshot(_db, parsed, dataRoot: widget.dataRoot);
      if (!mounted) return;
      // 导入替换了 settings/预设：同步各依赖状态（打卡流由 drift watch 刷新）。
      final tuning = context.read<TuningState?>();
      final theme = context.read<ThemeSettingsState?>();
      final shortcuts = context.read<ShortcutSettings?>();
      if (tuning != null) await tuning.load();
      if (theme != null) await theme.load();
      if (shortcuts != null) await shortcuts.load();
      if (!mounted) return;
      showTip(
          context,
          Text([
            '导入完成',
            if (report.snapshotName != null)
              '恢复前数据已存为 ${report.snapshotName}',
            if (report.currentFallback) '当前调弦已回退为标准调弦',
            '侧栏折叠与麦克风设备选择重启后生效',
          ].join('；')));
    } catch (e) {
      if (mounted) showTip(context, Text('导入失败: $e'));
    }
  }

  Future<void> _exportZip() async {
    try {
      final ok = await exportArchiveToFile(_db);
      if (mounted && ok) {
        showTip(context, Text('已导出归档包'));
      }
    } on PlatformException catch (e) {
      if (e.code == 'busy') return; // 导出面板已打开：忽略重复点击
      if (mounted) showTip(context, Text('导出失败: $e'));
    } catch (e) {
      if (mounted) showTip(context, Text('导出失败: $e'));
    }
  }

  /// 导入整库归档：恢复直接覆盖数据根的库文件与曲谱文件（覆盖前自动
  /// 备份现有数据）。库连接是启动时一次性建立的，运行中的连接仍指向
  /// 旧文件——必须重启应用才生效，用对话框明示（不能只靠 snackbar 一闪）。
  Future<void> _importZip() async {
    try {
      final ok = await importArchiveFromFile();
      if (!ok || !mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('恢复完成'),
          content: const Text(
              '整库已恢复。请关闭并重新打开 GuitarBar，恢复的数据才会生效。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('好')),
          ],
        ),
      );
    } catch (e) {
      if (mounted) showTip(context, Text('导入失败: $e'));
    }
  }

  // ---- 公共 ----

  /// 深色模式 PDF/图片谱护眼设置（仅深色下渲染）：默认效果 + 柔光亮度
  /// 与实时小样预览 + 是否允许曲谱页独立调节。
  Widget _darkScoreSettings(GuitarBarPalette p, ThemeSettingsState theme) {
    final pct = (theme.darkScoreSoftBrightness * 100).round();
    return _CollapsibleSection(
      id: 'dark-score',
      title: '暗色谱面效果',
      subtitle: '所有未单独覆盖（或关闭曲谱页调节开关）的 PDF/图片统一按此显示',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SegmentedButton<DarkScoreTone>(
            key: const Key('dark-score-tone-seg'),
            segments: [
              for (final t in DarkScoreTone.values)
                ButtonSegment(value: t, label: Text(t.fullLabel)),
            ],
            selected: {theme.darkScoreTone},
            onSelectionChanged: (s) => theme.setDarkScoreTone(s.first),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text('柔光默认亮度',
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: p.ink)),
                      const Spacer(),
                      Text('$pct%',
                          style: TextStyle(
                              fontSize: 13,
                              color: p.dataHue,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ])),
                    ],
                  ),
                  Slider(
                    key: const Key('dark-soft-brightness-slider'),
                    value: theme.darkScoreSoftBrightness
                        .clamp(darkSoftBrightnessMin, darkSoftBrightnessMax)
                        .toDouble(),
                    min: darkSoftBrightnessMin,
                    max: darkSoftBrightnessMax,
                    divisions: 38,
                    onChanged: (v) => theme.setDarkScoreSoftBrightness(v),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            _DarkScoreThumb(
                tone: theme.darkScoreTone,
                brightness: theme.darkScoreSoftBrightness),
          ],
        ),
        const SizedBox(height: 4),
        Material(
          type: MaterialType.transparency,
          child: SwitchListTile(
            key: const Key('allow-per-score-dark-tone'),
            contentPadding: EdgeInsets.zero,
            title: Text('允许在曲谱页独立调节',
                style: TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w500, color: p.ink)),
            subtitle: Text(
                '开启后可在 PDF/图片右下角按曲谱单独调整效果与柔光亮度；关闭则统一按全局默认显示',
                style: TextStyle(fontSize: 12, color: p.muted)),
            value: theme.allowPerScoreDarkTone,
            onChanged: theme.setAllowPerScoreDarkTone,
          ),
        ),
        ],
      ),
    );
  }

  /// V2：面板融底色（ground 与页面背景同色，只剩 1px 边框勾轮廓）。
  /// 圆角统一 12（2026-12 规格书 1.3：容器/卡片/面板 12px）。
  Widget _panel(GuitarBarPalette p, Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        child: child,
      );

  /// 曲谱详情页快捷键（2026-12-16 用户需求：可改键 + 多设备各自绑定）。
  /// 键帽点按进入"按下新按键"捕获；Esc 固定不可改；撞键拒绝并提示。
  Widget _shortcutsPanel(GuitarBarPalette p) {
    final sc = context.watch<ShortcutSettings?>();
    final bindings = sc?.bindings ?? kDefaultScoreShortcuts;
    return _panel(
        p,
        _CollapsibleSection(
          id: 'shortcuts',
          title: '曲谱详情页快捷键',
          subtitle: '点键帽改键；在曲谱页直接按键生效，输入框 / 对话框里不抢按键。'
              '绑定按设备各自保存。',
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (sc != null)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: sc.reset,
                  child: const Text('恢复默认'),
                ),
              ),
            for (final a in ScoreShortcut.values)
              _shortcutRow(p, a, bindings[a]!, sc),
          ]),
        ));
  }

  Widget _shortcutRow(GuitarBarPalette p, ScoreShortcut a,
      LogicalKeyboardKey key, ShortcutSettings? sc) {
    final editable = sc != null && a != ScoreShortcut.escape;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Material(
          color: p.surface,
          borderRadius: BorderRadius.circular(6),
          child: InkWell(
            key: Key('shortcut-key-${a.name}'),
            borderRadius: BorderRadius.circular(6),
            onTap: editable ? () => _rebind(a) : null,
            child: Container(
              constraints: const BoxConstraints(minWidth: 64),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: p.controlBorder),
              ),
              child: Text(scoreKeyLabel(key),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: 12,
                      color: editable ? p.ink : p.muted,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
            child: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(kScoreShortcutDesc[a]!,
              style: TextStyle(fontSize: 13, color: p.muted)),
        )),
      ]),
    );
  }

  Future<void> _rebind(ScoreShortcut a) async {
    final sc = context.read<ShortcutSettings?>();
    if (sc == null) return;
    final key = await showDialog<LogicalKeyboardKey>(
      context: context,
      builder: (_) => _CaptureKeyDialog(action: a),
    );
    if (key == null || !mounted) return;
    final conflict = await sc.rebind(a, key);
    if (!mounted) return;
    if (conflict != null) {
      showTip(context, Text(
          '「${scoreKeyLabel(key)}」已用于「${kScoreShortcutDesc[conflict]}」，未更改'));
    }
  }

  String _mmss(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// 设置页迷你谱面小样：模拟白底黑字曲谱，随默认效果与亮度实时套滤镜。
class _DarkScoreThumb extends StatelessWidget {
  const _DarkScoreThumb({required this.tone, required this.brightness});
  final DarkScoreTone tone;
  final double brightness;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget sample = const CustomPaint(
      size: Size(84, 54),
      painter: _DarkScoreSamplePainter(),
    );
    final matrix = darkScoreMatrix(tone, brightness);
    if (matrix != null) {
      sample =
          ColorFiltered(colorFilter: ColorFilter.matrix(matrix), child: sample);
    }
    return Container(
      width: 84,
      height: 54,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.border),
      ),
      child: sample,
    );
  }
}

/// 小样画的是「白底黑字谱面」内容本身（滤镜输入），不是界面颜色。
class _DarkScoreSamplePainter extends CustomPainter {
  const _DarkScoreSamplePainter();

  static const _paper = Color(0xFFFFFFFF);
  static const _ink = Color(0xFF111111);
  static const _line = Color(0xFF8A8A8A);
  static const _red = Color(0xFFD13B3B);
  static const _blue = Color(0xFF2563EB);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = _paper);
    final ink = Paint()..color = _ink;
    final line = Paint()
      ..color = _line
      ..strokeWidth = 0.7;
    final note = Paint()..color = _ink;
    // 标题与调弦行。
    canvas.drawRect(const Rect.fromLTWH(7, 6, 34, 3), ink);
    canvas.drawRect(const Rect.fromLTWH(7, 11, 48, 1.5), line);
    // 两行简化的六线谱 + 音符数字块。
    for (var g = 0; g < 2; g++) {
      final top = 19.0 + g * 17;
      for (var s = 0; s < 4; s++) {
        final y = top + s * 2.2;
        canvas.drawLine(Offset(7, y), Offset(size.width - 7, y), line);
      }
      for (var n = 0; n < 4; n++) {
        final x = 14.0 + n * 16 + g * 4;
        final y = top + ((n + g) % 4) * 2.2 - 2;
        canvas.drawRect(Rect.fromLTWH(x, y, 4, 4), note);
      }
    }
    canvas.drawRect(
        const Rect.fromLTWH(62, 27, 10, 1.5), Paint()..color = _blue);
    canvas.drawCircle(Offset(48, 24), 3.5,
        Paint()
          ..color = _red
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(covariant _DarkScoreSamplePainter oldDelegate) => false;
}

/// "按下新按键"捕获对话框：焦点自持，下一个非修饰键即结果；Esc 取消。
class _CaptureKeyDialog extends StatefulWidget {
  const _CaptureKeyDialog({required this.action});
  final ScoreShortcut action;

  @override
  State<_CaptureKeyDialog> createState() => _CaptureKeyDialogState();
}

class _CaptureKeyDialogState extends State<_CaptureKeyDialog> {
  static final _modifiers = <LogicalKeyboardKey>{
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: Text('改键：${kScoreShortcutDesc[widget.action]}'),
      content: Focus(
        autofocus: true,
        onKeyEvent: (node, e) {
          if (e is! KeyDownEvent) return KeyEventResult.handled;
          final k = e.logicalKey;
          if (k == LogicalKeyboardKey.escape) {
            Navigator.pop(context);
            return KeyEventResult.handled;
          }
          // 纯修饰键不算绑定，继续等下一个键。
          if (_modifiers.contains(k)) return KeyEventResult.handled;
          Navigator.pop(context, k);
          return KeyEventResult.handled;
        },
        child: SizedBox(
          width: 280,
          child: Text('按下新按键（Esc 取消）',
              style: TextStyle(fontSize: 14, color: p.muted)),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ],
    );
  }
}

/// 默认折叠的设置分组：点标题行展开 / 收起（2026-12-23 用户定：暗色谱面
/// 效果与曲谱详情快捷键在 iPad 上暂时用不上，先收起来）。
class _CollapsibleSection extends StatefulWidget {
  const _CollapsibleSection({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String id;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  State<_CollapsibleSection> createState() => _CollapsibleSectionState();
}

class _CollapsibleSectionState extends State<_CollapsibleSection> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: Key('collapse-${widget.id}'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(children: [
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.title,
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: p.ink)),
                      const SizedBox(height: 2),
                      Text(widget.subtitle,
                          style: TextStyle(fontSize: 12, color: p.muted)),
                    ]),
              ),
              Icon(_open ? Icons.expand_less : Icons.expand_more,
                  color: p.muted),
            ]),
          ),
        ),
      ),
      if (_open) ...[
        const SizedBox(height: 8),
        widget.child,
      ],
    ]);
  }
}
