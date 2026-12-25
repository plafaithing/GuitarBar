import 'package:lpinyin/lpinyin.dart';

import '../../core/music/tuning.dart';
import '../../data/database.dart';
import '../../state/tuning_state.dart';

// 曲谱库的筛选与显示依据（2026-12-11 规格书 2.2）。纯 Dart，不依赖界面。

/// 类型的显示名：GTP / PDF / 图片。
String scoreTypeLabel(String sourceType) =>
    switch (sourceType) {'pdf' => 'PDF', 'gtp' => 'GTP', _ => '图片'};

/// PDF / 图片谱的变调夹与速度片段（V1.4 规格 3.3 第 3 条，列表行副标题 /
/// 工作台卡片 / 长按预览卡共用）：有变调夹显示 "Capo N"（null 或 0 =
/// 无变调夹），有速度显示 "N BPM"；GTP 曲谱不参与（保持原样）。两项都
/// 没设置时为空串。
String capoBpmLabel(Score s) {
  if (s.sourceType == 'gtp') return '';
  final parts = [
    if (s.capo != null && s.capo! > 0) 'Capo ${s.capo}',
    if (s.bpm != null) '${s.bpm} BPM',
  ];
  return parts.join(' · ');
}

/// 筛选"未设置调弦"用的键。
const unsetTuningKey = 'unset';

/// 筛选"其他特殊调弦"（被折叠的冷门调弦）用的键。
const otherSpecialTuningKey = 'other';

/// 未命中预设的调弦最多单列这么多种，再多时其余折叠成"其他特殊调弦"。
const specialKeep = 5;

/// 一份曲谱的调弦归属。
///
/// 曲谱只保存音名序列，预设名在每次构建时按当前的调弦预设重新匹配
/// （内置优先、其次自定义、暂存不算）。用户新增或改名自定义调弦后，
/// 曲谱库的副标题和筛选项立刻跟着变，不需要重新导入。
class TuningRef {
  const TuningRef._(this.key, this.label, {required this.isUnset, this.notes = const []});

  /// 筛选键：[unsetTuningKey]、`preset:<预设 id>` 或 `raw:<MIDI 序列>`。
  final String key;

  /// 显示用：预设名、紧凑音名（D2-A2-D3-G3-B3-E4）或"未设置调弦"。
  final String label;

  /// 没有设置调弦（PDF / 图片谱）。
  final bool isUnset;

  /// 曲谱自己的音名序列（低音弦在前）；没设置调弦时为空。
  final List<String> notes;

  /// 有调弦，但没有命中任何预设。
  bool get isRaw => key.startsWith('raw:');
}

TuningRef resolveTuning(String? raw, TuningState tuning) {
  final notes = [
    for (final n in (raw ?? '').split(',')) n.trim()
  ].where((n) => n.isNotEmpty).toList();
  if (notes.isEmpty) {
    return const TuningRef._(unsetTuningKey, '未设置调弦', isUnset: true);
  }
  final preset = tuning.findPreset(notes);
  if (preset != null) {
    return TuningRef._('preset:${preset.id}', preset.name, isUnset: false, notes: notes);
  }
  // 未命中的原始调弦：筛选键按 MIDI 序列归一（Gb3 与 F#3 写法归到同一
  // 项），显示仍是曲谱自己的音名；解析不了的音名退回按大写原值分组。
  final midis = tuningMidis(notes);
  final rawKey = midis != null
      ? 'raw:${midis.join(',')}'
      : 'raw:${notes.join(',').toUpperCase()}';
  return TuningRef._(rawKey, notes.join('-'), isUnset: false, notes: notes);
}

/// 曲名的拼音检索文本：全拼和首字母（"风之诗" → fengzhishi、fzs）。
/// 不是汉字的字符原样保留（去掉空格）。
List<String> pinyinKeys(String title) {
  String flat(String s) => s.replaceAll(RegExp(r'\s+'), '').toLowerCase();
  try {
    return [
      flat(PinyinHelper.getPinyin(title, separator: '')),
      flat(PinyinHelper.getShortPinyin(title)),
    ];
  } catch (_) {
    return const [];
  }
}

/// 一份曲谱里能被搜到的全部文本（小写）：曲名、拼音、类型、调弦。
String searchHaystack(Score s, TuningRef ref, List<String> pinyin) => [
      s.title,
      ...pinyin,
      scoreTypeLabel(s.sourceType),
      s.sourceType,
      if (ref.isUnset) '未设置调弦',
      ref.label,
      if (ref.notes.isNotEmpty) ref.notes.join('-'),
    ].join(' ')
        .toLowerCase();

/// 搜索词按空格拆开（大小写不敏感）。
List<String> splitTokens(String query) => query
    .trim()
    .toLowerCase()
    .split(RegExp(r'\s+'))
    .where((t) => t.isNotEmpty)
    .toList();

