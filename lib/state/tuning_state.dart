import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';

import '../core/music/builtin_tunings.dart';
import '../core/music/note.dart';
import '../core/music/tuning.dart';
// drift 为 TuningPresets 表生成的数据类与 core/music/tuning.dart 的
// TuningPreset 重名，此处只需要领域模型，hide 掉生成类。
import '../data/database.dart' hide TuningPreset;

/// 调音器页状态：当前调弦、A4 参考音高、自定义预设，全部持久化到 settings 表。
class TuningState extends ChangeNotifier {
  TuningState(this._db);
  final AppDatabase _db;

  /// 暂存调弦名后缀（2026-12-01 调弦直达）：曲谱调弦未匹配预设时自动建
  /// 的临时调弦，名 = "曲名-暂存"。**只有用户点「保存调弦」并确定才转
  /// 正**；其余离开路径（切页签/返回曲谱/关 app/自建同调弦）一律清除。
  static const String stagingSuffix = '-暂存';

  TuningPreset current = builtinTunings.first;
  double a4 = 440;
  List<TuningPreset> custom = [];

  /// 当前生效的暂存调弦（无则 null）。内存态：不持久化"谁是暂存"——
  /// 重启后 load() 把所有残留暂存清掉（见 _purgeStaging）。
  TuningPreset? get staging {
    for (final t in custom) {
      if (t.name.endsWith(stagingSuffix)) return t;
    }
    return null;
  }

  Future<void> load() async {
    final a4Row = await (_db.select(_db.settings)..where((t) => t.key.equals('a4')))
        .getSingleOrNull();
    a4 = double.tryParse(a4Row?.value ?? '') ?? 440;
    // 启动清理：上次会话未保存的暂存一律删除（"只有点保存才算保存"）。
    // （drift text 列无 like：内存过滤后按 id 删。）
    var allRows = await _db.select(_db.tuningPresets).get();
    final staleIds = [
      for (final r in allRows)
        if (r.name.endsWith(stagingSuffix)) r.id
    ];
    if (staleIds.isNotEmpty) {
      await (_db.delete(_db.tuningPresets)
            ..where((t) => t.id.isIn(staleIds)))
          .go();
      allRows = [
        for (final r in allRows)
          if (!r.name.endsWith(stagingSuffix)) r
      ];
    }
    final rows = allRows;
    // 逐行容错：单个脏行（非法音名）只跳过该行，不打断整个 load
    // （a4 有 tryParse 兜底，预设行同样不能让启动后预设区永久不可用）。
    final presets = <TuningPreset>[];
    for (final r in rows) {
      try {
        presets.add(TuningPreset(
            id: 'custom-${r.id}',
            name: r.name,
            strings: r.notes.split(',').map(Note.parse).toList(),
            group: TuningGroup.custom));
      } on ArgumentError {
        // 非法音名行：跳过。
      }
    }
    custom = presets;
    final cur = await (_db.select(_db.settings)
            ..where((t) => t.key.equals('currentTuning')))
        .getSingleOrNull();
    if (cur != null) {
      current = [...builtinTunings, ...custom]
          .firstWhere((t) => t.id == cur.value, orElse: () => current);
    }
    notifyListeners();
  }

