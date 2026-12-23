import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../core/score/dark_score_tone.dart';
import '../data/database.dart';

/// 主题模式状态：从 settings 表加载/持久化，驱动 MaterialApp.themeMode。
class ThemeSettingsState extends ChangeNotifier {
  ThemeSettingsState(this._db);
  final AppDatabase _db;

  ThemeMode mode = ThemeMode.system;

  /// 调试诊断显示开关（调音页诊断行默认隐藏，开关打开才显示）。
  bool debugDiagnostics = false;

  /// 循环间预备拍（2026-12-02 用户需求）：AB 循环回到 A 点前是否再打
  /// 一小节打点。开 = 每次回到 A 前都打；关 = 每次开始播放后只在**第一次**
  /// 回到 A 时打，之后直接续播（渐进提速换档时同样不再打）。默认开。
  bool countInOnLoops = true;

  /// 曲谱播放音量 0–1（2026-12-07 用户需求）：只作用于曲谱页的声音
  /// （音符 + 打点），不影响节拍器页、调音器参考音与系统音量。默认 1。
  double scoreVolume = 1.0;

  /// 界面缩放档位（100% / 115% / 130%）：iPad 上原界面偏小，默认 115%；
  /// 桌面默认 100%（行为不变）。
  static const List<double> uiScaleOptions = [1.0, 1.15, 1.3];
  static double get defaultUiScale => Platform.isIOS ? 1.15 : 1.0;
  double uiScale = defaultUiScale;

  /// 深色模式下 PDF / 图片曲谱的全局默认护眼档位（默认暖黑反色）。
  DarkScoreTone darkScoreTone = DarkScoreTone.invert;

  /// 柔光默认亮度（0.48..0.86，默认 0.68）。
  double darkScoreSoftBrightness = darkSoftBrightnessDefault;

  /// 是否允许曲谱页单曲独立调节（默认开；关闭不清除已存单曲偏好）。
  bool allowPerScoreDarkTone = true;

  Future<void> load() async {
    final row = await (_db.select(_db.settings)
            ..where((t) => t.key.equals('themeMode')))
        .getSingleOrNull();
    mode = switch (row?.value) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    final dbg = await (_db.select(_db.settings)
            ..where((t) => t.key.equals('debugDiagnostics')))
        .getSingleOrNull();
    debugDiagnostics = dbg?.value == '1';
    // 缺省 = 开（与曲谱页直读同一 key 的口径一致：只有存了 '0' 才算关）。
    final countIn = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('countInOnLoops')))
        .getSingleOrNull();
    countInOnLoops = countIn?.value != '0';
    final vol = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('scoreVolume')))
        .getSingleOrNull();
    scoreVolume = (double.tryParse(vol?.value ?? '') ?? 1.0).clamp(0.0, 1.0).toDouble();
    final scaleRow = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('uiScale')))
        .getSingleOrNull();
    final storedScale = double.tryParse(scaleRow?.value ?? '');
    uiScale = storedScale != null &&
            storedScale >= uiScaleOptions.first &&
            storedScale <= uiScaleOptions.last
        ? storedScale
        : defaultUiScale;
    final toneRow = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('darkScoreTone')))
        .getSingleOrNull();
    darkScoreTone =
        DarkScoreTone.tryParse(toneRow?.value) ?? DarkScoreTone.invert;
    final softRow = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('darkScoreSoftBrightness')))
        .getSingleOrNull();
    final storedSoft = double.tryParse(softRow?.value ?? '');
    darkScoreSoftBrightness = storedSoft != null &&
            storedSoft >= darkSoftBrightnessMin &&
            storedSoft <= darkSoftBrightnessMax
        ? storedSoft
        : darkSoftBrightnessDefault;
    final allowRow = await (_db.select(_db.settings)
          ..where((t) => t.key.equals('allowPerScoreDarkTone')))
        .getSingleOrNull();
    // 缺省 = 开（只有存了 '0' 才算关）。
    allowPerScoreDarkTone = allowRow?.value != '0';
    notifyListeners();
  }

  Future<void> setDarkScoreTone(DarkScoreTone v) async {
    darkScoreTone = v;
    notifyListeners();
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'darkScoreTone', value: v.storage));
  }

  Future<void> setDarkScoreSoftBrightness(double v) async {
    darkScoreSoftBrightness = v
        .clamp(darkSoftBrightnessMin, darkSoftBrightnessMax)
        .toDouble();
    notifyListeners();
    await _db.into(_db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'darkScoreSoftBrightness',
        value: darkScoreSoftBrightness.toStringAsFixed(3)));
  }

  Future<void> setAllowPerScoreDarkTone(bool on) async {
    allowPerScoreDarkTone = on;
    notifyListeners();
    await _db.into(_db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'allowPerScoreDarkTone', value: on ? '1' : '0'));
  }

  Future<void> setUiScale(double v) async {
    uiScale = v.clamp(uiScaleOptions.first, uiScaleOptions.last).toDouble();
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'uiScale', value: uiScale.toString()));
    notifyListeners();
  }

  Future<void> setMode(ThemeMode m) async {
    mode = m;
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'themeMode', value: m.name));
    notifyListeners();
  }

  Future<void> toggleDebugDiagnostics() async {
    debugDiagnostics = !debugDiagnostics;
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(
            key: 'debugDiagnostics', value: debugDiagnostics ? '1' : '0'));
    notifyListeners();
  }

  Future<void> setCountInOnLoops(bool on) async {
    countInOnLoops = on;
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(
            key: 'countInOnLoops', value: on ? '1' : '0'));
    notifyListeners();
  }

  /// 设置曲谱播放音量（0–1，越界自动限制）。曲谱页打开时读取同一 key。
  Future<void> setScoreVolume(double v) async {
    scoreVolume = v.clamp(0.0, 1.0).toDouble();
    await _db.into(_db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(
            key: 'scoreVolume', value: scoreVolume.toStringAsFixed(3)));
    notifyListeners();
  }
}
