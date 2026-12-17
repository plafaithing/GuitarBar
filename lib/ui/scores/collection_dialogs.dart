import 'package:flutter/material.dart';

import '../../core/score/score_repository.dart';
import '../../data/database.dart';
import '../../state/tuning_state.dart';
import '../theme.dart';
import 'score_filter.dart';

// 曲谱合集弹窗（2026-12-16 规格 2.2–2.4）：新建合集 / 单曲管理所属合集 /
// 三态批量合集 / 管理合集（排序、重命名、安全删除）。数据操作全部走
// ScoreRepository，Dialog 关闭后由调用方重新读库刷新。

/// 新建合集（[合集 ▾] → + 新建；polish 规格二.3）：弹窗内分流「创建并继续」
/// （不关弹窗、连续建）与「创建并加曲」（关弹窗并由调用方打开选曲弹窗）。
/// 返回 changed=是否建过至少一个（调用方据此刷新），openAddFor=需接着加曲
/// 的新合集（点「创建并加曲」时非 null）。
Future<({bool changed, ScoreCollection? openAddFor})> showCreateCollectionDialog(
    BuildContext context, ScoreRepository repo) async {
  final r = await showDialog<({bool changed, ScoreCollection? openAddFor})>(
    context: context,
    builder: (_) => _CreateCollectionDialog(repo: repo),
  );
  return r ?? (changed: false, openAddFor: null);
}

/// 单曲「管理所属合集」：勾选即加入、取消即移出，底部可新建并勾选。
Future<bool> showSingleScoreCollectionsDialog(BuildContext context,
    {required ScoreRepository repo, required Score score}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => _SingleCollectionsDialog(repo: repo, score: score),
  );
  return ok == true;
}

/// 三态批量合集弹窗。返回是否保存。
Future<bool> showBatchCollectionsDialog(BuildContext context,
    {required ScoreRepository repo, required List<Score> scores}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => _BatchCollectionsDialog(repo: repo, scores: scores),
  );
  return ok == true;
}

/// 管理合集弹窗（排序 / 重命名 / 删除合集，删除不删曲谱）。
Future<void> showManageCollectionsDialog(BuildContext context,
    {required ScoreRepository repo}) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _ManageCollectionsDialog(repo: repo),
  );
}

/// 通用命名对话框：提交交给 [onSubmit]，返回错误文案（null = 成功并关闭）。
class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.label,
    required this.confirmLabel,
    required this.onSubmit,
    this.initial = '',
  });

  final String title;
  final String label;
  final String confirmLabel;
  final Future<String?> Function(String name) onSubmit;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initial);
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final name = _ctrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '名称不能为空');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await widget.onSubmit(name);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _busy = false;
        _error = err;
      });
      return;
    }
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 320,
        child: TextField(
          controller: _ctrl,
          autofocus: true,
          style: const TextStyle(fontSize: 14),
          decoration: InputDecoration(labelText: widget.label, errorText: _error),
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(widget.confirmLabel)),
      ],
    );
  }
}

class _SingleCollectionsDialog extends StatefulWidget {
  const _SingleCollectionsDialog({required this.repo, required this.score});
  final ScoreRepository repo;
  final Score score;

  @override
  State<_SingleCollectionsDialog> createState() => _SingleCollectionsDialogState();
}

