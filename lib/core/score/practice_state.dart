import 'dart:convert';

import 'dark_score_tone.dart';

/// 单曲练琴状态（V1.4 规格 2.2）：随曲谱存 `scores.practiceStateJson`，
/// 打开曲谱时恢复上次的倍速、AB 段、插针位置、书签与录音记录。
/// 纯 Dart 模型，不依赖 Flutter。
///
/// JSON 字段名（驼峰）：
/// - PracticeState：lastRate / lastLoopA / lastLoopB / lastPosSeconds /
///   bookmarks / recordings
/// - PracticeBookmark：name / loopA / loopB / rate
/// - PracticeRecording：file / durationMs / loopA / loopB / createdAt
///   （createdAt 为 Unix 毫秒时间戳整数）
///
/// 解析宽容（库里 JSON 可能被手改或来自旧版本）：损坏 JSON、缺字段、
/// 类型不对一律回落默认值不抛错；未知字段忽略；超出数量上限的条目
/// 丢弃；数值越界夹到范围内。
double _clampRate(num v) {
  final d = v.toDouble();
  return d < 0.25 ? 0.25 : (d > 3.0 ? 3.0 : d);
}

double _clampSeconds(num v) {
  final d = v.toDouble();
  return d < 0 ? 0 : d;
}

int _clampMs(num v) {
  final i = v.toInt();
  return i < 0 ? 0 : i;
}

/// 数值字段守卫：必须是有限数。JSON 里的超范围数（如 1e400 解码成
/// Infinity）与 NaN 解析不了——Infinity 过 toInt() 会抛错，整组练琴
/// 状态就都读不出来（2026-12-14 走查缺陷 4），一律按缺字段处理回落
/// 默认值。
bool _usable(Object? v) => v is num && v.isFinite;

class PracticeState {
  PracticeState({
    this.lastRate = 1.0,
    this.lastLoopA,
    this.lastLoopB,
    this.lastPosSeconds,
    this.darkTone,
    this.darkSoftBrightness,
    List<PracticeBookmark>? bookmarks,
    List<PracticeRecording>? recordings,
  })  : bookmarks = bookmarks ?? [],
        recordings = recordings ?? [];

  static const maxBookmarks = 4;
  static const maxRecordings = 3;

  /// 上次倍速（0.25–3.0）。
  double lastRate;

  /// 上次 AB 段与插针位置（谱面时间轴秒数；null = 未设）。
  double? lastLoopA;
  double? lastLoopB;
  double? lastPosSeconds;

  /// 单曲深色滤色覆盖（'invert' | 'soft' | 'raw'；null = 跟随全局）。
  String? darkTone;

  /// 单曲柔光亮度覆盖（0.48..0.86；null = 跟随全局）。
  double? darkSoftBrightness;

  final List<PracticeBookmark> bookmarks;
  final List<PracticeRecording> recordings;

  Map<String, dynamic> toJson() => {
        'lastRate': lastRate,
        if (lastLoopA != null) 'lastLoopA': lastLoopA,
        if (lastLoopB != null) 'lastLoopB': lastLoopB,
        if (lastPosSeconds != null) 'lastPosSeconds': lastPosSeconds,
        if (darkTone != null) 'darkTone': darkTone,
        if (darkSoftBrightness != null)
          'darkSoftBrightness': darkSoftBrightness,
        'bookmarks': [for (final b in bookmarks) b.toJson()],
        'recordings': [for (final r in recordings) r.toJson()],
      };

  /// 宽容解析：接受 JSON 字符串或已解码的值；不是对象/解析失败返回默认。
  factory PracticeState.fromJson(Object? json) {
    Object? decoded = json;
    if (json is String) {
      try {
        decoded = jsonDecode(json);
      } catch (_) {
        return PracticeState();
      }
    }
    if (decoded is! Map) return PracticeState();
    final state = PracticeState(
      lastRate: _usable(decoded['lastRate'])
          ? _clampRate(decoded['lastRate'] as num)
          : 1.0,
      lastLoopA: _usable(decoded['lastLoopA'])
          ? _clampSeconds(decoded['lastLoopA'] as num)
          : null,
      lastLoopB: _usable(decoded['lastLoopB'])
          ? _clampSeconds(decoded['lastLoopB'] as num)
          : null,
      lastPosSeconds: _usable(decoded['lastPosSeconds'])
          ? _clampSeconds(decoded['lastPosSeconds'] as num)
          : null,
      darkTone: DarkScoreTone.tryParse(decoded['darkTone'])?.storage,
      darkSoftBrightness: _usable(decoded['darkSoftBrightness']) &&
              (decoded['darkSoftBrightness'] as num).toDouble() >=
                  darkSoftBrightnessMin &&
              (decoded['darkSoftBrightness'] as num).toDouble() <=
                  darkSoftBrightnessMax
          ? (decoded['darkSoftBrightness'] as num).toDouble()
          : null,
    );
    final bs = decoded['bookmarks'];
    if (bs is List) {
      for (final e in bs) {
        if (e is Map) state.bookmarks.add(PracticeBookmark.fromJson(e));
      }
      if (state.bookmarks.length > maxBookmarks) {
        state.bookmarks.removeRange(maxBookmarks, state.bookmarks.length);
      }
    }
    final rs = decoded['recordings'];
    if (rs is List) {
      for (final e in rs) {
        if (e is Map) state.recordings.add(PracticeRecording.fromJson(e));
      }
      if (state.recordings.length > maxRecordings) {
        state.recordings.removeRange(maxRecordings, state.recordings.length);
      }
    }
    return state;
  }