/// 空格分词的多条件取交集：每个词都要在文本里出现。
bool matchesTokens(String haystack, List<String> tokens) =>
    tokens.every(haystack.contains);

/// 按调弦筛选。选了具体调弦时，未设置调弦的曲谱严格排除在外。
bool matchesTuningFilter(TuningRef ref, String? filter, Set<String> collapsed) =>
    switch (filter) {
      null => true,
      unsetTuningKey => ref.isUnset,
      otherSpecialTuningKey => ref.isRaw && collapsed.contains(ref.key),
      _ => ref.key == filter,
    };

// ---- 多选筛选（2026-12-16 合集规格 2.1）：维度内 OR、跨维度 AND ----

/// 合集筛选里"未归类曲谱"的键（与真实合集 id 区分）。
const unclassifiedKey = -1;

/// 维度内 OR：未选任何项 = 全通过。
bool matchesAny<T>(Set<T> selected, T value) =>
    selected.isEmpty || selected.contains(value);

/// 合集维度 OR：选中的任一合集包含该曲；选了"未归类"且该曲无任何合集
/// 也算命中（可与具体合集一起多选）。
bool matchesCollectionFilter(Set<int> selected, List<int> scoreCollections) {
  if (selected.isEmpty) return true;
  if (scoreCollections.isEmpty) return selected.contains(unclassifiedKey);
  return scoreCollections.any(selected.contains);
}

/// 调弦维度 OR：任一选中键命中即可。
bool matchesTuningFilterMulti(
        TuningRef ref, Set<String> selected, Set<String> collapsed) =>
    selected.isEmpty ||
    selected.any((k) => matchesTuningFilter(ref, k, collapsed));

/// 胶囊文案：未选 = "前缀: 全部"；1 项显全名；N>=2 压缩为 "首项 +N-1"。
String multiCapsuleLabel(String prefix, List<String> selectedLabels) =>
    selectedLabels.isEmpty
        ? '$prefix: 全部'
        : selectedLabels.length == 1
            ? '$prefix: ${selectedLabels.first}'
            : '$prefix: ${selectedLabels.first} +${selectedLabels.length - 1}';

/// 调弦下拉里的一项。
class TuningOption {
  const TuningOption(this.key, this.label, this.count);

  final String key;
  final String label;
  final int count;
}

/// 调弦下拉的数据：未设置调弦的曲数、命中的预设、未命中的原始音名。
/// 后两组按曲数降序，曲数相同的按名称排。
({int unsetCount, List<TuningOption> presets, List<TuningOption> raws})
    tuningMenuData(Iterable<Score> scores, Map<int, TuningRef> refs) {
  var unset = 0;
  final groups = <String, TuningOption>{};
  for (final s in scores) {
    final ref = refs[s.id]!;
    if (ref.isUnset) {
      unset++;
      continue;
    }
    final old = groups[ref.key];
    groups[ref.key] = TuningOption(ref.key, ref.label, (old?.count ?? 0) + 1);
  }
  int byCountThenName(TuningOption a, TuningOption b) {
    final c = b.count.compareTo(a.count);
    return c != 0 ? c : a.label.compareTo(b.label);
  }

  final options = groups.values.toList()..sort(byCountThenName);
  return (
    unsetCount: unset,
    presets: [for (final o in options) if (o.key.startsWith('preset:')) o],
    raws: [for (final o in options) if (o.key.startsWith('raw:')) o],
  );
}

/// 冷门特殊调弦被折叠时，归入"其他特殊调弦"的那些键。
Set<String> collapsedKeys(List<TuningOption> raws) => raws.length > specialKeep
    ? {for (final r in raws.skip(specialKeep)) r.key}
    : const {};

/// [text] 里被任一搜索词命中的片段（起止下标，重叠的已合并），用来做
/// 命中高亮。
List<(int, int)> hitRanges(String text, List<String> tokens) {
  final lower = text.toLowerCase();
  // 个别字符转小写后长度会变，下标对不上时不做高亮。
  if (lower.length != text.length) return const [];
  final hits = <(int, int)>[];
  for (final t in tokens) {
    if (t.isEmpty) continue;
    var i = lower.indexOf(t);
    while (i >= 0) {
      hits.add((i, i + t.length));
      i = lower.indexOf(t, i + t.length);
    }
  }
  if (hits.isEmpty) return const [];
  hits.sort((a, b) => a.$1.compareTo(b.$1));
  final merged = [hits.first];
  for (final h in hits.skip(1)) {
    final last = merged.last;
    if (h.$1 <= last.$2) {
      merged[merged.length - 1] = (last.$1, h.$2 > last.$2 ? h.$2 : last.$2);
    } else {
      merged.add(h);
    }
  }
  return merged;
}
