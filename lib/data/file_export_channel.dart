import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// iOS 文件导出面板通道（原生侧见 ios/Runner/AppDelegate.swift）。
const String fileExportChannelName = 'guitarbar/file_export';

/// 平台判断接缝：Windows 测试环境里 Platform.isIOS 恒为 false，测试把
/// 它设为 true 即可走 iOS 分支；生产代码不设置。
@visibleForTesting
bool? debugForceIOS;

bool get isIOSPlatform => debugForceIOS ?? Platform.isIOS;

/// iOS 导出：字节交给原生写临时文件后弹系统导出面板（另存副本）。
/// 只有原生确认已写入所选位置才返回 true；用户取消返回 false。
Future<bool> saveFileOnIOS(Uint8List bytes, {required String name}) async {
  final ok = await const MethodChannel(fileExportChannelName)
      .invokeMethod<bool>('saveFile', {'name': name, 'bytes': bytes});
  return ok ?? false;
}
