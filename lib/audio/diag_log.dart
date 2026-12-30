import 'dart:io';

import 'package:path/path.dart' as p;

import '../build_info.dart';
import '../data/database.dart' show resolveDataRoot;

/// 真机诊断日志（2026-12-30 排查文档 C）：点按、准备、原生会话、路由变化
/// 等事件带相对时间记下来，用来在 iPad 上量"点按到首音"的软件耗时。
/// 只记技术量（耗时、计数、原因码、端口类型），不记设备名称与用户内容。
/// 行缓存在内存里，导出或手动落盘时才写文件（点按路径上不做文件 IO）。
class DiagLog {
  DiagLog._();

  static final DiagLog I = DiagLog._();

  static const _maxLines = 4000;

  final List<String> _lines = [];
  final Stopwatch _clock = Stopwatch()..start();
  bool _dirty = false;
  File? _file;

  /// 事件行（最新在末尾）。
  List<String> get lines => List.unmodifiable(_lines);

  void log(String event, [Map<String, Object?> data = const {}]) {
    final buf = StringBuffer(
        't=${_clock.elapsedMilliseconds} build=${buildCommitLabel()} $event');
    data.forEach((k, v) => buf.write(' $k=$v'));
    _lines.add(buf.toString());
    if (_lines.length > _maxLines) {
      _lines.removeRange(0, _lines.length - _maxLines);
    }
    _dirty = true;
  }

  /// 绑定落盘位置（数据根下的 `diag/audition.log`）；失败静默。
  Future<File?> attach() async {
    final existing = _file;
    if (existing != null) return existing;
    try {
      final root = await resolveDataRoot();
      final dir = Directory(p.join(root.path, 'diag'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _file = File(p.join(dir.path, 'audition.log'));
      return _file;
    } catch (_) {
      return null;
    }
  }

  /// 有新行时写盘（同步写小文件；导出前调用）。
  void flush() {
    final f = _file;
    if (!_dirty || f == null) return;
    try {
      f.writeAsStringSync('${_lines.join('\n')}\n');
      _dirty = false;
    } catch (_) {}
  }

  void clear() {
    _lines.clear();
    _dirty = true;
  }
}
