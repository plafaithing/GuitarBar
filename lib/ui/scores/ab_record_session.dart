import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../audio/ab_recorder.dart';
import '../../core/score/practice_state.dart';

/// AB 干录的宿主接口：由曲谱详情页实现（第二步接线），流程控制
/// （[AbRecordSession]）只通过它与页面交互，不 import 页面私有成员。
abstract class AbRecordHost {
  /// 当前 AB 段 A 点（谱面时间轴秒数；未设为 null）。流程控制在开始
  /// 干录前与整个流程里按轮询周期读取——页面中途改 AB 会被随后生效。
  double? get loopA;

  /// 当前 AB 段 B 点（同上；有效 AB 要求 B > A）。
  double? get loopB;

  /// 宿主给定的录音目录（如 `scores/<id>/recordings/`），不存在时录音
  /// 器会自建。录音文件落在这里，流程控制不拼路径、不挑位置。
  String get recordingsDir;

  /// 曲谱目录（recordingsDir 的上级，如 `scores/<id>/`）。流程控制用它
  /// 把录音文件记成 [PracticeRecording.file] 要求的相对路径。
  String get scoreDir;

  /// 当前播放头位置（谱面时间轴秒数）。约定：**只要在播放就返回非
  /// null**（预备拍期间停在一个小于 A 的位置即可）；返回 null 即视为
  /// 播放已结束。流程控制按 [AbRecordSession.pollInterval] 周期轮询，
  /// 页面不需要主动推送位置。
  double? get positionSeconds;

  /// 开始"静音播放"：从 A 点起，先按当前倍速与 A 点小节拍号打 1 小节
  /// 预备拍，随后谱面声音静音、播放头照常推进。流程控制在进入预备拍
  /// 阶段时调用一次；返回时播放应已启动（播放头有位置可查）。
  Future<void> startSilentPlayback();

  /// 停止宿主播放。流程控制在到 B 点自动结束、手动停止、播放意外结束
  /// 时调用；重复调用与未播放时调用应安全。
  Future<void> stopPlayback();
}

/// AB 干录流程的阶段。
enum AbRecordPhase {
  /// 空闲：未在干录，可以开始（需 AB 有效）。
  idle,

  /// 预备拍：宿主已开始静音播放，播放头还没到 A 点，录音未开始。
  countIn,

  /// 录音中：播放头已过 A 点，录音器正在采集，等 B 点 / 手动停止。
  recording,
}

/// AB 段干录自检的流程控制（V1.4 规格 3.1 方案 A）：串联"预备拍 → 到
/// A 点开始录音 → 到 B 点（或手动 / 意外结束）收尾 → 生成记录并清理
/// 配额"整条流程。
///
/// - 页面（详情页）实现 [AbRecordHost] 提供播放与 AB 状态；录音由
///   [AbRecorder] 完成；流程控制自己不写数据库——[PracticeState]
///   的记录变化通过 [onStateDirty] 回调交给调用方保存。
/// - 位置获取是轮询式：按 [pollInterval] 周期查 [AbRecordHost
///   .positionSeconds]，页面不用主动推送；周期调度可注入
///   （schedulePeriodic），测试手动推进时间。
/// - 继承 [ChangeNotifier]：阶段 / 错误 / 记录变化后通知，页面监听后
///   重建面板（面板数据全部由构造参数传入，见 rec_panel.dart）。
class AbRecordSession extends ChangeNotifier {
  AbRecordSession({
    required this.host,
    required this.recorder,
    required this.state,
    this.onStateDirty,
    this.pollInterval = const Duration(milliseconds: 50),
    void Function(Duration interval, void Function() onTick)? schedulePeriodic,
  }) {
    // 轮询调度接缝：默认按真实时间 Timer.periodic；测试注入手动调用
    // onTick 的假调度器来控制时间推进。
    _schedule = schedulePeriodic ??
        (Duration interval, void Function() onTick) {
          _timer = Timer.periodic(interval, (_) => onTick());
        };
    // 录音器中途出错（拔麦、采集流断掉）：半截文件已由录音器删除，
    // 这里负责停播放、回空闲并报错，不留进行中的录音。
    _errSub = recorder.errors.listen(_onRecorderError);
    // 录音器设备端结束（拔麦等）：录音器自行收尾保留文件，流程按
    // "录音被中断"收尾并生成记录（2026-12-14 走查缺陷 7）。
    _endedSub = recorder.deviceEnded.listen(_onDeviceEnded);
  }