  /// 增或改书签：同名替换，否则追加；超过 [maxBookmarks] 丢最旧。
  void upsertBookmark(PracticeBookmark b) {
    final i = bookmarks.indexWhere((e) => e.name == b.name);
    if (i >= 0) {
      bookmarks[i] = b;
    } else {
      bookmarks.add(b);
      if (bookmarks.length > maxBookmarks) bookmarks.removeAt(0);
    }
  }

  /// 按名字删书签；无同名返回 false。
  bool removeBookmark(String name) {
    final i = bookmarks.indexWhere((e) => e.name == name);
    if (i < 0) return false;
    bookmarks.removeAt(i);
    return true;
  }

  /// 加入录音记录（列表尾为最新）；超过 [maxRecordings] 丢最旧。
  void addRecording(PracticeRecording r) {
    recordings.add(r);
    while (recordings.length > maxRecordings) {
      recordings.removeAt(0);
    }
  }

  /// 按录音文件相对路径删记录；无此文件返回 false。
  bool removeRecording(String file) {
    final i = recordings.indexWhere((e) => e.file == file);
    if (i < 0) return false;
    recordings.removeAt(i);
    return true;
  }
}

/// 详情页第 3 行分段书签：AB 段 + 倍速快照，每曲最多 4 个。
class PracticeBookmark {
  const PracticeBookmark({
    this.name = '',
    this.loopA = 0.0,
    this.loopB = 0.0,
    this.rate = 1.0,
  });

  final String name;

  /// AB 段（谱面时间轴秒数）。
  final double loopA;
  final double loopB;

  /// 倍速（0.25–3.0）。
  final double rate;

  Map<String, dynamic> toJson() =>
      {'name': name, 'loopA': loopA, 'loopB': loopB, 'rate': rate};

  factory PracticeBookmark.fromJson(Object? json) {
    if (json is! Map) return const PracticeBookmark();
    return PracticeBookmark(
      name: json['name'] is String ? json['name'] as String : '',
      loopA: _usable(json['loopA']) ? _clampSeconds(json['loopA'] as num) : 0.0,
      loopB: _usable(json['loopB']) ? _clampSeconds(json['loopB'] as num) : 0.0,
      rate: _usable(json['rate']) ? _clampRate(json['rate'] as num) : 1.0,
    );
  }
}

/// AB 干录草稿记录（每曲最多 3 条；文件本体在 `scores/<id>/recordings/`，
/// 随曲谱整目录备份/回收站/彻底删除一起走，这里只记元数据）。
class PracticeRecording {
  const PracticeRecording({
    this.file = '',
    this.durationMs = 0,
    this.loopA,
    this.loopB,
    this.createdAt,
  });

  /// 相对曲谱目录 `scores/<id>/` 的相对路径，统一正斜杠，如
  /// `recordings/rec-1734182400000.wav`——曲谱整目录挪入回收站或整库
  /// 备份按目录打包时，相对路径不失效。
  final String file;

  /// 录音时长（毫秒）。
  final int durationMs;

  /// 录制时的 AB 段（谱面时间轴秒数；null = 未设）。
  final double? loopA;
  final double? loopB;

  /// 创建时间；null = 未知（历史数据缺字段）。
  final DateTime? createdAt;

  Map<String, dynamic> toJson() => {
        'file': file,
        'durationMs': durationMs,
        if (loopA != null) 'loopA': loopA,
        if (loopB != null) 'loopB': loopB,
        if (createdAt != null) 'createdAt': createdAt!.millisecondsSinceEpoch,
      };

  factory PracticeRecording.fromJson(Object? json) {
    if (json is! Map) return const PracticeRecording();
    return PracticeRecording(
      file: json['file'] is String ? json['file'] as String : '',
      durationMs:
          _usable(json['durationMs']) ? _clampMs(json['durationMs'] as num) : 0,
      loopA: _usable(json['loopA']) ? _clampSeconds(json['loopA'] as num) : null,
      loopB: _usable(json['loopB']) ? _clampSeconds(json['loopB'] as num) : null,
      createdAt: json['createdAt'] is int
          ? DateTime.fromMillisecondsSinceEpoch(json['createdAt'] as int)
          : null,
    );
  }
}