class _SingleCollectionsDialogState extends State<_SingleCollectionsDialog> {
  bool _loading = true;
  bool _saving = false;
  List<ScoreCollection> _collections = const [];
  final Set<int> _checked = {};
  final _newCtrl = TextEditingController();
  String? _newError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _newCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final cols = await widget.repo.listCollections();
    final map = await widget.repo.collectionIdsByScore();
    if (!mounted) return;
    setState(() {
      _collections = cols;
      _checked
        ..clear()
        ..addAll(map[widget.score.id] ?? const <int>[]);
      _loading = false;
    });
  }

  Future<void> _createAndCheck() async {
    final name = _newCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _newError = '请输入合集名称');
      return;
    }
    try {
      final c = await widget.repo.createCollection(name);
      if (!mounted) return;
      setState(() {
        _collections = [..._collections, c];
        _checked.add(c.id);
        _newCtrl.clear();
        _newError = null;
      });
    } on ArgumentError catch (e) {
      if (mounted) setState(() => _newError = e.message.toString());
    }
  }

  Future<void> _save() async {
    if (_loading || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.repo.setScoreCollections(widget.score.id, _checked);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _newError = '保存失败：$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: const Text('管理所属合集'),
      content: SizedBox(
        width: 380,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()))
            : Column(mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(widget.score.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted)),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 260),
                  child: _collections.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text('还没有合集，可在下方输入名称新建',
                              style: TextStyle(fontSize: 12, color: p.muted)),
                        )
                      : SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final c in _collections)
                                InkWell(
                                  key: ValueKey('single-col-${c.id}'),
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => setState(() =>
                                      _checked.contains(c.id)
                                          ? _checked.remove(c.id)
                                          : _checked.add(c.id)),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 4, vertical: 6),
                                    child: Row(children: [
                                      Icon(
                                          _checked.contains(c.id)
                                              ? Icons.check_box
                                              : Icons.check_box_outline_blank,
                                          size: 18,
                                          color: _checked.contains(c.id)
                                              ? p.dataHue
                                              : p.muted),
                                      const SizedBox(width: 8),
                                      Expanded(
                                          child: Text(c.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                  fontSize: 13, color: p.ink))),
                                    ]),
                                  ),
                                ),
                            ],
                          ),
                        ),
                ),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _newCtrl,
                      style: TextStyle(fontSize: 13, color: p.ink),
                      decoration: InputDecoration(
                          hintText: '输入新合集名（如：演出备选）',
                          hintStyle: TextStyle(fontSize: 12, color: p.muted),
                          errorText: _newError),
                      onSubmitted: (_) => _createAndCheck(),
                    ),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton(
                      onPressed: _createAndCheck,
                      child: const Text('新建并勾选')),
                ]),
              ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: (_loading || _saving) ? null : _save,
            child: const Text('完成')),
      ],
    );
  }
}

/// 批量弹窗里每个合集的初始归属状态。
enum _Initial { all, some, none }

/// 用户对某合集的最终操作：保留各自原状 / 全部加入 / 全部移出。
enum _Choice { keep, add, remove }

class _BatchCollectionsDialog extends StatefulWidget {
  const _BatchCollectionsDialog({required this.repo, required this.scores});
  final ScoreRepository repo;
  final List<Score> scores;

  @override
  State<_BatchCollectionsDialog> createState() => _BatchCollectionsDialogState();
}

