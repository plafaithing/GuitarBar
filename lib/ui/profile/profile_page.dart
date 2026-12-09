import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/stats.dart';
import '../../data/backup.dart';
import '../../data/database.dart';
import '../../state/practice_timer.dart';
import '../../state/theme_settings.dart';
import '../../ui/theme.dart';
import '../../ui/tip_bar.dart';

/// 个人中心：练琴打卡（计时/统计/热力图/补卡）+ 外观/调试/播放设置 + 数据导出/导入。
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late final AppDatabase _db;
  final TextEditingController _minutesCtrl = TextEditingController();
  // H2/H4：热力图悬停或点选的日期（ValueNotifier 局部刷新，不 setState
  // 整页；触屏点选持续显示直到点其它格）。
  final ValueNotifier<DateTime?> _hoverDay = ValueNotifier(null);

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

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeSettingsState>();
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('个人中心', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            _practicePanel(p),
            const SizedBox(height: 24),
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
            _dataPanel(p),
          ],
        ),
      ),
    );
  }

  // ---- 打卡区 ----

  Widget _practicePanel(GuitarBarPalette p) {
    return _panel(p, Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          // 主按钮：running 时展示实时计时（每秒随 Consumer 重建）。
          Consumer<PracticeTimer>(builder: (_, t, _) {
            return FilledButton.icon(
              // 用户反馈：positive 绿太突兀 → 浅色钮（白底墨字/暗板深底浅字，
              // 随 palette 自适应）；running 只变图标/文字。
              style: FilledButton.styleFrom(
                  backgroundColor: context.palette.surface,
                  foregroundColor: context.palette.ink,
                  side: BorderSide(color: context.palette.border)),
              onPressed: () => unawaited(t.running ? t.stop() : t.start()),
              icon: Icon(t.running ? Icons.stop : Icons.play_arrow),
              label: Text(t.running
                  ? '停止（${_mmss(t.elapsedSeconds)}）'
                  : '开始练习'),
            );
          }),
        ]),
        const SizedBox(height: 16),
        // watch：表级响应式——停止落库/补卡/导入的任何变更自动重发，
        // 统计与热力图零手动刷新。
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
    final stats = [
      (
        '今日（分）',
        (totalSeconds(rows, today0, tomorrow) ~/ 60).toString()
      ),
      ('连续（天）', streakDays(practiceDays(rows), now).toString()),
      (
        '本周（分）',
        (totalSeconds(rows, monday, monday.add(const Duration(days: 7))) ~/ 60)
            .toString()
      ),
      (
        '30 天（时）',
        (totalSeconds(rows, today0.subtract(const Duration(days: 29)), tomorrow) /
                3600)
            .toStringAsFixed(1)
      ),
    ];
    // 窄宽度下四列放不下（复核实测 360 宽溢出 23px 的一处）——自动换行
    // 成两行两列；宽屏仍一行四列均匀分布。
    return LayoutBuilder(builder: (ctx, box) {
      final cols = [
        for (final s in stats)
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s.$1, style: TextStyle(fontSize: 12, color: p.muted)),
            // KPI 数值：displaySmall = 30/400 + tabular figures（主题角色内置）。
            Text(s.$2, style: Theme.of(context).textTheme.displaySmall),
          ]),
      ];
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

  /// 热力图：最近 90 天（滚动窗口，不按周对齐），横向 GridView，7 行；
  /// H2：右侧信息栏（悬停日详情 / 本周合计）。
  Widget _heatmap(Map<DateTime, int> minutes, GuitarBarPalette p) {
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    final start = today0.subtract(const Duration(days: 89));
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: SizedBox(
            height: 124, // 7 行 × 16px + 6 × 2px 间距
            child: GridView.count(
              scrollDirection: Axis.horizontal,
              crossAxisCount: 7,
              mainAxisSpacing: 2,
              crossAxisSpacing: 2,
              children: [
                for (var i = 0; i < 90; i++)
                  GestureDetector(
                    // H4：触屏点选（与鼠标悬停并存；点选持续显示直到点其它格）。
                    onTap: () =>
                        _hoverDay.value = start.add(Duration(days: i)),
                    child: MouseRegion(
                      onEnter: (_) =>
                          _hoverDay.value = start.add(Duration(days: i)),
                      onExit: (_) => _hoverDay.value = null,
                      child: _heatCell(
                          start.add(Duration(days: i)),
                          minutes[start.add(Duration(days: i))] ?? 0,
                          start.add(Duration(days: i)).isAfter(today0),
                          p,
                          isDark),
                    ),
                  ),
              ],
            ),
          ),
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
                      Text('悬停查看单日',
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
                            color: _heatColor(min, p, false, isDark),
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

  /// 色阶（H1 按主题分支）：浅色 0 → rule；<20 分 → dataHue@0.3；<45 →
  /// @0.6；≥45 → 全量。深色实底绿阶梯（GitHub 深色同款）：0 → surface；
  /// <20 → 0xFF1B3A2A；<45 → 0xFF1F5C3D；≥45 → positive。
  Color _heatColor(int min, GuitarBarPalette p, bool future, bool isDark) {
    if (isDark) {
      if (future || min == 0) return p.surface;
      if (min < 20) return const Color(0xFF1B3A2A);
      if (min < 45) return const Color(0xFF1F5C3D);
      return p.positive;
    }
    if (future || min == 0) return p.rule;
    if (min < 20) return p.dataHue.withValues(alpha: 0.3);
    if (min < 45) return p.dataHue.withValues(alpha: 0.6);
    return p.dataHue;
  }

  /// 单日格（H3）：空格 1px palette.border 边框可见化（两主题皆可辨），
  /// 已练格维持色阶无边框。
  Widget _heatCell(DateTime day, int min, bool future, GuitarBarPalette p,
      bool isDark) {
    final empty = future || min == 0;
    return Container(
      decoration: BoxDecoration(
        color: _heatColor(min, p, future, isDark),
        borderRadius: BorderRadius.circular(3),
        border: empty ? Border.all(color: p.border) : null,
      ),
    );
  }

  /// 手动补卡：选日期（当日 20:00 起算）+ 面板内输入分钟数。
  Future<void> _makeUpSession() async {
    final minutes = int.tryParse(_minutesCtrl.text.trim());
    if (minutes == null || minutes <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
          tipBar(Text('请先输入有效的补卡分钟数')));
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

  Widget _dataPanel(GuitarBarPalette p) {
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
            Text('练习记录与调弦预设导出为 JSON 备份',
                style: TextStyle(fontSize: 12, color: p.muted)),
          ]);
      final buttons = Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton(
                onPressed: _exportData, child: const Text('导出 JSON')),
            OutlinedButton(
                onPressed: () => unawaited(_importData()),
                child: const Text('导入 JSON')),
          ]);
      if (box.maxWidth < 500) {
        return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              textCol,
              const SizedBox(height: 8),
              buttons,
            ]);
      }
      return Row(children: [
        Expanded(child: textCol),
        buttons,
      ]);
    }));
  }

  Future<void> _exportData() async {
    final ok = await exportToFile(_db);
    if (mounted && ok) {
      ScaffoldMessenger.of(context)
          .showSnackBar(tipBar(Text('已导出')));
    }
  }

  /// 导入 JSON 备份：backup.dart 契约——失败会抛异常（事务整体回滚，
  /// 数据库保持原状），此处 catch 并向用户提示失败原因；取消选择静默返回。
  Future<void> _importData() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final ok = await importFromFile(_db);
      if (ok) {
        messenger.showSnackBar(tipBar(Text('导入完成')));
        // 导入替换练习记录表 → watch 流自动重发，统计/热力图同步刷新。
      }
    } catch (e) {
      messenger.showSnackBar(tipBar(Text('导入失败: $e')));
    }
  }

  // ---- 公共 ----

  /// V2：面板融底色（ground 与页面背景同色，只剩 1px 边框勾轮廓）。
  Widget _panel(GuitarBarPalette p, Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.border),
        ),
        child: child,
      );

  String _mmss(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}