  final AbRecordHost host;
  final AbRecorder recorder;

  /// 录音记录挂在这里（增删由流程控制做，保存由调用方做）。
  final PracticeState state;

  /// [state] 的录音记录发生变化（新增 / 删除）后回调一次，调用方负责
  /// 持久化（写 practiceStateJson）。
  final void Function()? onStateDirty;

  /// 轮询播放头位置的周期（默认调度器用；注入 schedulePeriodic 时由
  /// 测试自行控制节奏）。
  final Duration pollInterval;

  late final void Function(Duration interval, void Function() onTick)
      _schedule;

  AbRecordPhase _phase = AbRecordPhase.idle;

  /// 当前阶段。
  AbRecordPhase get phase => _phase;

  String? _error;

  /// 最近一次的出错 / 异常提示（null = 无）。到 B 点正常结束不置位。
  String? get error => _error;

  /// 最近一条生成的录音记录（本会话内刚录完的优先；否则取 state 里
  /// 最新一条）。
  PracticeRecording? get lastRecording => _last ??
      (state.recordings.isEmpty ? null : state.recordings.last);
  PracticeRecording? _last;

  Timer? _timer;
  StreamSubscription<Object>? _errSub;
  StreamSubscription<AbRecording?>? _endedSub;
  bool _finishing = false;
  // 开始录音那一刻的 AB 两点：录音记录里的 A、B 用开始录音时的值
  //（宿主页面在录音进行中会忽略改 AB 的操作，这里再兜一道）。
  double? _recLoopA;
  double? _recLoopB;

  /// 进行中的收尾任务：收尾没跑完之前不接受新的开始（旧收尾的停播放
  /// 不能落在新流程的静音播放之后，2026-12-14 走查缺陷 8b），释放时也
  /// 要等它跑完。
  Future<void>? _finishTask;

  /// 进行中的"打开录音"操作（[AbRecorder.start] 打开麦克风可能要零点
  /// 几秒甚至等权限确认）：收尾先等它完成再停录音，否则 stop 落空、
  /// 麦克风打开后没人再去停（2026-12-14 走查缺陷 2）。
  Completer<void>? _opening;

  /// 已释放（页面销毁）：轮询与开始不再响应。
  bool _released = false;

  /// AB 段是否有效（A、B 都已设且 B > A）。无效时不能开始干录。
  bool get canStart {
    final a = host.loopA;
    final b = host.loopB;
    return a != null && b != null && b > a;
  }

  /// 点"开始干录"：进入预备拍阶段，让宿主从 A 点开始静音播放。AB 无效
  /// 时只置提示不启动（面板同时把按钮置灰）。已在流程中时忽略；收尾
  /// 进行中则等收尾完成后再开始（互斥，见 [_finishTask]）。
  Future<void> startRecording() async {
    if (_released) return;
    final finishing = _finishTask;
    if (finishing != null) await finishing;
    if (_phase != AbRecordPhase.idle) return;
    if (!canStart) {
      _error = '先设好 A、B 两点';
      notifyListeners();
      return;
    }
    _error = null;
    _phase = AbRecordPhase.countIn;
    notifyListeners();
    try {
      await host.startSilentPlayback();
    } catch (e) {
      _phase = AbRecordPhase.idle;
      _error = '无法开始播放：$e';
      notifyListeners();
      return;
    }
    _schedule(pollInterval, _poll);
  }

  /// 点"停止"：中途结束（预备拍阶段结束即放弃、录音阶段收尾已录内容）。
  Future<void> stopRecording() async {
    if (_phase == AbRecordPhase.idle || _finishing) return;
    await _finish();
  }

