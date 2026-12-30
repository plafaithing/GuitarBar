import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import 'diag_log.dart';

/// iOS 音频会话（AVAudioSession）配置。播放引擎把会话完全交给 App：不配
/// 类别、不激活，App 不管就全程无声且不报错（2026-12-22 真机排查）。非 iOS
/// 平台全部是空操作。
const MethodChannel _channel = MethodChannel('guitarbar/audio_session');

int _recorders = 0;

/// 正在占用麦克风的采集器数量（调音器麦克风 / 干录）。大于 0 时激活会话
/// 不改类别：把输入类别降级成纯播放会打断采集。
bool get recordingActive => _recorders > 0;

/// 会话被改写（录音启停、路由变化、系统中断）时回调：试听据此作废
/// "已准备"状态，下次点按重新确认。
void Function(String reason)? onSessionChanged;

bool _handlerInstalled = false;

/// 原生侧主动上报会话事件（`sessionEvent`：激活前后的类别、路由变化的原因
/// 与端口类型、系统中断）。只记技术量，不记设备名称。
void _ensureHandler() {
  if (_handlerInstalled) return;
  _handlerInstalled = true;
  _channel.setMethodCallHandler((call) async {
    if (call.method != 'sessionEvent') return null;
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    DiagLog.I.log('native', args);
    final kind = args['kind'];
    if (kind == 'route' || kind == 'interruption') {
      onSessionChanged?.call(kind as String);
    }
    return null;
  });
}

void noteRecorderStarted() {
  _recorders++;
  DiagLog.I.log('recorder:start', {'count': _recorders});
  onSessionChanged?.call('recording');
}

void noteRecorderStopped() {
  if (_recorders > 0) _recorders--;
  DiagLog.I.log('recorder:stop', {'count': _recorders});
  onSessionChanged?.call('recording');
}

/// 激活音频会话；没有采集在跑时配成播放类别（不受静音模式影响）。
Future<void> activateAudioSession() async {
  if (!Platform.isIOS) return;
  _ensureHandler();
  await _channel.invokeMethod<void>('activate', {'recording': recordingActive});
}