class _BatchCollectionsDialogState extends State<_BatchCollectionsDialog> {
  bool _loading = true;
  bool _saving = false;
  List<ScoreCollection> _collections = const [];
  final Map<int, _Initial> _initial = {};
  final Map<int, _Choice> _choice = {};
  final _newCtrl = TextEditingController();
  String? _newError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _newCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final cols = await widget.repo.listCollections();
    final map = await widget.repo.collectionIdsByScore();
    final ids = [for (final s in widget.scores) s.id];
    final sets = {
      for (final id in ids) id: (map[id] ?? const <int>[]).toSet(),
    };
    if (!mounted) return;
    setState(() {
      _collections = cols;
      _initial.clear();
      _choice.clear();
      for (final c in cols) {
        final hits = sets.values.where((s) => s.contains(c.id)).length;
        if (hits == 0) {
          _initial[c.id] = _Initial.none;
          _choice[c.id] = _Choice.keep; // 未加入：默认不动
        } else if (hits == sets.length) {
          _initial[c.id] = _Initial.all;
          _choice[c.id] = _Choice.add; // 全部加入：取消 = 全部移出
        } else {
          _initial[c.id] = _Initial.some;
          _choice[c.id] = _Choice.keep; // 部分在列：默认保留各自原状
        }
      }
      _loading = false;
    });
  }

  void _cycle(int cid) {
    final init = _initial[cid]!;
    final cur = _choice[cid]!;
    final _Choice next;
    switch (init) {
      case _Initial.some:
        next = switch (cur) {
          _Choice.keep => _Choice.add,
          _Choice.add => _Choice.remove,
          _Choice.remove => _Choice.keep,
        };
      case _Initial.all:
        next = cur == _Choice.add ? _Choice.remove : _Choice.add;
      case _Initial.none:
        next = cur == _Choice.add ? _Choice.keep : _Choice.add;
    }
    setState(() => _choice[cid] = next);
  }

  (String, Color) _status(GuitarBarPalette p, int cid) {
    final init = _initial[cid]!;
    final cur = _choice[cid]!;
    // 状态由行首内置图标表达；文字不用 ✓/✕/—/○ 字符（部分字体缺字形）。
    if (init == _Initial.some) {
      return switch (cur) {
        _Choice.keep => ('部分在列（保留各自状态）', p.dataHue),
        _Choice.add => ('全部加入', p.dataHue),
        _Choice.remove => ('从该合集移出', p.negative),
      };
    }
    if (init == _Initial.none) {
      return cur == _Choice.add
          ? ('全部加入', p.dataHue)
          : ('未加入', p.muted);
    }
    return cur == _Choice.remove
        ? ('从该合集移出', p.negative)
        : ('全部加入', p.dataHue);
  }

  IconData _icon(int cid) {
    final init = _initial[cid]!;
    final cur = _choice[cid]!;
    if (cur == _Choice.add) return Icons.check_box;
    if (cur == _Choice.remove) return Icons.cancel_outlined;
    return init == _Initial.some
        ? Icons.indeterminate_check_box_outlined
        : Icons.check_box_outline_blank;
  }

  Color _iconColor(GuitarBarPalette p, int cid) {
    final cur = _choice[cid]!;
    if (cur == _Choice.add) return p.dataHue;
    if (cur == _Choice.remove) return p.negative;
    return _initial[cid] == _Initial.some ? p.dataHue : p.muted;
  }

  Future<void> _createAndAdd() async {
    final name = _newCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _newError = '请输入合集名称');
      return;
    }
    try {
      final c = await widget.repo.createCollection(name);
      if (!mounted) return;
      setState(() {
        _collections = [..._collections, c];
        _initial[c.id] = _Initial.none;
        _choice[c.id] = _Choice.add;
        _newCtrl.clear();
        _newError = null;
      });
    } on ArgumentError catch (e) {
      if (mounted) setState(() => _newError = e.message.toString());
    }
  }

  Future<void> _save() async {
    if (_loading || _saving) return;
    setState(() => _saving = true);
    try {
      final ids = [for (final s in widget.scores) s.id];
      for (final c in _collections) {
        final choice = _choice[c.id] ?? _Choice.keep;
        if (choice == _Choice.add) {
          await widget.repo.addScoresToCollection(c.id, ids);
        } else if (choice == _Choice.remove) {
          await widget.repo.removeScoresFromCollection(c.id, ids);
        }
        // keep：保留各自原状，绝不改动未选曲目与其他合集的归属。
      }
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _newError = '保存失败：$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: Text('批量管理 ${widget.scores.length} 首曲谱的合集'),
      content: SizedBox(
        width: 400,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()))
            : Column(mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start, children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 300),
                  child: _collections.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text('还没有合集，可在下方输入名称新建',
                              style: TextStyle(fontSize: 12, color: p.muted)),
                        )
                      : SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final c in _collections)
                                InkWell(
                                  key: ValueKey('batch-col-${c.id}'),
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => _cycle(c.id),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 4, vertical: 7),
                                    child: Row(children: [
                                      Icon(_icon(c.id),
                                          size: 18,
                                          color: _iconColor(p, c.id)),
                                      const SizedBox(width: 8),
                                      Expanded(
                                          child: Text(c.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                  fontSize: 13, color: p.ink))),
                                      const SizedBox(width: 8),
                                      Text(_status(p, c.id).$1,
                                          style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: _status(p, c.id).$2)),
                                    ]),
                                  ),
                                ),
                            ],
                          ),
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('提示：半选项按「保留各自状态 → 全部加入 → 从该合集移出」循环。',
                      style: TextStyle(fontSize: 11, color: p.muted)),
                ),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _newCtrl,
                      style: TextStyle(fontSize: 13, color: p.ink),
                      decoration: InputDecoration(
                          hintText: '输入新合集名',
                          hintStyle: TextStyle(fontSize: 12, color: p.muted),
                          errorText: _newError),
                      onSubmitted: (_) => _createAndAdd(),
                    ),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton(
                      onPressed: _createAndAdd,
                      child: const Text('新建并加入')),
                ]),
              ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: (_loading || _saving) ? null : _save,
            child: const Text('保存')),
      ],
    );
  }
}

class _ManageCollectionsDialog extends StatefulWidget {
  const _ManageCollectionsDialog({required this.repo});
  final ScoreRepository repo;

