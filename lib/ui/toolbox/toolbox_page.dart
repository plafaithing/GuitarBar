import 'dart:async';

import 'package:drift/drift.dart' show BaseAggregate, OrderingTerm, TypedResult;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/score/score_repository.dart';
import '../../data/database.dart';
import '../scores/score_detail_page.dart';
import '../scores/scores_page.dart';
import '../theme.dart';
import 'chord_page.dart';
import 'fretboard_page.dart';
import 'metronome_page.dart';

/// 工具箱容器：窄屏是工具长条（行高 56）；宽度 >= 720 时排成两列卡片。
/// 2.0 评审：以跟谱练习为主，曲谱库排第一并给「继续上次曲谱」入口；
/// 空库时给导入入口。
class ToolboxPage extends StatefulWidget {
  const ToolboxPage({super.key, this.repoFactory});

  /// 曲谱详情页的仓库工厂（测试注入用；null = 走默认 path_provider 路径）。
  final ScoreRepository Function()? repoFactory;

  @override
  State<ToolboxPage> createState() => _ToolboxPageState();
}

class _ToolboxPageState extends State<ToolboxPage> {
  /// 曲谱库里未删除的曲谱数（曲谱库卡片的副标题用）；读不到时不显示。
  int? _scoreCount;
  StreamSubscription<TypedResult>? _scoreCountSub;

  /// 最近打开（没打开过则最近导入）的曲谱：「继续上次曲谱」入口用。
  ({int id, String title})? _lastScore;
  StreamSubscription<List<Score>>? _lastScoreSub;

  @override
  void initState() {
    super.initState();
    _watchScoreCount();
    _watchLastScore();
  }

  @override
  void dispose() {
    _scoreCountSub?.cancel();
    _lastScoreSub?.cancel();
    super.dispose();
  }

  /// 监听曲谱库的曲数：导入、删除、恢复备份之后曲谱表一变就自动更新，
  /// 不用等回到这一页再重读。
  void _watchScoreCount() {
    try {
      final db = context.read<AppDatabase>();
      _scoreCountSub = (db.selectOnly(db.scores)
            ..addColumns([db.scores.id.count()])
            ..where(db.scores.deletedAt.isNull()))
          .watchSingle()
          .listen((row) {
        if (mounted) {
          setState(() => _scoreCount = row.read(db.scores.id.count()));
        }
      }, onError: (Object _) {
        // 查询出错：副标题不带曲数即可。
      });
    } on ProviderNotFoundException {
      // 没有提供数据库（测试环境）：副标题不带曲数。
    }
  }

  /// 监听最近打开的曲谱：删除它（回收站/列表删除）后入口随即消失。
  void _watchLastScore() {
    try {
      final db = context.read<AppDatabase>();
      _lastScoreSub = (db.select(db.scores)
            ..where((s) => s.deletedAt.isNull())
            ..orderBy([
              (s) => OrderingTerm.desc(s.lastOpenedAt),
              (s) => OrderingTerm.desc(s.id),
            ])
            ..limit(1))
          .watch()
          .listen((rows) {
        if (!mounted) return;
        final r = rows.isEmpty ? null : rows.first;
        setState(() =>
            _lastScore = r == null ? null : (id: r.id, title: r.title));
      }, onError: (Object _) {});
    } on ProviderNotFoundException {
      // 没有数据库：不显示继续入口。
    }
  }

  void _continueLastScore() {
    final last = _lastScore;
    if (last == null) return;
    Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => ScoreDetailPage(
                scoreId: last.id, repoFactory: widget.repoFactory)));
  }

  @override
  Widget build(BuildContext context) {
    final scoreCount = _scoreCount;
    final last = _lastScore;
    final empty = scoreCount == 0;
    // V1：独立长条按钮（各自一块，间距 12）——整块面板容器已去。
    Widget tool(IconData icon, String title, String subtitle, Widget page) =>
        _ToolCard(
            icon: icon,
            title: title,
            subtitle: subtitle,
            onTap: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => page)));
    final tools = [
      tool(Icons.library_music_outlined, '曲谱库',
          scoreCount == null
              ? 'GTP 导入播放 · 图片/PDF 查看器'
              : '已收录 $scoreCount 首 · GTP 导入播放 · 图片/PDF 查看器',
          const ScoresPage()),
      tool(Icons.music_note_outlined, '和弦库',
          '按根音查指法 · 随调弦联动 · 四种试听', const ChordPage()),
      tool(Icons.piano_outlined, '指板音阶', '根音+音阶 · 随调弦联动 · 点按发声',
          const FretboardPage()),
      tool(Icons.av_timer_outlined, '节拍器', '细分拍 · Tap 点速',
          const MetronomePage()),
    ];
    // 继续上次曲谱：有曲谱时才显示（放在最上面，跟谱练习的第一入口）。
    final continueCard = last == null
        ? null
        : _ToolCard(
            key: const Key('continue-last-score'),
            icon: Icons.play_circle_outline,
            title: '继续上次曲谱',
            subtitle: last.title,
            accent: true,
            onTap: _continueLastScore,
          );
    final cards = [?continueCard, ...tools];
    // 空库：给一个直接进入导入的入口（曲谱库页的空态有「导入第一份曲谱」）。
    final emptyImport = empty
        ? Padding(
            padding: const EdgeInsets.only(top: 4),
            child: FilledButton.tonalIcon(
              key: const Key('toolbox-import-first'),
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const ScoresPage())),
              icon: const Icon(Icons.upload_file, size: 18),
              label: const Text('导入第一份曲谱'),
            ),
          )
        : null;
    return LayoutBuilder(builder: (context, c) {
      if (c.maxWidth < 720) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(children: [
            ...cards,
            if (emptyImport != null)
              Align(alignment: Alignment.centerLeft, child: emptyImport),
          ]),
        );
      }
      return Padding(
        padding: const EdgeInsets.all(24),
        // 宽屏页标题与个人中心同款（24px / 600，顶距 24）；窄屏（< 900）
        // 由 RootPage 顶栏提供标题，正文不再重复。
        child: SingleChildScrollView(
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (c.maxWidth >= 900) ...[
                  Text('工具箱', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 16),
                ],
                GridView.count(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  crossAxisCount: 2,
                  mainAxisExtent: 96,
                  // 行间距由卡片自带的下边距提供，与列间距同为 12。
                  mainAxisSpacing: 0,
                  crossAxisSpacing: 12,
                  children: cards,
                ),
                if (emptyImport != null)
                  Align(alignment: Alignment.centerLeft, child: emptyImport),
              ]),
        ),
      );
    });
  }
}

/// 一条工具入口：窄屏是 56px 高的长条，宽屏网格里是 96px 高的卡片；圆角
/// 12 + 1px 描边（容器档）。
class _ToolCard extends StatelessWidget {
  const _ToolCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.accent = false,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  /// 主入口（继续上次曲谱）：强调色图标与标题。
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: palette.panel,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.border),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(children: [
              Icon(icon, size: 20, color: accent ? palette.dataHue : palette.muted),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: accent ? palette.dataHue : palette.ink)),
                      const SizedBox(height: 2),
                      Text(subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: palette.muted)),
                    ]),
              ),
              Icon(Icons.chevron_right, size: 20, color: palette.muted),
            ]),
          ),
        ),
      ),
    );
  }
}