  /// 选中预设。写库失败时退回原预设再抛错：内存与库保持一致。
  Future<void> select(TuningPreset t) async {
    final before = current;
    current = t;
    notifyListeners();
    try {
      await _save('currentTuning', t.id);
    } catch (_) {
      current = before;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> setA4(double v) async {
    a4 = v;
    await _save('a4', v.toString());
    notifyListeners();
  }

  Future<TuningPreset> addCustom(String name, List<String> notes) async {
    final id = await _db.into(_db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: name, notes: notes.join(',')));
    final t = TuningPreset(
        id: 'custom-$id',
        name: name,
        strings: notes.map(Note.parse).toList(),
        group: TuningGroup.custom);
    custom = [...custom, t];
    notifyListeners();
    return t;
  }

  /// 更新自定义调弦（2026-12-01 编辑能力 + 暂存转正共用）。[notes] 为
  /// null 表示不改音高（如暂存转正只改名——音高锁定）。
  Future<void> updateCustom(TuningPreset t,
      {required String name, List<String>? notes}) async {
    final dbId = int.parse(t.id.substring('custom-'.length));
    await (_db.update(_db.tuningPresets)..where((x) => x.id.equals(dbId))).write(
        TuningPresetsCompanion(
            name: Value(name),
            notes: notes == null ? const Value.absent() : Value(notes.join(','))));
    final next = TuningPreset(
        id: t.id,
        name: name,
        strings: notes?.map(Note.parse).toList() ?? t.strings,
        group: TuningGroup.custom);
    custom = [for (final c in custom) c.id == t.id ? next : c];
    // 当前选中的就是它 → 换成更新后的对象（曲谱左上角按当前对象刷新）。
    if (current.id == t.id) current = next;
    notifyListeners();
  }

  /// 按音名序列（低音弦 → 高音弦，如 IR.tuning）查预设：内置优先、其次
  /// 自定义；**暂存不参与匹配**（否则二次打开同一曲谱会命中自己的暂存，
  /// 曲谱左上角显示"曲名-暂存"而非真实预设）。未命中返回 null。
  /// 逐弦按实际音高（MIDI）比：Gb3 与 F#3 算同，A1 与 A2 算不同；音名
  /// 解析不了的记录按未命中处理。
  TuningPreset? findPreset(List<String> notesLowToHigh) {
    final midis = tuningMidis(notesLowToHigh);
    if (midis == null) return null;
    for (final p in builtinTunings) {
      if (presetMatchesMidis(p.strings, midis)) return p;
    }
    for (final p in custom) {
      if (p.name.endsWith(stagingSuffix)) continue;
      if (presetMatchesMidis(p.strings, midis)) return p;
    }
    return null;
  }

  /// 自定义调弦查重（2026-12-01 用户定稿：音高 + 名字都查，命中即拦）。
  ///
  /// 返回与待保存调弦冲突的**已有自定义调弦**（用于提示"和哪个重复"），
  /// 无冲突返回 null。规则：
  /// - **音高相同**（六根弦逐一相等）或**名字相同**（trim 后精确比较，
  ///   不区分首尾空白）都算冲突——重名会让预设面板/曲谱左上角无法区分；
  /// - [excludeId]：编辑已有调弦时排除自己（否则改名会撞到自己）；
  /// - **暂存不参与查重**：暂存的音高就是曲谱调弦，用户另存同音高的
  ///   正式调弦是"自行保存"的正路，必须放行；
  /// - 内置预设不参与：自定义与内置同音高允许（"我的 Drop D"是常见
  ///   需求），同名的情形由用户自己避免。
  ///
  /// 音高冲突优先于名字冲突返回（同一条既同音又同名时只报音高）。
  TuningPreset? findConflict(String name, List<String> notes,
      {String? excludeId}) {
    final trimmed = name.trim();
    final midis = tuningMidis(notes);
    TuningPreset? byName;
    for (final p in custom) {
      if (p.id == excludeId) continue;
      if (p.name.endsWith(stagingSuffix)) continue;
      if (midis != null && presetMatchesMidis(p.strings, midis)) return p;
      if (byName == null && p.name.trim() == trimmed) byName = p;
    }
    return byName;
  }

  /// 调弦直达入口（2026-12-01）：让"当前调弦"等于 [notesLowToHigh]。
  /// 已有匹配预设 → 选用它，返回 false（未建暂存）；未匹配 → 清掉旧暂存、
  /// 建 "曲名-暂存" 并选为当前，返回 true。随后调音器页显示保存/返回钮。
  Future<bool> applyScoreTuning(String title, List<String> notes) async {
    final hit = findPreset(notes);
    if (hit != null) {
      await clearStaging();
      await select(hit);
      return false;
    }
    await clearStaging();
    final t = await addCustom('$title$stagingSuffix', notes);
    await select(t);
    return true;
  }

  /// 复用已有预设（暂存转正撞上同音高正式预设）：把"当前预设 = [to]"和
  /// "删除暂存 [staging]"放进同一个数据库事务，任一步失败都回滚；提交
  /// 成功后才更新内存并通知。失败时抛出，当前预设与暂存保持提交前的样子，
  /// 由调用方提示重试。
  Future<void> reuseStaging(TuningPreset staging, TuningPreset to) async {
    final dbId = int.parse(staging.id.substring('custom-'.length));
    await _db.transaction(() async {
      await _save('currentTuning', to.id);
      await (_db.delete(_db.tuningPresets)..where((t) => t.id.equals(dbId)))
          .go();
    });
    current = to;
    custom = custom.where((x) => x.id != staging.id).toList();
    notifyListeners();
  }

  /// 清除暂存（如有）：删库 + 从列表移除；当前选中的是它则回 Standard。
  Future<void> clearStaging() async {
    final s = staging;
    if (s == null) return;
    await deleteCustom(s);
  }

  Future<void> deleteCustom(TuningPreset t) async {
    final dbId = int.parse(t.id.substring('custom-'.length));
    await (_db.delete(_db.tuningPresets)..where((x) => x.id.equals(dbId))).go();
    custom = custom.where((x) => x.id != t.id).toList();
    if (current.id == t.id) current = builtinTunings.first;
    notifyListeners();
  }

  Future<void> _save(String k, String v) => _db
      .into(_db.settings)
      .insertOnConflictUpdate(SettingsCompanion.insert(key: k, value: v));
}