  @override
  State<_ManageCollectionsDialog> createState() => _ManageCollectionsDialogState();
}

class _ManageCollectionsDialogState extends State<_ManageCollectionsDialog> {
  bool _loading = true;
  List<ScoreCollection> _collections = const [];
  Map<int, int> _counts = const {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cols = await widget.repo.listCollections();
    final map = await widget.repo.collectionIdsByScore();
    final counts = <int, int>{for (final c in cols) c.id: 0};
    for (final cids in map.values) {
      for (final cid in cids) {
        if (counts.containsKey(cid)) counts[cid] = counts[cid]! + 1;
      }
    }
    if (!mounted) return;
    setState(() {
      _collections = cols;
      _counts = counts;
      _loading = false;
    });
  }

  Future<void> _move(int index, int delta) async {
    final j = index + delta;
    if (j < 0 || j >= _collections.length) return;
    final next = [..._collections];
    final item = next.removeAt(index);
    next.insert(j, item);
    await widget.repo.setCollectionOrder([for (final c in next) c.id]);
    if (mounted) setState(() => _collections = next);
  }

  Future<void> _rename(ScoreCollection c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _NameDialog(
        title: '重命名合集',
        label: '合集名称',
        confirmLabel: '保存',
        initial: c.name,
        onSubmit: (name) async {
          try {
            await widget.repo.renameCollection(c.id, name);
            return null;
          } on ArgumentError catch (e) {
            return e.message.toString();
          }
        },
      ),
    );
    if (ok == true && mounted) await _load();
  }

  Future<void> _delete(ScoreCollection c) async {
    final count = _counts[c.id] ?? 0;
    final p = context.palette;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除合集'),
        content: Text('删除合集『${c.name}』？仅删除合集分组，里面的 $count 首曲谱会保留在曲谱库中。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              style: FilledButton.styleFrom(
                  backgroundColor: p.negative, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await widget.repo.deleteCollection(c.id);
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: const Text('管理合集'),
      content: SizedBox(
        width: 440,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()))
            : _collections.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text('暂无自定义合集',
                        style: TextStyle(fontSize: 12, color: p.muted)),
                  )
                : Column(mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('删除合集不会删除曲谱。点击 ↑ / ↓ 调整顺序。',
                        style: TextStyle(fontSize: 11, color: p.muted)),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 360),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final (i, c) in _collections.indexed)
                              Row(
                                key: ValueKey('manage-col-${c.id}'),
                                children: [
                                  Expanded(
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(c.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w500,
                                                    color: p.ink)),
                                            Text('${_counts[c.id] ?? 0} 首',
                                                style: TextStyle(
                                                    fontSize: 11,
                                                    color: p.muted,
                                                    fontFeatures: const [
                                                      FontFeature.tabularFigures()
                                                    ])),
                                          ]),
                                    ),
                                  ),
                                  TextButton(
                                    key: ValueKey('manage-up-${c.id}'),
                                    style: _miniButtonStyle(p),
                                    onPressed:
                                        i == 0 ? null : () => _move(i, -1),
                                    child: const Text('↑'),
                                  ),
                                  TextButton(
                                    key: ValueKey('manage-down-${c.id}'),
                                    style: _miniButtonStyle(p),
                                    onPressed: i == _collections.length - 1
                                        ? null
                                        : () => _move(i, 1),
                                    child: const Text('↓'),
                                  ),
                                  TextButton(
                                    key: ValueKey('manage-rename-${c.id}'),
                                    style: _miniButtonStyle(p),
                                    onPressed: () => _rename(c),
                                    child: const Text('重命名'),
                                  ),
                                  TextButton(
                                    key: ValueKey('manage-delete-${c.id}'),
                                    style: _miniButtonStyle(p,
                                        color: p.negative),
                                    onPressed: () => _delete(c),
                                    child: const Text('删除'),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ),
                  ]),
      ),
      actions: [
        FilledButton(
            onPressed: () => Navigator.pop(context), child: const Text('关闭')),
      ],
    );
  }

  ButtonStyle _miniButtonStyle(GuitarBarPalette p, {Color? color}) =>
      TextButton.styleFrom(
        foregroundColor: color ?? p.ink,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        minimumSize: const Size(0, 30),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12),
      );
}