  /// 当前可用的录音列表（新到旧，最多 [PracticeState.maxRecordings]
  /// 条）：[state] 的记录与目录里的实际文件对照——文件已不存在（被删 /
  /// 被 prune）的记录不列出；目录里有文件但没有记录的也列出（只有文件
  /// 信息，AB 段为 null）。面板直接展示这份列表。
  Future<List<PracticeRecording>> loadRecordings() async {
    final actual = await recorder.listRecordings(host.recordingsDir);
    final byPath = <String, PracticeRecording>{
      for (final r in state.recordings) _absPath(r.file): r,
    };
    final out = <PracticeRecording>[];
    for (final a in actual) {
      final r = byPath[a.file.path];
      out.add(r ??
          PracticeRecording(
              file: _relPath(a.file.path), durationMs: a.durationMs));
    }
    return out.take(PracticeState.maxRecordings).toList();
  }

  /// 删除一条录音：删文件（已不存在时录音器静默返回）+ 删 [state] 记录
  /// + [onStateDirty] 回调保存。
  Future<void> deleteRecording(PracticeRecording r) async {
    await recorder.deleteRecording(_absPath(r.file));
    state.removeRecording(r.file);
    if (identical(_last, r)) _last = null;
    notifyListeners();
    onStateDirty?.call();
  }

  /// 释放会话资源（页面销毁时调用）：停轮询，流程还在进行（预备拍 /
  /// 录音中）时先按收尾处理——已录内容正常落记录、播放停掉；已在收尾
  /// 则等它跑完。然后解除对录音器两条流的监听，之后开始与轮询都不再
  /// 响应。与 [dispose] 的区别：[dispose] 立即断开不等收尾；本方法把
  /// 进行中的那次录音收好尾再断。
  Future<void> release() async {
    _released = true;
    _timer?.cancel();
    _timer = null;
    if (_phase == AbRecordPhase.recording && !_finishing) {
      await _finish(note: '页面关闭，已按已录内容保存');
    } else if (_phase == AbRecordPhase.countIn && !_finishing) {
      await _finish();
    } else if (_finishTask != null) {
      await _finishTask;
    }
    _errSub?.cancel();
    _errSub = null;
    _endedSub?.cancel();
    _endedSub = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _errSub?.cancel();
    _endedSub?.cancel();
    super.dispose();
  }

  // 周期轮询：预备拍阶段等播放头到 A 点开录音；录音阶段等播放头到 B 点
  // 自动收尾；位置为 null（宿主约定 = 播放已结束）随时收尾。
  void _poll() {
    if (_released || _phase == AbRecordPhase.idle || _finishing) return;
    final pos = host.positionSeconds;
    if (pos == null) {
      // 播放意外结束（到曲末、宿主自行停止等）：收尾，不留进行中的录音。
      unawaited(_finish(
          note: _phase == AbRecordPhase.recording
              ? '播放提前结束，已按已录内容保存'
              : '播放提前结束，未开始录音'));
      return;
    }
    if (_phase == AbRecordPhase.countIn) {
      final a = host.loopA;
      if (a != null && pos >= a) unawaited(_beginCapture());
      return;
    }
    final b = host.loopB;
    if (b != null && pos >= b) unawaited(_finish());
  }

  // 播放头到 A 点：开始录音。麦克风打不开（权限 / 设备失败）时取消轮
  // 询、停播放、回空闲并报错。
  Future<void> _beginCapture() async {
    _phase = AbRecordPhase.recording;
    _recLoopA = host.loopA;
    _recLoopB = host.loopB;
    notifyListeners();
    final opening = Completer<void>();
    _opening = opening;
    try {
      await recorder.start(host.recordingsDir);
    } catch (e) {
      _timer?.cancel();
      _timer = null;
      _phase = AbRecordPhase.idle;
      _error = '录音打不开：$e';
      try {
        await host.stopPlayback();
      } catch (_) {}
      notifyListeners();
    } finally {
      _opening = null;
      opening.complete();
    }
  }

  // 收尾：停录音（有内容则生成记录 + prune 配额）、停播放、回空闲。
  // [note] 非空且没录出内容时作为提示展示（如播放提前结束）。
  // [savedInfo] = 录音器已自行收尾保留的录音信息（设备端结束通知带回，
  // 2026-12-14 走查缺陷 7），非空时不再调 stop，直接用它生成记录。
  // 收尾进行中再次触发时并入正在跑的那次，不重入。
  Future<void> _finish({String? note, AbRecording? savedInfo}) {
    if (_finishing) return _finishTask ?? Future<void>.value();
    final task = _finishNow(note, savedInfo);
    _finishTask = task;
    return task;
  }

