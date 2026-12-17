import 'dart:ui';

import 'package:flutter/material.dart';

import '../../data/database.dart';
import '../theme.dart';
import 'score_filter.dart';

/// 曲单树抽屉宽度（规格 3.2：276–292dp）。
const double scoreTreeDrawerWidth = 280;

/// 曲谱详情页左侧可收起曲单树（2026-12-16 规格第三章 3.2 / 3.3）。
/// 只负责树形展示、过滤、折叠态与选中回调；开关、定位宽度、固定图钉
/// 布局与切歌清理由详情页承担。
class ScoreTreeDrawer extends StatefulWidget {
  const ScoreTreeDrawer({
    super.key,
    required this.collections,
    required this.scores,
    required this.collectionScoreIds,
    required this.scoreCollections,
    required this.currentScoreId,
    required this.tuningLabel,
    required this.onPickScore,
    this.initialCollectionId,
    this.open = false,
    this.pinned = false,
    this.canPin = false,
    this.loaded = false,
    this.onTogglePin,
  });

  final List<ScoreCollection> collections;
  final List<Score> scores;

  /// 合集 id → 该合集内曲谱 id（按关联 sortOrder 顺序）。
  final Map<int, List<int>> collectionScoreIds;

  /// 曲谱 id → 所属合集 id 列表。
  final Map<int, List<int>> scoreCollections;

  final int currentScoreId;
  final int? initialCollectionId;
  final String Function(Score score) tuningLabel;
  final ValueChanged<int> onPickScore;
  final bool open;
  final bool pinned;
  final bool canPin;
  final bool loaded;
  final VoidCallback? onTogglePin;

  @override
  State<ScoreTreeDrawer> createState() => _ScoreTreeDrawerState();
}

class _TreeGroup {
  const _TreeGroup(this.key, this.name, this.items);
  final int key;
  final String name;
  final List<Score> items;
}

class _ScoreTreeDrawerState extends State<ScoreTreeDrawer> {
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _currentKeys = {};
  String _query = '';
  Set<int> _expanded = {};
  bool _inited = false;
  int? _lastOpenCurrent;

  @override
  void initState() {
    super.initState();
    _maybeInit();
    _lastOpenCurrent = widget.currentScoreId;
    if (widget.open) _scheduleScrollToCurrent();
  }

