import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/shortcut_settings.dart';

void main() {
  late AppDatabase db;
  late ShortcutSettings sc;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    sc = ShortcutSettings(db);
    await sc.load();
  });
  tearDown(() => db.close());

  test('默认绑定与 V1.4 硬编码一致', () {
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.space);
    expect(sc.keyFor(ScoreShortcut.immersive), LogicalKeyboardKey.keyF);
    expect(sc.keyFor(ScoreShortcut.escape), LogicalKeyboardKey.escape);
  });

  test('改键落库，重 load 读回', () async {
    expect(await sc.rebind(ScoreShortcut.play, LogicalKeyboardKey.keyP), isNull);
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.keyP);
    final sc2 = ShortcutSettings(db);
    await sc2.load();
    expect(sc2.keyFor(ScoreShortcut.play), LogicalKeyboardKey.keyP);
    // 其余动作不受影响。
    expect(sc2.keyFor(ScoreShortcut.tick), LogicalKeyboardKey.keyM);
  });

  test('撞键拒绝：返回占用者且不改动', () async {
    final conflict =
        await sc.rebind(ScoreShortcut.play, LogicalKeyboardKey.keyR);
    expect(conflict, ScoreShortcut.replay);
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.space);
  });

  test('escape 固定不可改', () async {
    final r = await sc.rebind(ScoreShortcut.escape, LogicalKeyboardKey.keyQ);
    expect(r, ScoreShortcut.escape);
    expect(sc.keyFor(ScoreShortcut.escape), LogicalKeyboardKey.escape);
  });

  test('恢复默认', () async {
    await sc.rebind(ScoreShortcut.play, LogicalKeyboardKey.keyP);
    await sc.reset();
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.space);
    final sc2 = ShortcutSettings(db);
    await sc2.load();
    expect(sc2.keyFor(ScoreShortcut.play), LogicalKeyboardKey.space);
  });

  test('绑定按平台各存一份（多设备互不覆盖）', () async {
    await sc.rebind(ScoreShortcut.play, LogicalKeyboardKey.keyP);
    final row = await (db.select(db.settings)
          ..where((t) => t.key.equals('scoreShortcuts:${Platform.operatingSystem}')))
        .getSingle();
    final raw = jsonDecode(row.value) as Map<String, dynamic>;
    expect(raw['play'], LogicalKeyboardKey.keyP.keyId);
    // 别的平台的 key 不存在 → 该平台 load 回默认。
    expect(
        await (db.select(db.settings)
              ..where((t) => t.key.equals('scoreShortcuts:otheros')))
            .getSingleOrNull(),
        isNull);
  });

  test('脏数据回默认不抛错', () async {
    await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'scoreShortcuts:${Platform.operatingSystem}', value: '{bad json'));
    final sc2 = ShortcutSettings(db);
    await sc2.load();
    expect(sc2.keyFor(ScoreShortcut.play), LogicalKeyboardKey.space);
  });
}
