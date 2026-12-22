import 'dart:io' show Platform;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/theme_settings.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('load 默认 system', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.mode, ThemeMode.system);
  });

  test('setMode(dark) → 新实例 load 得 dark', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    await s.setMode(ThemeMode.dark);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.mode, ThemeMode.dark);
  });

  test('setMode(system) 往返', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    await s.setMode(ThemeMode.dark);
    await s.setMode(ThemeMode.system);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.mode, ThemeMode.system);
  });

  test('toggleDebugDiagnostics 往返持久化', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.debugDiagnostics, isFalse);
    await s.toggleDebugDiagnostics();
    expect(s.debugDiagnostics, isTrue);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.debugDiagnostics, isTrue);
    await s2.toggleDebugDiagnostics();
    final s3 = ThemeSettingsState(db);
    await s3.load();
    expect(s3.debugDiagnostics, isFalse);
  });

  test('循环间预备拍开关：默认开，往返持久化', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.countInOnLoops, isTrue, reason: '缺省 = 每次回 A 前都打一小节');
    await s.setCountInOnLoops(false);
    expect(s.countInOnLoops, isFalse);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.countInOnLoops, isFalse);
    await s2.setCountInOnLoops(true);
    final s3 = ThemeSettingsState(db);
    await s3.load();
    expect(s3.countInOnLoops, isTrue);
  });

  test('曲谱播放音量：默认 1，设置后持久化，越界自动限制在 0–1', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.scoreVolume, 1.0);
    await s.setScoreVolume(0.35);
    expect(s.scoreVolume, closeTo(0.35, 1e-9));
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.scoreVolume, closeTo(0.35, 1e-3), reason: '重新打开仍是 0.35');
    await s2.setScoreVolume(5);
    expect(s2.scoreVolume, 1.0, reason: '上限 1');
    await s2.setScoreVolume(-1);
    expect(s2.scoreVolume, 0.0, reason: '下限 0');
  });

  test('界面缩放默认档位：iOS/iPadOS 115%，桌面 100%；切换落库并重新加载',
      () async {
    final theme = ThemeSettingsState(db);
    await theme.load();
    final expectedDefault = Platform.isIOS ? 1.15 : 1.0;
    expect(ThemeSettingsState.defaultUiScale, expectedDefault);
    expect(theme.uiScale, expectedDefault);

    await theme.setUiScale(1.3);
    expect(theme.uiScale, 1.3);
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('uiScale')))
        .getSingleOrNull();
    expect(saved?.value, '1.3');

    final reloaded = ThemeSettingsState(db);
    await reloaded.load();
    expect(reloaded.uiScale, 1.3);
  });
}
