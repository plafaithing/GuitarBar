import 'dart:io';

import 'package:flutter/services.dart';

/// iOS 从**照片 App** 选图片（原生 PHPickerViewController，在
/// ios/Runner/AppDelegate.swift；无需相册权限）。返回拷到临时目录的图片
/// 路径；用户取消返回空列表。
///
/// 非 iOS 或通道不可用返回 null，调用方回退到文件选择器（Windows 行为
/// 不变，始终走文件对话框）。
Future<List<String>?> pickImagesFromPhotos({required bool multiple}) async {
  if (!Platform.isIOS) return null;
  try {
    final raw = await const MethodChannel('guitarbar/photo_picker')
        .invokeMethod<List<Object?>>(
            'pickImages', <String, Object?>{'limit': multiple ? 0 : 1});
    return [for (final p in raw ?? const []) p.toString()];
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  } catch (_) {
    return null;
  }
}
