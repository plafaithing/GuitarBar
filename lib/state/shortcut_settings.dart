import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/database.dart';

/// 曲谱详情页可配置快捷键的动作（与设置面板行一一对应）。
enum ScoreShortcut {
  play,
  replay,
  stop,
  prev,
  next,
  loopA,
  loopB,
  rateDown,
  rateUp,
  tick,
  immersive,
  escape,
}

/// 默认绑定（与 V1.4 3.4 的硬编码一致）。escape 固定不可改：改掉了用户
/// 可能把自己锁在沉浸态 / 对话框里。
final Map<ScoreShortcut, LogicalKeyboardKey> kDefaultScoreShortcuts = {
  ScoreShortcut.play: LogicalKeyboardKey.space,
  ScoreShortcut.replay: LogicalKeyboardKey.keyR,
  ScoreShortcut.stop: LogicalKeyboardKey.keyS,
  ScoreShortcut.prev: LogicalKeyboardKey.arrowLeft,
  ScoreShortcut.next: LogicalKeyboardKey.arrowRight,
  ScoreShortcut.loopA: LogicalKeyboardKey.bracketLeft,
  ScoreShortcut.loopB: LogicalKeyboardKey.bracketRight,
  ScoreShortcut.rateDown: LogicalKeyboardKey.minus,
  ScoreShortcut.rateUp: LogicalKeyboardKey.equal,
  ScoreShortcut.tick: LogicalKeyboardKey.keyM,
  ScoreShortcut.immersive: LogicalKeyboardKey.keyF,
  ScoreShortcut.escape: LogicalKeyboardKey.escape,
};

/// 动作的中文说明（设置面板与冲突提示共用）。
const Map<ScoreShortcut, String> kScoreShortcutDesc = {
  ScoreShortcut.play: '播放 / 暂停',
  ScoreShortcut.replay: '重播：设了 AB 回 A 点，否则整曲从头',
  ScoreShortcut.stop: '结束播放并回到开头',
  ScoreShortcut.prev: 'GTP 上一小节；PDF / 图片上一页（PgUp 同效）',
  ScoreShortcut.next: 'GTP 下一小节；PDF / 图片下一页（PgDn 同效）',
  ScoreShortcut.loopA: '在当前播放位设 A 点',
  ScoreShortcut.loopB: '在当前播放位设 B 点',
  ScoreShortcut.rateDown: '倍速 −0.05',
  ScoreShortcut.rateUp: '倍速 +0.05',
  ScoreShortcut.tick: '播放打点三态：关 → 仅视觉 → 声音+视觉',
  ScoreShortcut.immersive: '沉浸全屏（播放条收成小圆球，点球展开）',
  ScoreShortcut.escape: '收起工具翼 → 退出沉浸 → 返回（固定）',
};

/// 键位的显示名（面板键帽与冲突提示用）。
String scoreKeyLabel(LogicalKeyboardKey k) {
  final named = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.space: '空格',
    LogicalKeyboardKey.arrowLeft: '←',
    LogicalKeyboardKey.arrowRight: '→',
    LogicalKeyboardKey.arrowUp: '↑',
    LogicalKeyboardKey.arrowDown: '↓',
    LogicalKeyboardKey.pageUp: 'PgUp',
    LogicalKeyboardKey.pageDown: 'PgDn',
    LogicalKeyboardKey.escape: 'Esc',
    LogicalKeyboardKey.enter: '回车',
    LogicalKeyboardKey.tab: 'Tab',
    LogicalKeyboardKey.backspace: '退格',
  };
  if (named.containsKey(k)) return named[k]!;
  final l = k.keyLabel;
  return l.isEmpty ? '?' : l.toUpperCase();
}

/// 曲谱详情页快捷键绑定：从 settings 表加载 / 持久化，可改键。
///
/// **按平台各存一份**（key 带操作系统后缀）：桌面 / 平板 / 手机各自的
/// 绑定互不覆盖，后续在新设备上编辑的是该设备自己的那份（2026-12-16
/// 用户要求"不同设备上也要有对应绑定"）。
class ShortcutSettings extends ChangeNotifier {
  ShortcutSettings(this._db);
  final AppDatabase _db;

  Map<ScoreShortcut, LogicalKeyboardKey> _map =
      Map.of(kDefaultScoreShortcuts);

  Map<ScoreShortcut, LogicalKeyboardKey> get bindings => Map.unmodifiable(_map);

  static String get _storeKey => 'scoreShortcuts:${Platform.operatingSystem}';

  Future<void> load() async {
    final row = await (_db.select(_db.settings)
          ..where((t) => t.key.equals(_storeKey)))
        .getSingleOrNull();
    final next = Map.of(kDefaultScoreShortcuts);
    if (row != null && row.value.isNotEmpty) {
      try {
        final raw = jsonDecode(row.value) as Map<String, dynamic>;
        for (final a in ScoreShortcut.values) {
          if (a == ScoreShortcut.escape) continue; // 固定
          final id = raw[a.name];
          if (id is! int) continue;
          final k = LogicalKeyboardKey.findKeyByKeyId(id);
          if (k != null) next[a] = k;
        }
      } catch (_) {
        // 脏数据回默认，不打断启动。
      }
    }
    _map = next;
    notifyListeners();
  }

  LogicalKeyboardKey keyFor(ScoreShortcut a) =>
      _map[a] ?? kDefaultScoreShortcuts[a]!;

  /// 占用 [k] 的动作（排除 [except]）；无占用返回 null。
  ScoreShortcut? actionFor(LogicalKeyboardKey k, {ScoreShortcut? except}) {
    for (final e in _map.entries) {
      if (e.key == except) continue;
      if (e.value == k) return e.key;
    }
    return null;
  }

  /// 改键。escape 不可改；与别的动作撞键返回占用者（不改），成功返回
  /// null 并落库。
  Future<ScoreShortcut?> rebind(ScoreShortcut a, LogicalKeyboardKey k) async {
    if (a == ScoreShortcut.escape) return ScoreShortcut.escape;
    final conflict = actionFor(k, except: a);
    if (conflict != null) return conflict;
    _map[a] = k;
    await _persist();
    notifyListeners();
    return null;
  }

  Future<void> reset() async {
    _map = Map.of(kDefaultScoreShortcuts);
    await _persist();
    notifyListeners();
  }

  Future<void> _persist() async {
    final raw = {
      for (final e in _map.entries) e.key.name: e.value.keyId,
    };
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: _storeKey, value: jsonEncode(raw)));
  }
}