  @override
  void didUpdateWidget(covariant ScoreTreeDrawer old) {
    super.didUpdateWidget(old);
    if (!_inited && widget.loaded) {
      _maybeInit();
      _lastOpenCurrent = widget.currentScoreId;
      if (widget.open) _scheduleScrollToCurrent();
      return;
    }
    // 外部删过合集后清理失效的展开态，不崩溃。
    final validKeys = {
      for (final c in widget.collections) c.id,
      unclassifiedKey,
    };
    _expanded.removeWhere((k) => !validKeys.contains(k));

    if (widget.open && !old.open) {
      if (!_inited && widget.loaded) {
        _maybeInit();
      } else if (widget.currentScoreId != _lastOpenCurrent) {
        _expanded = {_defaultGroup(widget.currentScoreId)};
      } else if (!_currentVisible()) {
        _expanded.add(_defaultGroup(widget.currentScoreId));
      }
      _lastOpenCurrent = widget.currentScoreId;
      _scheduleScrollToCurrent();
    } else if (widget.open &&
        (old.currentScoreId != widget.currentScoreId ||
            old.collections != widget.collections ||
            old.scores != widget.scores ||
            old.scoreCollections != widget.scoreCollections)) {
      if (!_currentVisible()) {
        _expanded.add(_defaultGroup(widget.currentScoreId));
      }
      _lastOpenCurrent = widget.currentScoreId;
      _scheduleScrollToCurrent();
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _maybeInit() {
    if (_inited || !widget.loaded) return;
    _expanded = {_defaultGroup(widget.currentScoreId, preferInitial: true)};
    _inited = true;
  }

  /// 默认展开分组：优先来源合集 → 当前曲所属第一个合集 → 未归类。
  int _defaultGroup(int currentId, {bool preferInitial = false}) {
    final initial = widget.initialCollectionId;
    if (preferInitial &&
        initial != null &&
        widget.collections.any((c) => c.id == initial)) {
      return initial;
    }
    final owned = widget.scoreCollections[currentId] ?? const <int>[];
    for (final c in widget.collections) {
      if (owned.contains(c.id)) return c.id;
    }
    return unclassifiedKey;
  }

  List<_TreeGroup> _groups() {
    final byId = {for (final s in widget.scores) s.id: s};
    final validIds = {for (final c in widget.collections) c.id};
    final groups = <_TreeGroup>[];
    for (final c in widget.collections) {
      final ids = widget.collectionScoreIds[c.id] ?? const <int>[];
      groups.add(_TreeGroup(c.id, c.name, [
        for (final id in ids)
          if (byId[id] != null) byId[id]!,
      ]));
    }
    final unclassified = <Score>[];
    for (final s in widget.scores) {
      final owned = widget.scoreCollections[s.id] ?? const <int>[];
      if (!owned.any(validIds.contains)) unclassified.add(s);
    }
    groups.add(_TreeGroup(unclassifiedKey, '未归类曲谱', unclassified));
    return groups;
  }

  bool _currentVisible() {
    for (final g in _groups()) {
      if (!_expanded.contains(g.key)) continue;
      if (g.items.any((s) => s.id == widget.currentScoreId)) return true;
    }
    return false;
  }

  bool _matches(Score s, List<String> tokens) {
    final tuning = widget.tuningLabel(s);
    final hay = [
      s.title,
      ...pinyinKeys(s.title),
      tuning,
      (s.tuning ?? '').replaceAll(',', ' '),
    ].join(' ').toLowerCase();
    return matchesTokens(hay, tokens);
  }

  void _scheduleScrollToCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final key in _currentKeys.values) {
        final ctx = key.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(ctx, alignment: 0.35);
          break;
        }
      }
    });
  }

  Widget _pinButton(GuitarBarPalette p) {
    final active = widget.pinned;
    return Tooltip(
      message: active ? '取消固定侧栏' : '固定侧栏',
      child: InkWell(
        key: const Key('score-tree-pin'),
        borderRadius: BorderRadius.circular(8),
        onTap: widget.onTogglePin,
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: active ? p.dataHue.withValues(alpha: 0.14) : p.surface,
            border: Border.all(
                color: active
                    ? p.dataHue.withValues(alpha: 0.36)
                    : p.border),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(
            active ? Icons.push_pin : Icons.push_pin_outlined,
            size: 16,
            color: active ? p.dataHue : p.muted,
          ),
        ),
      ),
    );
  }

  Widget _groupWidget(GuitarBarPalette p, _TreeGroup g, bool searching) {
    final open = searching || _expanded.contains(g.key);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: Key('tree-group-${g.key}'),
            borderRadius: BorderRadius.circular(8),
            onTap: searching
                ? null
                : () => setState(() {
                      if (!_expanded.remove(g.key)) _expanded.add(g.key);
                    }),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
              child: Row(children: [
                SizedBox(
                  width: 14,
                  // 用内置图标而非 ▾/▸ 字符：部分系统字体缺字形会显示方框。
                  child: Icon(open ? Icons.arrow_drop_down : Icons.arrow_right,
                      size: 16, color: p.muted),
                ),
                Expanded(
                  child: Text(g.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.ink)),
                ),
                const SizedBox(width: 8),
                Text('${g.items.length} 首',
                    style: TextStyle(fontSize: 11, color: p.muted)),
              ]),
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.only(left: 14, top: 2),
              child: Column(children: [
                for (final s in g.items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: _itemWidget(p, g, s),
                  ),
              ]),
            ),
        ],
      ),
    );
  }

  Widget _itemWidget(GuitarBarPalette p, _TreeGroup g, Score s) {
    final active = s.id == widget.currentScoreId;
    final scrollKey =
        active ? _currentKeys.putIfAbsent(g.key, () => GlobalKey()) : null;
    final tuning = widget.tuningLabel(s);
    return KeyedSubtree(
      key: ValueKey('tree-score-${g.key}-${s.id}'),
      child: Container(
        key: scrollKey,
        decoration: BoxDecoration(
          color: active ? p.dataHue.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
              color: active
                  ? p.dataHue.withValues(alpha: 0.36)
                  : Colors.transparent),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: () => widget.onPickScore(s.id),
          child: Padding(
            padding: EdgeInsets.fromLTRB(active ? 6 : 9, 7, 8, 7),
            child: Row(children: [
              if (active) ...[
                Container(
                  width: 3,
                  height: 16,
                  decoration: BoxDecoration(
                      color: p.dataHue,
                      borderRadius: BorderRadius.circular(2)),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight:
                            active ? FontWeight.w700 : FontWeight.w500,
                        color: p.ink)),
              ),
              if (active) ...[
                const SizedBox(width: 6),
                Text('正在练',
                    style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: p.dataHue)),
              ] else if (tuning.isNotEmpty) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 76),
                  child: Text(tuning,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10.5, color: p.muted)),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final tokens = splitTokens(_query);
    final searching = tokens.isNotEmpty;
    final groups = <_TreeGroup>[];
    for (final g in _groups()) {
      final items = searching
          ? g.items.where((s) => _matches(s, tokens)).toList()
          : g.items;
      if (searching && items.isEmpty) continue;
      groups.add(_TreeGroup(g.key, g.name, items));
    }
    final overlay = !widget.pinned;
    final radius = overlay
        ? const BorderRadius.horizontal(right: Radius.circular(14))
        : BorderRadius.zero;
    return Container(
      key: const Key('score-tree-drawer'),
      width: scoreTreeDrawerWidth,
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: overlay
            ? [
                BoxShadow(
                    color: Colors.black.withValues(alpha: 0.12),
                    offset: const Offset(10, 0),
                    blurRadius: 28),
              ]
            : null,
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: p.overlay,
              border: Border(right: BorderSide(color: p.border)),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                  child: Row(children: [
                    Expanded(
                      child: Container(
                        height: 30,
                        decoration: BoxDecoration(
                          color: p.panel,
                          border: Border.all(color: p.border),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(children: [
                          const SizedBox(width: 8),
                          Icon(Icons.search, size: 15, color: p.muted),
                          const SizedBox(width: 6),
                          Expanded(
                            child: TextField(
                              controller: _searchCtrl,
                              onChanged: (v) => setState(() => _query = v),
                              style: TextStyle(fontSize: 12, color: p.ink),
                              decoration: InputDecoration(
                                isDense: true,
                                border: InputBorder.none,
                                contentPadding:
                                    const EdgeInsets.symmetric(vertical: 7),
                                hintText: '过滤合集内曲谱…',
                                hintStyle:
                                    TextStyle(fontSize: 12, color: p.muted),
                              ),
                            ),
                          ),
                          if (_query.isNotEmpty)
                            GestureDetector(
                              key: const Key('tree-search-clear'),
                              onTap: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 4),
                                child:
                                    Icon(Icons.close, size: 13, color: p.muted),
                              ),
                            ),
                          const SizedBox(width: 4),
                        ]),
                      ),
                    ),
                    if (widget.canPin) ...[
                      const SizedBox(width: 8),
                      _pinButton(p),
                    ],
                  ]),
                ),
                Divider(height: 1, thickness: 1, color: p.border),
                Expanded(
                  child: ListView(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
                    children: [
                      if (!widget.loaded)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Center(
                            child: Text('加载中…',
                                style:
                                    TextStyle(fontSize: 12, color: p.muted)),
                          ),
                        )
                      else
                        for (final g in groups)
                          _groupWidget(p, g, searching),
                    ],
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
