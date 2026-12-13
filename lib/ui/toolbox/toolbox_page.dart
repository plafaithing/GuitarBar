import 'dart:async';

import 'package:drift/drift.dart' show BaseAggregate, TypedResult;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/database.dart';
import '../scores/scores_page.dart';
import '../theme.dart';
import 'chord_page.dart';
import 'fretboard_page.dart';
import 'metronome_page.dart';

/// 工具箱容器：窄屏是四条工具长条（行高 56）；宽度 >= 720 时在页标题下
/// 排成 2×2 卡片，不再让每一条横跨整个宽屏（2026-12-11 规格书 2.1.3）。
/// 指板音阶行已落地（Task 15）。
class ToolboxPage extends StatefulWidget {
  const ToolboxPage({super.key});

  @override
  State<ToolboxPage> createState() => _ToolboxPageState();
}

class _ToolboxPageState extends State<ToolboxPage> {
  /// 曲谱库里未删除的曲谱数（曲谱库卡片的副标题用）；读不到时不显示。
  int? _scoreCount;
  StreamSubscription<TypedResult>? _scoreCountSub;

  @override
  void initState() {
    super.initState();
    _watchScoreCount();
  }

  @override
  void dispose() {
    _scoreCountSub?.cancel();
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

  @override
  Widget build(BuildContext context) {
    final scoreCount = _scoreCount;
    // V1：独立长条按钮（各自一块，间距 12）——整块面板容器已去。
    Widget tool(IconData icon, String title, String subtitle, Widget page) =>
        _ToolCard(
            icon: icon,
            title: title,
            subtitle: subtitle,
            onTap: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => page)));
    final tools = [
      tool(Icons.music_note_outlined, '和弦库',
          '算法生成指法 · 随调弦联动 · 四种试听', const ChordPage()),
      tool(Icons.piano_outlined, '指板音阶', '根音+音阶 · 随调弦联动 · 点按发声',
          const FretboardPage()),
      tool(Icons.av_timer_outlined, '节拍器', '细分拍 · Tap 点速',
          const MetronomePage()),
      tool(Icons.library_music_outlined, '曲谱库',
          scoreCount == null
              ? 'GTP 导入播放 · 图片/PDF 查看器'
              : '已收录 $scoreCount 首 · GTP 导入播放 · 图片/PDF 查看器',
          const ScoresPage()),
    ];
    return LayoutBuilder(builder: (context, c) {
      if (c.maxWidth < 720) {
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Column(children: tools),
        );
      }
      return Padding(
        padding: const EdgeInsets.all(24),
        // 宽屏页标题与个人中心同款（24px / 600，顶距 24）。
        child: SingleChildScrollView(
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('工具箱', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 16),
                GridView.count(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  crossAxisCount: 2,
                  mainAxisExtent: 96,
                  // 行间距由卡片自带的下边距提供，与列间距同为 12。
                  mainAxisSpacing: 0,
                  crossAxisSpacing: 12,
                  children: tools,
                ),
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
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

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
              Icon(icon, size: 20, color: palette.muted),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: palette.ink)),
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