  Future<void> _finishNow(String? note, AbRecording? savedInfo) async {
    _finishing = true;
    _timer?.cancel();
    _timer = null;
    // 曲 id 相关的目录在这里先取定：收尾跨多个 await，期间宿主切歌后
    // pruneOld / 相对路径也不能落到新曲目录上。
    final recDir = host.recordingsDir;
    final scoreBase = host.scoreDir;
    // 停止时刻的播放头（停播放之前取）：提前手动停止的录音按它收口
    // B 点——回听叠打点用记录里的 A、B 与录音实长反推录制倍速，
    // B 是名义终点时反推出来的速度偏快（走查缺陷：打点对不上）。
    final stopAt = host.positionSeconds;
    final wasRecording = _phase == AbRecordPhase.recording;
    _phase = AbRecordPhase.idle;
    notifyListeners();
    // 打开录音还在进行：等它完成再停，否则 stop 落空、录音器打开后
    // 没人再去停；等待期间到达的停止请求已由本次收尾接管（2026-12-14
    // 走查缺陷 2）。
    final opening = _opening;
    if (opening != null) await opening.future;
    AbRecording? info;
    if (wasRecording) {
      try {
        info = savedInfo ?? await recorder.stop();
      } catch (e) {
        note ??= '录音出错：$e';
      }
    }
    try {
      await host.stopPlayback();
    } catch (_) {}
    if (info != null) {
      // A、B 用开始录音时的值；提前停止时 B 收口到实际停止位置（叠
      // 打点据此算出正确的录制倍速）。
      final a0 = _recLoopA ?? host.loopA;
      final b0 = _recLoopB ?? host.loopB;
      final rec = PracticeRecording(
        file: _relPath(info.file.path, base: scoreBase),
        durationMs: info.durationMs,
        loopA: a0,
        loopB: (a0 != null && b0 != null && stopAt != null && stopAt < b0)
            ? stopAt.clamp(a0, b0).toDouble()
            : b0,
        createdAt: DateTime.now(),
      );
      state.addRecording(rec);
      _last = rec;
      // 只保留最近 3 条文件；state.addRecording 自己也会挤掉最旧记录。
      try {
        await recorder.pruneOld(recDir);
      } catch (_) {}
      onStateDirty?.call();
    }
    // note（播放提前结束等）无论是否救回部分录音都要提示。
    if (note != null) _error = note;
    _finishing = false;
    notifyListeners();
  }

  // 录音器报错（广播流）：录音中 → 收尾作废；空闲期报错只记提示。
  void _onRecorderError(Object e) {
    if (_phase == AbRecordPhase.recording && !_finishing) {
      unawaited(_finish(note: '录音出错：$e，本次录音已作废'));
    } else {
      _error = '录音出错：$e';
      notifyListeners();
    }
  }

  // 录音器设备端结束（拔麦等，广播流）：录音器已自行停好并保留已录
  // 文件，这里按"录音被中断"收尾——用带回的信息生成记录，并给用户
  // 说明（2026-12-14 走查缺陷 7）。
  void _onDeviceEnded(AbRecording? info) {
    if (_released) return;
    if (_phase == AbRecordPhase.recording && !_finishing) {
      unawaited(_finish(
          note: '录音被设备端结束，已按已录内容保存', savedInfo: info));
    }
  }

  // 绝对路径 → 曲谱目录内的相对路径（正斜杠，PracticeRecording.file 的
  // 约定）；给不出相对路径时兜底存原路径。
  String _relPath(String path, {String? base}) {
    final dir = base ?? host.scoreDir;
    final root = dir.replaceAll('\\', '/').replaceAll(RegExp('/+\$'), '');
    final norm = path.replaceAll('\\', '/');
    if (root.isNotEmpty && norm.startsWith('$root/')) {
      return norm.substring(root.length + 1);
    }
    return norm;
  }

  // 相对路径（正斜杠）→ 本机绝对路径；历史数据存了绝对路径时原样返回。
  String _absPath(String rel) {
    final norm = rel.replaceAll('/', Platform.pathSeparator);
    if (File(norm).isAbsolute) return norm;
    final base = host.scoreDir;
    final sep = base.endsWith(Platform.pathSeparator) ? '' : Platform.pathSeparator;
    return '$base$sep$norm';
  }
}