/// 向指定合集添加曲谱（2026-12-17 用户需求；round2 1.3 增搜索与调弦展示）：
/// 列出**尚未加入该合集**的在库曲谱，搜索过滤 + 局部全选（只切换可见项，
/// 保留被搜索隐藏的已勾项）；右下角「添加进「合集名」」提交。
/// [tuning] 供调弦副标题命中预设名；null 时仅原始音名兜底（不破坏旧签名）。
/// 返回实际添加首数（0 = 取消/未添加；polish 规格二.4 提示具体首数）。
Future<int> showAddScoresToCollectionDialog(BuildContext context,
    ScoreRepository repo, ScoreCollection collection,
    {TuningState? tuning}) async {
  final n = await showDialog<int>(
    context: context,
    builder: (_) =>
        _AddScoresDialog(repo: repo, collection: collection, tuning: tuning),
  );
  return n ?? 0;
}

class _AddScoresDialog extends StatefulWidget {
  const _AddScoresDialog(
      {required this.repo, required this.collection, this.tuning});
  final ScoreRepository repo;
  final ScoreCollection collection;
  final TuningState? tuning;

  @override
  State<_AddScoresDialog> createState() => _AddScoresDialogState();
}

class _AddScoresDialogState extends State<_AddScoresDialog> {
  var _loading = true;
  var _saving = false;
  List<Score> _candidates = [];
  final Set<int> _checked = {};
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final all = await widget.repo.listScores();
    final members =
        (await widget.repo.scoreIdsInCollection(widget.collection.id)).toSet();
    if (!mounted) return;
    setState(() {
      _candidates = [for (final s in all) if (!members.contains(s.id)) s];
      _loading = false;
    });
  }

  String _hay(Score s) {
    final t = widget.tuning;
    final py = pinyinKeys(s.title);
    if (t != null) return searchHaystack(s, resolveTuning(s.tuning, t), py);
    return [
      s.title,
      ...py,
      scoreTypeLabel(s.sourceType),
      s.sourceType,
      (s.tuning ?? '').replaceAll(',', '-'),
    ].join(' ').toLowerCase();
  }

  List<Score> get _visible {
    final tokens = splitTokens(_query);
    if (tokens.isEmpty) return _candidates;
    return [
      for (final s in _candidates)
        if (matchesTokens(_hay(s), tokens)) s
    ];
  }

  bool get _allVisibleChecked {
    final v = _visible;
    return v.isNotEmpty && v.every((s) => _checked.contains(s.id));
  }

  String _subtitle(Score s) {
    final t = widget.tuning;
    final type = scoreTypeLabel(s.sourceType);
    if (t != null) {
      final ref = resolveTuning(s.tuning, t);
      return '$type · ${ref.isUnset ? '未设调弦' : ref.label}';
    }
    final raw = (s.tuning ?? '').trim();
    return '$type · ${raw.isEmpty ? '未设调弦' : raw.replaceAll(',', '-')}';
  }

  Future<void> _save() async {
    if (_loading || _saving || _checked.isEmpty) return;
    setState(() => _saving = true);
    try {
      await widget.repo
          .addScoresToCollection(widget.collection.id, _checked.toList());
      if (!mounted) return;
      Navigator.pop(context, _checked.length);
    } catch (e) {
      // round2 1.5：写入失败恢复可点，不永久禁用。
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('添加失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visible = _visible;
    final searching = _query.trim().isNotEmpty;
    return AlertDialog(
      title: Text('添加曲谱到「${widget.collection.name}」'),
      content: SizedBox(
        width: 420,
        height: 460,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : Column(children: [
                TextField(
                  controller: _search,
                  decoration: const InputDecoration(
                    isDense: true,
                    prefixIcon: Icon(Icons.search, size: 18),
                    hintText: '搜曲名、拼音、调弦或类型',
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  TextButton(
                    onPressed: visible.isEmpty
                        ? null
                        : () => setState(() {
                              // 局部全选：只切换当前可见项，保留隐藏已勾项。
                              if (_allVisibleChecked) {
                                _checked.removeAll(visible.map((s) => s.id));
                              } else {
                                _checked.addAll(visible.map((s) => s.id));
                              }
                            }),
                    child: Text(_allVisibleChecked ? '取消全选' : '全选'),
                  ),
                  const Spacer(),
                  Text(
                      searching
                          ? '已选 ${_checked.length} 首（当前显示 ${visible.length} / ${_candidates.length}）'
                          : '已选 ${_checked.length} / ${_candidates.length}',
                      style: TextStyle(fontSize: 12, color: p.muted)),
                ]),
                Expanded(
                  child: _candidates.isEmpty
                      ? Center(
                          child: Text('所有在库曲谱都已在该合集中',
                              style: TextStyle(fontSize: 13, color: p.muted)))
                      : visible.isEmpty
                          ? Center(
                              child: Text('没有匹配「$_query」的可添加曲谱',
                                  style:
                                      TextStyle(fontSize: 13, color: p.muted)))
                          : ListView.builder(
                              itemCount: visible.length,
                              itemBuilder: (ctx, i) {
                                final s = visible[i];
                                return CheckboxListTile(
                                  dense: true,
                                  controlAffinity:
                                      ListTileControlAffinity.leading,
                                  value: _checked.contains(s.id),
                                  title: Text(s.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                  subtitle: Text(_subtitle(s),
                                      style: TextStyle(
                                          fontSize: 11, color: p.muted)),
                                  onChanged: (v) => setState(() {
                                    if (v == true) {
                                      _checked.add(s.id);
                                    } else {
                                      _checked.remove(s.id);
                                    }
                                  }),
                                );
                              },
                            ),
                ),
              ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, 0),
            child: const Text('取消')),
        FilledButton(
          onPressed:
              (_checked.isEmpty || _loading || _saving) ? null : _save,
          child: Text('添加进「${widget.collection.name}」'),
        ),
      ],
    );
  }
}

/// 新建合集弹窗（polish 规格二.3）：创建并继续（不关弹窗连续建）/ 创建并
/// 加曲（关弹窗交调用方开选曲弹窗）/ 取消·完成。反馈行固定高度防跳动。
class _CreateCollectionDialog extends StatefulWidget {
  const _CreateCollectionDialog({required this.repo});
  final ScoreRepository repo;

  @override
  State<_CreateCollectionDialog> createState() => _CreateCollectionDialogState();
}

class _CreateCollectionDialogState extends State<_CreateCollectionDialog> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  var _busy = false;
  var _createdCount = 0;
  String? _error;
  String? _success;

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit({required bool thenAdd}) async {
    if (_busy) return;
    final name = _ctrl.text.trim();
    if (name.isEmpty) {
      setState(() {
        _error = '请输入合集名称';
        _success = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final c = await widget.repo.createCollection(name);
      if (!mounted) return;
      if (thenAdd) {
        Navigator.pop(context, (changed: true, openAddFor: c));
        return;
      }
      setState(() {
        _createdCount++;
        _success = '已创建「${c.name}」（本次共新建 $_createdCount 个）';
        _ctrl.clear();
        _busy = false;
      });
      _focus.requestFocus();
    } on ArgumentError catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message.toString();
        _success = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '创建失败：$e';
        _success = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: const Text('新建合集'),
      content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: _ctrl,
            focusNode: _focus,
            autofocus: true,
            decoration: const InputDecoration(
              isDense: true,
              hintText: '输入合集名称，如：指弹热手、DADGAD',
            ),
            onChanged: (_) => setState(() {
              _error = null;
              _success = null;
            }),
            onSubmitted: (_) => _submit(thenAdd: false),
          ),
          const SizedBox(height: 8),
          // 固定高度反馈行：错误 / 成功 / 空，弹窗高度不跳。
          SizedBox(
            height: 18,
            child: Align(
              alignment: Alignment.centerLeft,
              child: _error != null
                  ? Text(_error!,
                      style: TextStyle(fontSize: 12, color: p.negative))
                  : _success != null
                      ? Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.check, size: 14, color: p.positive),
                          const SizedBox(width: 4),
                          Flexible(
                              child: Text(_success!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12, color: p.positive))),
                        ])
                      : const SizedBox.shrink(),
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(
              context, (changed: _createdCount > 0, openAddFor: null)),
          child: Text(_createdCount > 0 ? '完成' : '取消'),
        ),
        OutlinedButton(
          onPressed: _busy ? null : () => _submit(thenAdd: false),
          child: const Text('创建并继续'),
        ),
        FilledButton(
          onPressed: _busy ? null : () => _submit(thenAdd: true),
          child: const Text('创建并加曲'),
        ),
      ],
    );
  }
}
