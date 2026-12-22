import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// iOS 音频会话（AVAudioSession）配置。播放引擎把会话完全交给 App：不配
/// 类别、不激活，App 不管就全程无声且不报错（2026-12-22 真机排查）。非 iOS
/// 平台全部是空操作。
const MethodChannel _channel = MethodChannel('guitarbar/audio_session');

int _recorders = 0;

/// 正在占用麦克风的采集器数量（调音器麦克风 / 干录）。大于 0 时激活会话
/// 不改类别：把输入类别降级成纯播放会打断采集。
bool get recordingActive => _recorders > 0;

void noteRecorderStarted() => _recorders++;

void noteRecorderStopped() {
  if (_recorders > 0) _recorders--;
}

/// 激活音频会话；没有采集在跑时配成播放类别（不受静音模式影响）。
Future<void> activateAudioSession() async {
  if (!Platform.isIOS) return;
  await _channel.invokeMethod<void>('activate', {'recording': recordingActive});
}
