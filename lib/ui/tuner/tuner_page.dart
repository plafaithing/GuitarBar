import 'dart:async';
import 'dart:io' show Platform, Process, ProcessStartMode;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show PlatformException;
import 'package:provider/provider.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../audio/guitar_audition.dart';
import '../../audio/mic_pitch_stream.dart';
import '../../audio/pitch_detector.dart';
import '../../audio/tuner_tracker.dart';
import '../../core/music/note.dart';
import '../../core/music/tuning.dart';
// drift 生成的数据类 TuningPreset 与 core/music/tuning.dart 重名，hide 之。
import '../../data/database.dart' hide TuningPreset;
import '../../state/theme_settings.dart';
import '../../state/tuning_jump.dart';
import '../../state/tuning_state.dart';
import '../scores/score_detail_page.dart';
import '../scores/scores_page.dart';
import '../../ui/theme.dart';
import '../tip_bar.dart';
import 'guitar_headstock.dart';
import 'preset_editor.dart';
import 'preset_sheet.dart';

enum _TunerMode { guitar, chromatic }

/// 采集通道在诊断行里的名字。
String _captureModeLabel(String mode) => switch (mode) {
      'wasapi-raw' => '原始信号',
      'wasapi' => '系统共享',
      'record' => '通用',
      _ => '-',
    };

class TunerPage extends StatefulWidget {
  /// 音高来源（测试里注入假流用）；null = 用麦克风。
  final Stream<PitchEstimate?>? pitchStream;

  /// 当前时刻（毫秒，只要求单调递增；测试里注入假时钟用）；null = 用页面
  /// 自己的秒表。
  final int Function()? nowMs;

  /// "打开声音录制设置"按钮的动作（测试里注入用）；null = 打开系统的
  /// 声音面板。
  final VoidCallback? openSoundSettings;

  /// 表盘网格的横线向下流动一格用的时间：背景在动，停在中间的目标圆看
  /// 起来就在缓慢向前行进（2026-12-13 用户需求）。竖线和中央基准线不
  /// 动，圆的左右位置仍然只表示偏低 / 偏高。Duration.zero = 不流动。
  final Duration gridFlow;

  /// 调音器页签是否处于当前可见页签（根页常驻保活，切页不会销毁本页）。
  /// 离开页签时只停麦克风采集、保留用户的开关意愿，回来时再恢复。
  final bool active;

  /// 试听发声入口（测试注入假试听；null = 全应用共享 GuitarAudition.I）。
  final GuitarAudition? audition;

  const TunerPage({
    super.key,
    this.pitchStream,
    this.nowMs,
    this.openSoundSettings,
    this.gridFlow = const Duration(seconds: 3),
    this.active = true,
    this.audition,
  });
  @override
  State<TunerPage> createState() => _TunerPageState();
}

/// 琴头需要的那几个值：命中弦、有没有声音、折算后的音分。记录类型按值
/// 比较，值没变就不会触发琴头重建。
typedef _HeadState = ({int hit, bool hasPitch, int cents});

class _TunerPageState extends State<TunerPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const _auditionSource = 'tuner';
  /// 停止试听后再等一段设备回声尾音才恢复校准判定。
  static const _echoTail = Duration(milliseconds: 400);
  /// 兜底：试听状态异常地一直为"正在发声"时，最多暂停这么久就恢复。
  static const _auditionMaxPause = Duration(seconds: 10);

  late final GuitarAudition _audition = widget.audition ?? GuitarAudition.I;
  _TunerMode _mode = _TunerMode.guitar;
  int? _lockedString;
  // 用户希望开着采集（失败/切页不丢）；实际是否在监听看 _sub != null / _micOn。
  bool _wantMic = false;
  bool _micOn = false;
  StreamSubscription<PitchEstimate?>? _sub;
  // 单例（关机序列引用同一实例）：_mic 字段已移除。
  // 最近一次麦克风打开错误（页面内面板与诊断行共用；成功打开后清掉）。
  String? _lastError;
  // 最近一次失败是否属于权限被拒（决定引导文案与设置入口）。
  bool _micPermissionDenied = false;
  // 设备列表轮询重入保护。
  bool _refreshingDevices = false;
  // 输入设备（D2）：'' = 系统默认设备；选择持久化到 settings(key: micDeviceId)。
  List<InputDevice> _devices = [];
  String _selectedDeviceId = '';
  // 设备列表轮询（D4）：2s 一次，有变化才重建；插拔耳机实时可见。
  Timer? _devicePollTimer;
  // T1：未检测提示「弹拨任意琴弦开始调音」2 秒后自动淡出。
  Timer? _hintTimer;

  // —— 读数的来源与显示（2026-12-11 稳定性升级）——
  // 麦克风每来一帧，交给 TunerTracker 滤波得到一份快照；界面只监听下面
  // 几个 ValueNotifier 做局部刷新，音高流回调里不再整页 setState。
  final _tracker = TunerTracker();

  /// 当前快照：处于哪种状态、目标音、目标音分。
  final _snapshot = ValueNotifier<TunerSnapshot>(TunerSnapshot.idle);

  /// 指针此刻显示的位置（音分）。由每帧阻尼动画向 [_snapshot] 的目标
  /// 逼近：响应连续、不会每来一帧就重启一次动画。
  final _displayCents = ValueNotifier<double>(0);
  late final Ticker _frame = createTicker(_onFrame);
  Duration _lastFrame = Duration.zero;

  /// 到位确认时目标环轻弹一下。
  late final AnimationController _pop = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 180));
  late final Animation<double> _popScale = TweenSequence<double>([
    TweenSequenceItem(
        tween: Tween(begin: 1.0, end: 1.14).chain(CurveTween(curve: Curves.easeOut)),
        weight: 40),
    TweenSequenceItem(
        tween: Tween(begin: 1.14, end: 1.0).chain(CurveTween(curve: Curves.easeIn)),
        weight: 60),
  ]).animate(_pop);

  /// 琴头只在命中弦 / 有无声音 / 音分变化时重建。
  final _head = ValueNotifier<_HeadState>((hit: -1, hasPitch: false, cents: 0));

  /// 「弹拨任意琴弦开始调音」提示是否还要显示（2 秒后或一有声音就收起）。
  final _showHint = ValueNotifier<bool>(true);

  /// 诊断行的刷新计数：麦克风每来一帧加一，只重建诊断文本（页面不再
  /// 随音高整页重建，诊断数值要靠它刷新）。
  final _diagTick = ValueNotifier<int>(0);

  /// 上一次构建时的调弦与 A4。变了说明读数的依据变了，旧读数不再成立。
  List<String>? _lastLabels;
  double? _lastA4;

  /// 已校准的弦：同一根弦连续 [_calibrateMs] 毫秒确认在准后记下，按钮常绿。
  /// 换调弦 / A4 时清空。
  static const _calibrateMs = 2000;
  final _calibrated = ValueNotifier<Set<int>>(<int>{});
  int _steadyString = -1;
  int _steadySinceMs = 0;

  /// 试听期间暂停校准判定（不清已校准的弦）：播放声、停止后的回声尾音
  /// 和超时兜底都由这几个计时器/标志管理。
  bool _calibrationPaused = false;
  bool _auditionTimedOut = false;
  int _auditionStarts = 0;
  Timer? _auditionTailTimer;
  Timer? _auditionMaxTimer;

  /// 读数时钟（只要求单调递增，不受系统时间调整影响）。
  final _clock = Stopwatch();

  /// 最近一次有效检测的音名/音分（2026-11-13 渐隐防黑胶囊）：回到空闲
  /// 时目标音为空，渐隐动画带着上次的音名淡出，不会只剩一个空壳。
  Note? _lastNote;
  int _lastCents = 0;

  /// "疑似被系统降噪拦截"引导条：是否显示；关掉之后这次不再提示。
  bool _showMicHint = false;
  bool _micHintDismissed = false;

  /// 设备栏（含引导条、诊断行）排版后的实际高度；还没量过时为 null。
  double? _devBarMeasured;
  final _devBarKey = GlobalKey();

  /// 表盘网格的流动：循环推进 0→1（走一格），只驱动网格那一层重画，
  /// 页面本身不重建。关着（gridFlow 为零）时是 null。
  AnimationController? _gridFlow;

  void Function(String)? _previousOnError;
  late final void Function(String) _auditionError = _showAuditionError;

  void _showAuditionError(String message) {
    if (!mounted || !widget.active) return;
    ScaffoldMessenger.of(context).showSnackBar(tipBar(Text(message)));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _clock.start();
    _previousOnError = _audition.onError;
    _audition.onError = _auditionError;
    _auditionStarts = _audition.starts;
    _audition.addListener(_onAuditionChanged);
    _audition.holdDevice(); // 前台期间保持输出设备运行，点弦不必每次重启设备
    if (widget.gridFlow > Duration.zero) {
      _gridFlow = AnimationController(
          vsync: this, duration: widget.gridFlow, lowerBound: 0, upperBound: 1)
        ..repeat();
    }
    // 注入了音高来源（测试）：不碰麦克风，也不枚举输入设备。
    final injected = widget.pitchStream;
    if (injected != null) {
      _micOn = true;
      _sub = injected.listen(_onPitch,
          onError: (Object _) => _resetTracking(),
          onDone: () {
            if (mounted) {
              _micOn = false;
              _resetTracking();
            }
          });
    } else {
      _wantMic = true;
      // 自动枚举输入设备只在页签可见且应用在前台时进行（见 _mayEnumerate）。
      if (_mayEnumerate) {
        unawaited(_initDevices());
        _syncDevicePolling();
      }
    }
    _hintTimer = Timer(const Duration(seconds: 2), () {
      _showHint.value = false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _devicePollTimer?.cancel();
    _hintTimer?.cancel();
    _auditionTailTimer?.cancel();
    _auditionMaxTimer?.cancel();
    _audition.removeListener(_onAuditionChanged);
    _audition.releaseDevice();
    _audition.stop(_auditionSource);
    if (identical(_audition.onError, _auditionError)) {
      _audition.onError = _previousOnError;
    }
    _sub?.cancel();
    _frame.dispose();
    _pop.dispose();
    _gridFlow?.dispose();
    _snapshot.dispose();
    _displayCents.dispose();
    _head.dispose();
    _calibrated.dispose();
    _showHint.dispose();
    _diagTick.dispose();
    if (widget.pitchStream == null) {
      unawaited(MicPitchStream.I.stop()); // 单例复用：页面销毁只停流，释放留给关机序列
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TunerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active == widget.active) return;
    if (widget.active) {
      _audition.holdDevice();
    } else {
      _audition.releaseDevice();
    }
    if (widget.pitchStream != null) return; // 测试注入的假流不归页签管
    _syncDevicePolling();
    if (widget.active) unawaited(_initDevices()); // 恢复可见：先刷新一次
    unawaited(_enqueueMic(_syncMicWithTab));
  }

  /// 应用是否在前台（退后台 / 锁屏时为假）。
  bool _appResumed = true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _appResumed) return;
    _appResumed = resumed;
    _syncDevicePolling();
  }

  /// 自动枚举输入设备的资格：页签可见且应用在前台。隐藏页的轮询会让
  /// record 插件改写共享音频会话（切到 playAndRecord），播放路由跟着来回
  /// 变——蓝牙耳机下表现为点按发声延迟 1–2 秒（2026-12-30 排查文档）。
  /// 用户主动开麦、选设备、点重试不受此限制。
  bool get _mayEnumerate => widget.active && _appResumed;

  /// 按资格启停 2 秒轮询：没资格就停掉计时器（不再发起原生枚举）。
  void _syncDevicePolling() {
    if (widget.pitchStream != null) return;
    if (_mayEnumerate) {
      _devicePollTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(_refreshDevices());
      });
    } else {
      _devicePollTimer?.cancel();
      _devicePollTimer = null;
    }
  }

  /// 麦克风启停串行队列：启动/停止都是异步的，页签切换与连点开关并发执行
  /// 会让状态错乱（界面显示关麦而采集仍在跑）。
  Future<void> _micQueue = Future<void>.value();

  Future<void> _enqueueMic(Future<void> Function() op) {
    final next = _micQueue.then((_) => op());
    _micQueue = next.catchError((Object _) {});
    return next;
  }

  /// 按当前页签与用户意愿对齐采集状态（队列里执行，状态取执行时的那一刻）。
  Future<void> _syncMicWithTab() async {
    if (!widget.active) {
      // 离开页签只停采集，_wantMic 保留（记住用户想开着，回来再恢复）。
      if (_sub != null) await _releaseMic();
    } else if (_wantMic && _sub == null) {
      await _startMic();
    }
  }

  Future<void> _releaseMic() async {
    final sub = _sub;
    _sub = null;
    _micOn = false;
    // 先退订再停流：停流会关闭音高流触发 onDone，先把监听退掉，
    // 避免 onDone 把状态误置。
    await sub?.cancel();
    try {
      await MicPitchStream.I.stop();
    } catch (_) {}
    _resetTracking();
  }

  Future<void> _retryMic() => _enqueueMic(() async {
        if (!mounted || !widget.active) return;
        _wantMic = true;
        if (_sub != null) return;
        await _startMic();
      });

  /// 权限被拒与设备类失败分开判断（权限类给系统设置引导，设备类给占用提示）。
  static bool _isPermissionError(Object e) {
    if (e is StateError) return e.message.contains('权限');
    if (e is PlatformException) {
      final text = '${e.code} ${e.message ?? ''}'.toLowerCase();
      return text.contains('权限') ||
          text.contains('permission') ||
          text.contains('denied');
    }
    return false;
  }

  void _setMicFailure(String error, {required bool permission}) {
    if (!mounted) return;
    _micOn = false;
    _lastError = error;
    _micPermissionDenied = permission;
    // 失败时不再显示「弹拨任意琴弦开始调音」，避免误导。
    _showHint.value = false;
    _hintTimer?.cancel();
    _hintTimer = null;
    _resetTracking();
    if (mounted) setState(() {});
  }

  void _restartHint() {
    _showHint.value = true;
    _hintTimer?.cancel();
    _hintTimer = Timer(const Duration(seconds: 2), () {
      _showHint.value = false;
    });
  }

  Future<bool> _startMic() async {
    if (!mounted) return false;
    if (_sub != null) return true;
    try {
      MicPitchStream.I.currentDeviceName = _deviceDisplayName(_selectedDeviceId);
      final stream = await MicPitchStream.I.start(
          deviceId: _selectedDeviceId.isEmpty ? null : _selectedDeviceId);
      // 等设备打开的这段时间里页面可能已经关掉或切走了：没人再监听这个流，
      // 当场关掉麦克风（回到页签会按 _wantMic 重新打开）。
      if (!mounted || !widget.active || !_wantMic) {
        try {
          await MicPitchStream.I.stop();
        } catch (_) {}
        return false;
      }
      _sub = stream.listen(
        _onPitch,
        // 错误契约（见 MicPitchStream）：错误原样转发、结束时收到 done。
        onError: (Object _) {
          _resetTracking();
          if (mounted) setState(() {});
        },
        onDone: () {
          _sub = null;
          _micOn = false;
          _resetTracking();
          if (mounted && _wantMic && widget.active) {
            // 采集流被外部结束（锁屏/切后台被系统停掉、设备端结束等）：
            // 记为可重试的失败（显示面板与重试钮），设备轮询会自动重开。
            _setMicFailure('麦克风采集中断', permission: false);
          } else if (mounted) {
            setState(() {});
          }
        },
      );
      _micOn = true;
      final wasFailed = _lastError != null;
      _lastError = null; // 重开成功，清掉上次的错误
      _micPermissionDenied = false;
      if (wasFailed) _restartHint(); // 重试成功：恢复引导提示
      _clock
        ..reset()
        ..start();
      if (mounted) setState(() {});
      return true;
    } on StateError catch (e) {
      _setMicFailure(e.message, permission: _isPermissionError(e));
      return false;
    } on Exception catch (e) {
      // 打开设备失败（权限/设备被占用/虚拟声卡异常等，多为 PlatformException）：
      // 页面内面板承载，不再用根 ScaffoldMessenger 弹底部提示。
      _setMicFailure(e.toString(), permission: _isPermissionError(e));
      return false;
    }
  }

  /// 读取已保存设备 + 系统输入设备列表；保存的设备已消失则回系统默认。
  Future<void> _initDevices() async {
    if (!_mayEnumerate) return;
    final db = context.read<AppDatabase>();
    final row = await (db.select(db.settings)
            ..where((t) => t.key.equals('micDeviceId')))
        .getSingleOrNull();
    if (!mounted || !_mayEnumerate) return;
    final saved = row?.value ?? '';
    final devices = await MicPitchStream.I.listDevices();
    if (!mounted || !_mayEnumerate) return;
    final exists = saved.isEmpty || devices.any((d) => d.id == saved);
    setState(() {
      _devices = devices;
      _selectedDeviceId = exists ? saved : '';
    });
    // T2：打开软件即自动开始调音；用户意愿已在 initState 置真，离页回来再开。
    // 轮询已先判过拒绝授权时不再启动（RC04：拒绝后不重复查权限）。
    if (!_wantMic || _sub != null || !widget.active || _micPermissionDenied) {
      return;
    }
    await _enqueueMic(() async {
      if (!mounted ||
          !_wantMic ||
          _sub != null ||
          !widget.active ||
          _micPermissionDenied) {
        return;
      }
      await _startMic();
    });
  }

  /// 切换输入设备：立即持久化；若用户希望开着采集则停旧流、用新设备重开
  /// （此前失败过也重开，换设备本身就是一种恢复尝试）。
  Future<void> _onDeviceChanged(String? deviceId) async {
    if (deviceId == null) return;
    setState(() => _selectedDeviceId = deviceId);
    final db = context.read<AppDatabase>();
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'micDeviceId', value: deviceId));
    if (!mounted || !_wantMic || !widget.active) return;
    await _enqueueMic(() async {
      if (!mounted || !_wantMic || !widget.active) return;
      if (_sub != null) {
        await _releaseMic();
      } else {
        try {
          await MicPitchStream.I.stop();
        } catch (_) {}
      }
      if (!mounted) return;
      _resetTracking();
      await _startMic();
    });
  }

  /// 声音刚起来就被掐断的情况反复出现（起音后 3 个窗口之内就归于静音），
  /// 多半是系统的麦克风降噪或音频增强在处理琴声：提示用户去关掉。
  /// 已经在用原始信号通道时不提示（那条通道本来就绕过了系统处理）。
  void _checkMicInterference() {
    // Windows 专属引导（系统麦克风降噪/音频增强提示）：其他平台无此问题。
    if (!Platform.isWindows) return;
    if (_micHintDismissed || _showMicHint) return;
    final mic = MicPitchStream.I;
    if (mic.shortWakes >= 3 && mic.captureMode != 'wasapi-raw') {
      setState(() => _showMicHint = true);
    }
  }

  /// 打开系统的"声音"面板并直达"录制"页（参数 ,,1），让用户去关掉麦克风
  /// 的音频增强。打不开时静默（提示条本身还留着，不影响调音）。
  void _openSoundSettings() {
    if (!Platform.isWindows) return;
    final injected = widget.openSoundSettings;
    if (injected != null) {
      injected();
      return;
    }
    // 系统面板打不开时静默（引导条还留着，不影响调音）。启动进程的
    // 错误是异步到达的，要接在返回的 Future 上。
    unawaited(Process.start(
        'rundll32.exe', ['shell32.dll,Control_RunDLL', 'mmsys.cpl,,1'],
        mode: ProcessStartMode.detached).then<void>((_) {},
        onError: (Object _) {}));
  }

  /// 权限被拒时的系统授权引导（按平台给出路径）。
  String _micPermissionGuide() {
    if (Platform.isIOS) {
      return '请在 系统设置 › GuitarBar › 麦克风 中开启后重试';
    }
    if (Platform.isWindows) {
      return '请在 系统设置 › 隐私和安全性 › 麦克风 中允许应用访问麦克风后重试';
    }
    return '请在系统设置中允许 GuitarBar 访问麦克风后重试';
  }

  /// iOS 打开本应用设置页（失败静默：提示文字还在，不影响重试）。
  Future<void> _openSystemSettings() async {
    if (!Platform.isIOS) return;
    try {
      await launchUrl(Uri.parse('app-settings:'));
    } catch (_) {}
  }

  /// 采集失败时的页面内面板：标题 + 平台引导 + 重试（设备类附简短原因）。
  Widget _micErrorPanel(GuitarBarPalette p) {
    final accent = p.negative;
    final permission = _micPermissionDenied;
    final reason =
        permission || _lastError == null ? null : '原因：$_lastError';
    return Container(
      key: const Key('tuner-mic-error'),
      constraints: const BoxConstraints(maxWidth: 520),
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
      decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: accent.withValues(alpha: 0.28))),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.mic_off, size: 16, color: accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text('麦克风未开启',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: p.ink)),
            ),
            TextButton(
                key: const Key('tuner-mic-retry'),
                onPressed: () => unawaited(_retryMic()),
                style: TextButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(horizontal: 8)),
                child: Text('重试',
                    style: TextStyle(fontSize: 12, color: p.dataHue))),
          ]),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
                permission
                    ? _micPermissionGuide()
                    : '麦克风打开失败，请检查设备是否被占用后重试',
                style: TextStyle(fontSize: 12, color: p.ink)),
          ),
          if (reason != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, right: 8),
              child: Text(reason,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: p.muted)),
            ),
          if (permission && Platform.isIOS)
            TextButton(
                key: const Key('tuner-mic-open-settings'),
                onPressed: () => unawaited(_openSystemSettings()),
                style: TextButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(horizontal: 8)),
                child: Text('打开系统设置',
                    style: TextStyle(fontSize: 12, color: p.dataHue))),
        ],
      ),
    );
  }

  /// 系统降噪拦截的引导条：贴在设备栏上方，可以关掉。窗口窄的时候文字
  /// 和按钮分成两行，保证"请关闭音频增强"这句指引完整显示。
  Widget _micHintBar(GuitarBarPalette p, {required bool stacked}) {
    final dataHue = p.dataHue;
    final text = Text('疑似被 Windows 麦克风降噪或音频增强拦截，请关闭「音频增强」',
        maxLines: stacked ? 4 : 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: p.ink));
    final button = TextButton(
        key: const Key('tuner-open-sound-settings'),
        onPressed: _openSoundSettings,
        style: TextButton.styleFrom(
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 8)),
        child: Text('打开声音录制设置',
            style: TextStyle(fontSize: 12, color: dataHue)));
    final closeButton = IconButton(
        tooltip: '关闭提示',
        visualDensity: VisualDensity.compact,
        iconSize: 16,
        color: p.muted,
        onPressed: () => setState(() {
          _showMicHint = false;
          _micHintDismissed = true;
        }),
        icon: const Icon(Icons.close));
    final icon = Icon(Icons.info_outline, size: 16, color: dataHue);
    return Container(
      key: const Key('tuner-mic-hint'),
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.fromLTRB(12, 2, 2, 2),
      decoration: BoxDecoration(
          color: dataHue.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: dataHue.withValues(alpha: 0.28))),
      child: stacked
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Row(children: [
                  icon,
                  const SizedBox(width: 8),
                  Expanded(child: text),
                  closeButton,
                ]),
                button,
              ],
            )
          : Row(children: [
              icon,
              const SizedBox(width: 8),
              Expanded(child: text),
              button,
              closeButton,
            ]),
    );
  }

  /// 麦克风每来一帧（约 43ms 一次）走这里：交给滤波器，再把新快照发给
  /// 界面上监听它的那几块。这里不整页重建。
  void _onPitch(PitchEstimate? e) {
    if (!mounted) return;
    _diagTick.value++;
    _checkMicInterference();
    final state = context.read<TuningState>();
    final nowMs = widget.nowMs?.call() ?? _clock.elapsedMilliseconds;
    final snap = _tracker.feed(e,
        nowMs: nowMs,
        strings: state.current.strings,
        a4: state.a4,
        isChromatic: _mode == _TunerMode.chromatic,
        lockedString: _lockedString);
    _applySnapshot(snap);
    _trackCalibration(snap, nowMs);
  }

  /// 试听发声状态变化：开始发声即暂停校准判定并清掉连续计时；停声后再
  /// 等一段回声尾音恢复；超时兜底只在没有新请求却一直显示在发声时生效
  /// （每次新点按都重设兜底，避免反复试听累计超过上限被提前放行）。
  void _onAuditionChanged() {
    if (!mounted) return;
    final newRequest = _audition.starts != _auditionStarts;
    if (newRequest) {
      _auditionStarts = _audition.starts;
      _auditionTimedOut = false;
      _auditionMaxTimer?.cancel();
      _auditionMaxTimer = null;
      _steadyString = -1;
    }
    if (_audition.isSounding) {
      _auditionTailTimer?.cancel();
      _auditionTailTimer = null;
      if (_auditionTimedOut) return; // 已超时放行：忽略残留的发声状态
      if (!_calibrationPaused) {
        _calibrationPaused = true;
        _steadyString = -1;
      }
      _auditionMaxTimer ??= Timer(_auditionMaxPause, () {
        if (!mounted) return;
        _auditionTimedOut = true;
        _calibrationPaused = false;
        _steadyString = -1;
      });
      return;
    }
    if (_auditionTimedOut) {
      _auditionTimedOut = false;
      _calibrationPaused = false;
      _steadyString = -1;
      _auditionMaxTimer?.cancel();
      _auditionMaxTimer = null;
      return;
    }
    if (!_calibrationPaused) return;
    _auditionMaxTimer?.cancel();
    _auditionMaxTimer = null;
    _auditionTailTimer?.cancel();
    _auditionTailTimer = Timer(_echoTail, () {
      _auditionTailTimer = null;
      if (!mounted || _audition.isSounding) return;
      _calibrationPaused = false;
      _steadyString = -1;
    });
  }

  /// 校准计时：同一根弦连续 [_calibrateMs] 毫秒确认在准 → 记为已校准；
  /// 断音、换弦、偏离都从头再算。试听期间暂停判定（已校准的弦保留）。
  /// 六根都校准后提示一次。
  void _trackCalibration(TunerSnapshot snap, int nowMs) {
    if (_calibrationPaused) {
      _steadyString = -1;
      return;
    }
    final i = snap.targetStringIndex;
    if (snap.phase != TunerPhase.active ||
        !snap.inTuneConfirmed ||
        i < 0 ||
        i >= 6 ||
        _calibrated.value.contains(i)) {
      _steadyString = -1;
      return;
    }
    if (_steadyString != i) {
      _steadyString = i;
      _steadySinceMs = nowMs;
      return;
    }
    if (nowMs - _steadySinceMs < _calibrateMs) return;
    final next = {..._calibrated.value, i};
    _calibrated.value = next;
    _steadyString = -1;
    if (next.length == 6) showTip(context, const Text('六弦已校准，可以练了'));
  }

  /// 换了模式 / 调弦 / 锁定弦，或者麦克风出错：读数回到空闲，指针滑回中轴。
  void _resetTracking() {
    _tracker.reset();
    _steadyString = -1;
    if (mounted) _applySnapshot(TunerSnapshot.idle);
  }

  void _applySnapshot(TunerSnapshot snap) {
    _snapshot.value = snap;
    if (snap.phase == TunerPhase.idle) {
      _head.value = (hit: -1, hasPitch: false, cents: 0);
    } else {
      // 用户开始调音 → 引导提示即刻消失（2026-11-20 用户需求：不与观感
      // 抢戏；timer 一并撤）。
      if (_showHint.value) {
        _showHint.value = false;
        _hintTimer?.cancel();
      }
      _lastNote = snap.targetNote;
      _lastCents = snap.deviationCents;
      // 琴头自己按「有声音且音分 ≤ 3」判绿，这里把确认态折算进去：还没
      // 确认时不让它先变绿，已确认后不会因为滞回带内的偏差又变回。
      _head.value = (
        hit: snap.targetStringIndex,
        hasPitch: true,
        cents: snap.inTuneConfirmed
            ? 0
            : (snap.deviationCents.abs() <= TunerTracker.inTuneCents
                ? 4
                : snap.deviationCents)
      );
    }
    if (snap.justConfirmed) _pop.forward(from: 0);
    // 指针已经在目标位置（比如空闲时麦克风又送来一帧空的输入）就不启动
    // 动画，免得每来一帧都空转。
    final target = _displayTarget(snap);
    if (!_frame.isActive && (_displayCents.value - target).abs() >= 0.005) {
      _lastFrame = Duration.zero;
      _frame.start();
    }
  }

  /// 指针的显示目标（启动判定与每帧推进共用这一个值，口径一致）：确认
  /// 到位且偏差 ≤2.5 音分时向中轴收半——轻量吸附，调准后指针温和靠向
  /// 0 线停稳，不引入新状态。
  double _displayTarget(TunerSnapshot snap) {
    final target = snap.phase == TunerPhase.idle ? 0.0 : snap.targetCents;
    if (snap.inTuneConfirmed && target.abs() <= 2.5) return target * 0.5;
    return target;
  }

  /// 每帧一步：指针向目标逼近一阶阻尼的一步（没有超调、速度连续）。
  /// 检测中稳重跟手（时间常数 170ms）；空闲时舒缓地滑回中轴（140ms）。
  void _onFrame(Duration elapsed) {
    final dt = ((elapsed - _lastFrame).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _lastFrame = elapsed;
    final snap = _snapshot.value;
    final target = _displayTarget(snap);
    final tau = snap.phase == TunerPhase.idle ? 0.14 : 0.17;
    var d = _displayCents.value;
    d += (target - d) * (1 - math.exp(-dt / tau));
    // 到位即停：静止时不空转每帧回调。
    if ((target - d).abs() < 0.005) d = target;
    _displayCents.value = d;
    if (d == target) _frame.stop();
  }

  String _deviceDisplayName(String id) {
    if (id.isEmpty) return '系统默认设备';
    for (final d in _devices) {
      if (d.id == id) return d.label;
    }
    return '未知设备';
  }

  /// 设备列表实时刷新（D4）：重新枚举输入设备，id 集合有变化才 setState；
  /// 选中设备被拔则回退系统默认并按实际打开结果提示；用户希望开着采集时
  /// 若无监听则重新尝试打开（设备列表变化也可能是权限刚放行）。
  Future<void> _refreshDevices() async {
    if (_refreshingDevices || !_mayEnumerate) return;
    _refreshingDevices = true;
    try {
      final devices = await MicPitchStream.I.listDevices();
      if (!mounted || !_mayEnumerate) return;
      if (setEquals(devices.map((d) => d.id).toSet(),
          _devices.map((d) => d.id).toSet())) {
        // 设备列表没变，但采集可能被外部中断（后台/锁屏/设备端结束）后
        // 还没恢复：只要用户希望开着、页签在前台、且不是权限被拒（避免
        // 反复弹授权），就用轮询顺带自动重开。
        if (_wantMic &&
            widget.active &&
            _sub == null &&
            _lastError != null &&
            !_micPermissionDenied) {
          await _enqueueMic(() async {
            if (!mounted || !widget.active || !_wantMic || _sub != null) {
              return;
            }
            await _startMic();
          });
        }
        return; // 无变化不重建
      }
      final removed = _selectedDeviceId.isNotEmpty &&
          !devices.any((d) => d.id == _selectedDeviceId);
      setState(() {
        _devices = devices;
        if (removed) _selectedDeviceId = '';
      });
      // 拒绝授权后不自动重开（RC04：避免轮询反复查权限）；点重试或切回
      // 页签才会再试。
      if (!_wantMic || !widget.active || _micPermissionDenied) return;
      if (removed) {
        await _enqueueMic(() async {
          if (!mounted || !widget.active || !_wantMic) return;
          if (_sub != null) {
            await _releaseMic();
          } else {
            // 流可能已被设备端结束但底层状态未清干净：重开前先停干净。
            try {
              await MicPitchStream.I.stop();
            } catch (_) {}
          }
          final ok = await _startMic();
          if (ok && mounted && widget.active) {
            ScaffoldMessenger.of(context).showSnackBar(
                tipBar(const Text('设备已移除，已回退系统默认设备')));
          }
        });
      } else if (_sub == null) {
        await _enqueueMic(() async {
          if (!mounted || !widget.active || !_wantMic || _sub != null) return;
          await _startMic();
        });
      }
    } finally {
      _refreshingDevices = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<TuningState>();
    final labels = [for (final n in state.current.strings) n.name];
    final basisChanged = state.a4 != _lastA4 ||
        (_lastLabels != null && !_listEq(_lastLabels!, labels));
    // 换了调弦或 A4：没有声音时留着的那份读数是按旧依据算的（最长保留
    // 950ms），立刻收回；正在出声时不用管，下一帧就按新依据重算。构建
    // 期间不能改监听器（正在构建的这一帧会报错），挪到这一帧之后。
    if (basisChanged) {
      _lastLabels = labels;
      _lastA4 = state.a4;
      if (_calibrated.value.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _calibrated.value = <int>{};
            _steadyString = -1;
          }
        });
      }
      if (_snapshot.value.phase == TunerPhase.hold) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _resetTracking();
        });
      }
    }
    // 自动/手动切换、点弦锁定之后读数的依据变了：锁定弦不再由当前频率推断，
    // 交给滤波器按新的锁定弦处理（见 _onLockChanged / _onStringTap）。
    // 页面高度自适应：琴头（网格区）吃掉剩余竖向空间，让设备栏自然
    // 贴到可视底部——窄屏（pad 竖屏比例）时 body 位于底部导航之上，
    // 即"菜单栏上方"（Scaffold 自动扣除）。窗口太矮时整页滚动不溢出。
    // 2026-11-05 用户反馈：网格区域高度 +10%，随屏幕自适应放大缩小。
    // （此前为修 label 遮挡把系数压到 0.46——遮挡已改 hintText 方案，
    // 现恢复贴底自适应。）
    // 2026-11-05 二次重构（用户走查：headHeight 撑不满视口，设备栏悬在
    // 中间）——设备栏改 **Stack 钉底**：任何屏幕比例贴可视底部，pad 竖屏
    // 时 body 位于底部导航上方（Scaffold 自动扣除）。滚动内容底部预留
    // 96px；琴头网格区随屏幕自适应（0.52 系数）。
    return LayoutBuilder(builder: (context, viewport) {
      // 矮窗口（Windows 最小窗口 900×620、iPad 分屏、放大文字后的手机高度）：
      // 压缩网格与顶部间距，优先保住六弦琴头与音准反馈在首屏（2026-12-28
      // 2.0 评审）。
      final tight = viewport.maxHeight < 660;
      final topPad = tight ? 10.0 : 24.0;
      final headHeight = tight
          ? (viewport.maxHeight * 0.38).clamp(170.0, 260.0)
          : ((viewport.maxHeight - 170) * 0.52).clamp(280.0, 720.0);
      // 设备栏实际占位（2026-11-12 用户二轮：吉他和设备栏之间尽量减少
      // 空间、增大网格）：底偏移 12 + 下拉行 48（诊断行开启 +40）。
      // 旧预留 96 + 底距 24 → 吉他到设备栏 ~60px 空隙，收紧后 ~12px，
      // 让出的空间全给网格区。
      // 2026-11-12 二轮：去掉 kDebugMode 守卫——release 版里它恒 false，
      // 用户开「调试模式」开关也永远看不到诊断行（实测"没什么变化"的
      // 根因）。开关（debugDiagnostics）是唯一判据，release 也生效。
      final diagnostics =
          context.watch<ThemeSettingsState>().debugDiagnostics;
      // 设备栏上方可能多一条"疑似被系统降噪拦截"的引导条。
      final micHint = _showMicHint;
      // 窄屏下引导条分两行排（文字一行、按钮一行），占位更高。
      final micHintStacked =
          micHint && MediaQuery.sizeOf(context).width < 520;
      final devBarEstimated = 48.0 +
          (diagnostics ? 40.0 : 0.0) +
          (micHint ? (micHintStacked ? 84.0 : 56.0) : 0.0);
      // 诊断行在窄窗口下会折行，估算值不够。排版后量出设备栏的实际高度，
      // 下一帧按实测值给上方内容让位。
      final devBarHeight = _devBarMeasured ?? devBarEstimated;
      WidgetsBinding.instance.addPostFrameCallback((_) => _measureDevBar());
      const devBarBottom = 12.0;
      // 调弦直达（2026-12-01）：有会话时设备栏上方多一行「保存调弦 /
      // 返回曲谱」。保存钮仅当暂存还在时显示——保存流程走完后消失
      //（用户定稿）；返回钮随会话存在。
      final jump = context.watch<TuningJump>();
      final jumpBarHeight = jump.active ? 48.0 : 0.0;
      final devAreaHeight = devBarHeight + jumpBarHeight;
      // 网格区（表盘）高度 = **吃掉全部剩余视口**（2026-11-12 用户诉求：
      // 「吉他下方至设备栏中间空白很多」→ 放大音准方块区、吉他下移填
      // 充空白——旧 0.14 系数 + 200 封顶在 pad 竖屏留 ~109px 底部空白）。
      // 剩余 = 视口 − 设备栏占位 − 滚动 padding(28: 顶24 底4) − 固定行区
      // (228) − 琴头。窗口矮时 clamp 下限 120 → 整页滚动（保底不溢出）。
      final gaugeHeight = tight
          ? (viewport.maxHeight * 0.15).clamp(72.0, 110.0)
          : (viewport.maxHeight - (devBarBottom + devAreaHeight + 12) - 28 - 228 - headHeight)
              .clamp(120.0, 480.0);
      return SizedBox(
        height: viewport.maxHeight,
        child: Stack(children: [
          Positioned.fill(
            bottom: devBarBottom + devAreaHeight + 12,
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(24, topPad, 24, 4),
              child: Column(children: [
        // 窄屏（360 宽）一行放不下时，右侧两个按钮折到下一行，不溢出。
        Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          SegmentedButton<_TunerMode>(
            segments: const [
              ButtonSegment(value: _TunerMode.guitar, label: Text('吉他模式')),
              ButtonSegment(value: _TunerMode.chromatic, label: Text('半音调音器')),
            ],
            selected: {_mode},
            onSelectionChanged: (s) {
              setState(() => _mode = s.first);
              _resetTracking();
            },
          ),
          Row(mainAxisSize: MainAxisSize.min, children: [
          IconButton(
              onPressed: () => _showA4Dialog(context, state),
              tooltip: 'A4 参考音高',
              icon: Text('A4=${state.a4.toStringAsFixed(0)}',
                  style: TextStyle(
                      fontSize: 14,
                      color: context.palette.muted,
                      fontFeatures: const [FontFeature.tabularFigures()]))),
          IconButton(
              // 右上 = 一键新建自定义（编辑器）；左上入口 = 选/管预设。
              onPressed: () async {
                final created = await showPresetEditor(context, state);
                if (created != null && mounted) {
                  await _afterCreate(this.context, state, created);
                }
              },
              tooltip: '新建自定义调弦',
              icon: Icon(Icons.add_circle_outline,
                  color: context.palette.ink)),
          ]),
        ]),
        SizedBox(height: tight ? 0 : 4),
        Row(children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: InkWell(
                onTap: () => _showPresetSheet(context, state),
                borderRadius: BorderRadius.circular(10),
                child: Padding(
                  // 热区 ≥44px 高。
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(state.current.group.label,
                            style: TextStyle(
                                fontSize: 12,
                                color: context.palette.muted)),
                        const SizedBox(height: 2),
                        Row(mainAxisSize: MainAxisSize.min, children: [
                          Text(state.current.name,
                              style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: context.palette.ink)),
                          const SizedBox(width: 4),
                          Icon(Icons.expand_more,
                              size: 16, color: context.palette.muted),
                        ]),
                      ]),
                ),
              ),
            ),
          ),
          // 自动/手动开关（行尾）：开 = 自动认弦；关 = 手动（锁定当前
          // 命中的弦，未检测则锁 6 弦，随后可点钮换弦）。标签随状态切字。
          Text(_lockedString == null ? '自动' : '手动',
              style:
                  TextStyle(fontSize: 12, color: context.palette.muted)),
          Switch(
            value: _lockedString == null,
            onChanged: _onLockChanged,
            // 样式继承主题 SwitchTheme（positive 绿轨 + 白 thumb），零本地覆盖。
          ),
        ]),
        SizedBox(height: tight ? 4 : 8),
        // 网格区（T3/T4/T5）：调弦名行下方到琴头上方——小方格网格底 +
        // 中央参考竖线（基准）+ 固定目标环/小尖 + 随偏差滑动的指示线。
        // 2026-11-13 用户诉求：环/pill 组**垂直居中**于网格——网格区吃满
        // 剩余视口变高后内容挤上部，下半空（MainAxisAlignment.center）。
        Stack(children: [
          Positioned.fill(
            child: CustomPaint(
                painter: TunerGridPainter(ink: context.palette.ink, flow: _gridFlow)),
          ),
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
            _gaugeArea(height: gaugeHeight),
            SizedBox(height: tight ? 2 : 8),
            _statusPill(),
            if (_lastError != null) ...[
              const SizedBox(height: 8),
              _micErrorPanel(context.palette),
            ],
          ]),
        ]),
        SizedBox(height: tight ? 6 : 12),
        if (_mode == _TunerMode.guitar)
          SizedBox(
            height: headHeight,
            child: ValueListenableBuilder<_HeadState>(
              valueListenable: _head,
              builder: (context, head, _) => ValueListenableBuilder<Set<int>>(
                valueListenable: _calibrated,
                builder: (context, calibrated, _) => GuitarHeadstock(
                  labels: labels,
                  hitIndex: head.hit,
                  lockedIndex: _lockedString,
                  hasPitch: head.hasPitch,
                  cents: head.cents,
                  calibrated: calibrated,
                  onTapString: (i) => _onStringTap(state, i),
                ),
              ),
            ),
          ),
        const SizedBox(height: 4),
      ]),
            ),
          ),
          // 调弦直达按钮行（2026-12-01）：钉在设备栏正上方，仅会话活跃时。
          if (jump.active)
            Positioned(
              left: 24,
              right: 24,
              bottom: devBarBottom + devBarHeight + 8,
              child: _jumpBar(context, state, jump),
            ),
          // 设备栏钉底层（2026-11-05 重构）：贴可视底部，诊断行跟随。
          Positioned(
            left: 24,
            right: 24,
            bottom: devBarBottom,
            child: KeyedSubtree(
                key: _devBarKey,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (micHint) _micHintBar(context.palette, stacked: micHintStacked),
              // 输入设备选择（长期保留）：默认设备是虚拟声卡时可一键切到真麦。
              Row(children: [
                Icon(Icons.mic_none, size: 16, color: context.palette.muted),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _selectedDeviceId,
                    // hint 占位（labelText 浮动样式与选中设备名重叠"文字
                    // 遮挡"；hint 不浮动绝不重叠）+ 放弃 isDense 给足行高。
                    decoration: InputDecoration(
                      hintText: '输入设备',
                      hintStyle: TextStyle(
                          fontSize: 14, color: context.palette.muted),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                    ),
                    style: DefaultTextStyle.of(context).style.copyWith(
                        fontSize: 14, color: context.palette.ink),
                    dropdownColor: context.palette.panel,
                    // 展开时强制刷新一次，保证点开看到的永远是最新列表。
                    onTap: () => unawaited(_refreshDevices()),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('系统默认设备')),
                      for (final d in _devices)
                        DropdownMenuItem(
                            value: d.id,
                            child: Text(d.label,
                                overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: (id) => unawaited(_onDeviceChanged(id)),
                  ),
                ),
              ]),
              // 诊断行（I2）：默认隐藏，个人中心「调试模式」开关打开才显示。
              if (diagnostics) ...[
                const SizedBox(height: 4),
                ValueListenableBuilder<int>(
                  valueListenable: _diagTick,
                  builder: (context, _, _) => Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                          'chunks:${MicPitchStream.I.chunkCount}  窗:${MicPitchStream.I.windowCount}  cs:${MicPitchStream.I.lastChunkSamples}  ws:${MicPitchStream.I.lastWindowSamples}  rms:${MicPitchStream.I.lastRms.toStringAsFixed(5)}  底噪:${MicPitchStream.I.noiseFloor.toStringAsFixed(5)}  门槛:${MicPitchStream.I.attackLevel.toStringAsFixed(5)}  dev:${MicPitchStream.I.currentDeviceName ?? '-'}  on:$_micOn',
                          style: TextStyle(
                              fontSize: 12,
                              color: context.palette.muted,
                              fontFeatures: const [FontFeature.tabularFigures()])),
                      Text(
                          'fmt:${MicPitchStream.I.currentFormatText}  采集:${_captureModeLabel(MicPitchStream.I.captureMode)}${MicPitchStream.I.sampleRate > 0 ? ' ${MicPitchStream.I.sampleRate}Hz' : ''}  静音窗:${MicPitchStream.I.zeroWindows}  hex:${MicPitchStream.I.lastChunkHex}',
                          style: TextStyle(
                              fontSize: 12,
                              color: context.palette.muted,
                              fontFeatures: const [FontFeature.tabularFigures()])),
                      if (_lastError != null)
                        Text('err: $_lastError',
                            style: TextStyle(
                                fontSize: 12,
                                color: context.palette.negative,
                                fontFeatures: const [FontFeature.tabularFigures()])),
                      if (MicPitchStream.I.callbackErr.isNotEmpty) ...[
                        Text('cberr: ${MicPitchStream.I.callbackErr}',
                            style: TextStyle(
                                fontSize: 12,
                                color: context.palette.negative,
                                fontFeatures: const [FontFeature.tabularFigures()])),
                        Text(MicPitchStream.I.callbackErrSt,
                            style: TextStyle(
                                fontSize: 10, color: context.palette.muted)),
                      ],
                    ],
                  ),
                ),
              ],
            ])),
          ),
        ]),
      );
    });
  }

  void _measureDevBar() {
    final box = _devBarKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !mounted) return;
    if (_devBarMeasured != box.size.height) {
      setState(() => _devBarMeasured = box.size.height);
    }
  }

  /// 仪表区：♭/♯ 两端；滑动目标环（不透明实底随 |音分| 渐变，内写音分数）
  /// + 环下小尖整体沿顶部虚拟轨道左右滑动（±50 音分映射全宽）——滑到与
  /// 固定中央基准轴（网格层）重合即调准（环变绿）。
  ///
  /// 位置取自 [_displayCents]（每帧阻尼动画推进）：动画帧只重建这一块，
  /// 不重建整页。
  Widget _gaugeArea({required double height}) {
    return SizedBox(
      // 高度由页面层按屏幕自适应传入（2026-11-05：连续缩放）。
      height: height,
      child: ValueListenableBuilder<double>(
        valueListenable: _displayCents,
        builder: (context, anim, _) => LayoutBuilder(
            builder: (context, constraints) {
          final w = constraints.maxWidth;
          const margin = 40.0; // ♭/♯ 字宽留白
          // 半程封顶 220：宽屏下 1 音分最多 4.4px，轻微波动不被视觉放大；
          // 窄屏仍按容器宽自适应铺满。
          final halfSpan = math.min(w / 2 - margin, 220.0);
          final x = w / 2 + (anim / 50) * halfSpan;
          // 内容带（♭♯ 20 + 环 44 + 尖 8 ≈ 76）在 gauge 高度里垂直居中
          // （2026-11-13 用户诉求：环在网格居中——旧 top 0/24/68 固定
          // 顶部，gauge 撑高后内容挤上部）。
          final contentTop = (height - 76) / 2;
          return Stack(fit: StackFit.expand, children: [
            Positioned(
                top: contentTop,
                left: 0,
                right: 0,
                child: Padding(
                  // ♭/♯ 分居两端（无连线：轨道为虚拟滑动范围）。
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('♭',
                            style: TextStyle(
                                fontSize: 20, color: context.palette.muted)),
                        Text('♯',
                            style: TextStyle(
                                fontSize: 20, color: context.palette.muted)),
                      ]),
                )),
            // 滑动目标环 + 环下小尖：与中央基准轴重合即准。
            Positioned(top: contentTop + 24, left: x - 22, child: _targetRing(anim)),
            Positioned(top: contentTop + 68, left: x - 6, child: _needleTip()),
          ]);
        }),
      ),
    );
  }

  /// 目标环（V1）：不透明实底随 |音分| 渐变——未检测 surface 白/暗板；
  /// ≤inTuneCents positive 绿；inTuneCents~25 绿→黄插值；>25 黄→红。数字
  /// 色按填充亮度自适应（亮底 ink / 暗底白）；描边 3.5px 主题 ink（暗板即
  /// 白描边）。
  ///
  /// 三种状态：检测中不透明；断音保持期间保留最后的颜色和数字、略微
  /// 变淡（不闪白、不回中）；空闲时底色 surface、数字为 `--`。确认到位
  /// 的那一刻轻弹一下。
  Widget _targetRing(double displayCents) {
    return ValueListenableBuilder<TunerSnapshot>(
      valueListenable: _snapshot,
      builder: (context, snap, _) {
        final abs = displayCents.abs();
        final p = context.palette;
        final Color fill;
        if (snap.phase == TunerPhase.idle) {
          fill = p.surface;
        } else if (abs <= TunerTracker.inTuneCents) {
          fill = p.positive;
        } else if (abs <= 25) {
          fill = Color.lerp(p.positive, const Color(0xFFE6B800),
                  (abs - TunerTracker.inTuneCents) / (25 - TunerTracker.inTuneCents))!;
        } else {
          fill = Color.lerp(const Color(0xFFE6B800), p.negative,
              ((abs - 25) / 25).clamp(0.0, 1.0))!;
        }
        // 亮底上的数字一律用固定的深墨色，不跟着暗色主题反白：暗色主题的
        // ink 是暖白色，底色插值到亮黄时会变成黄底白字，几乎看不清。
        // 门槛取 0.44 而不是 0.5：暗色主题下调准时的绿色亮度约 0.40（保持
        // 白字），偏 17 音分以后底色亮度就超过 0.44（按实测配色算，偏 20
        // 音分是 0.46），再往上的黄底都配深色字。
        final numColor =
            fill.computeLuminance() > 0.44 ? lightPalette.ink : Colors.white;
        return AnimatedOpacity(
          opacity: snap.phase == TunerPhase.hold ? 0.72 : 1.0,
          duration: const Duration(milliseconds: 150),
          child: ScaleTransition(
            scale: _popScale,
            child: Container(
              key: const Key('tuner-target-ring'),
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: fill,
                  border: Border.all(color: p.ink, width: 3.5)),
              alignment: Alignment.center,
              child: Text(snap.phase == TunerPhase.idle ? '--' : '${abs.round().clamp(0, 50)}',
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: numColor,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
          ),
        );
      },
    );
  }

  Widget _needleTip() => SizedBox(
      width: 12,
      height: 8,
      child: CustomPaint(painter: _TipPainter(ink: context.palette.ink)));

  /// 状态 pill（页面主答元素）：固定深色胶囊（浅深两主题下都是深底白字）
  /// ——未检测显示引导文案 2 秒后淡出，检测中显示当前音名 40px/600 白字 +
  /// 音分小字；确认到位后显示「已调准」。断音保持期间音名和音分原样保留
  /// （整体略微变淡）；回到空闲后带着上次的音名淡出。
  /// 只监听 [_snapshot] 和 [_showHint]，读数变化不重建整页。
  Widget _statusPill() {
    return Center(
      child: ValueListenableBuilder<bool>(
        valueListenable: _showHint,
        builder: (context, showHint, _) =>
            ValueListenableBuilder<TunerSnapshot>(
          valueListenable: _snapshot,
          builder: (context, snap, _) {
            final hasReading = snap.phase != TunerPhase.idle;
            final double opacity;
            if (snap.phase == TunerPhase.hold) {
              opacity = 0.78;
            } else {
              opacity = hasReading || showHint ? 1 : 0;
            }
            return AnimatedOpacity(
              opacity: opacity,
              duration: const Duration(milliseconds: 300),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                decoration: BoxDecoration(
                    color: const Color(0xE6141414),
                    borderRadius: BorderRadius.circular(32)),
                // 渲染分支（2026-11-13 防黑胶囊 + 2026-11-20 提示分支同病补
                // 修）：提示**保持文字内容渐隐**（此前 hint 超时切 shrink →
                // 300ms 渐隐期壳剩 padding 黑矩形一闪——用户实证）；声音断
                // 续（targetNote 短暂 null）用**上次音名**渲染——渐隐动画带
                // 着内容淡出，不闪空壳。
                child: Builder(builder: (context) {
                  if (hasReading) {
                    final note = snap.targetNote!;
                    final deviation = Text(
                        '${snap.deviationCents.abs()} 音分 ${snap.deviationCents > 0 ? '偏高' : snap.deviationCents < 0 ? '偏低' : ''}',
                        style: TextStyle(
                            fontSize: 12,
                            color: Colors.white70,
                            fontFeatures: const [FontFeature.tabularFigures()]));
                    return Row(mainAxisSize: MainAxisSize.min, children: [
                      _noteLabel(note),
                      const SizedBox(width: 10),
                      if (snap.inTuneConfirmed) ...[
                        Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: context.palette.positive)),
                        const SizedBox(width: 6),
                        Text('已调准',
                            key: const Key('tuner-in-tune'),
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w500,
                                color: Colors.white)),
                      ] else
                        deviation,
                    ]);
                  }
                  final last = _lastNote;
                  if (last == null) {
                    // 失败时提示文字不再显示，避免「弹拨琴弦」的误导。
                    if (_lastError != null) return const SizedBox.shrink();
                    // 提示文字恒渲染（可见性由外层 AnimatedOpacity 管：
                    // _showHint false → opacity 0，文字带着内容淡出，壳随
                    // 文字宽收缩；弹弦即刻消失路径同款）。
                    return Text('弹拨任意琴弦开始调音',
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w500,
                            color: Colors.white));
                  }
                  // 回到空闲：带上次的音名一起淡出。
                  return Row(mainAxisSize: MainAxisSize.min, children: [
                    _noteLabel(last),
                    const SizedBox(width: 10),
                    Text(
                        '${_lastCents.abs()} 音分 ${_lastCents > 0 ? '偏高' : _lastCents < 0 ? '偏低' : ''}',
                        style: TextStyle(
                            fontSize: 12,
                            color: Colors.white70,
                            fontFeatures: const [FontFeature.tabularFigures()])),
                  ]);
                }),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _noteLabel(Note note) => Text(note.label(flats: _preferFlats(note)),
      style: TextStyle(
          fontSize: 40,
          fontWeight: FontWeight.w600,
          color: Colors.white,
          fontFeatures: const [FontFeature.tabularFigures()]));

  /// 点弦块：播放参考音 + 锁定该弦；已锁定再点仅重复播音，解锁走「自动」按钮。
  /// 锁定弦变了，读数的依据也跟着变：清掉当前读数重新认。
  void _onStringTap(TuningState state, int i) {
    unawaited(_playReference(state, i));
    if (_lockedString != i) setState(() => _lockedString = i);
    _resetTracking();
  }

  /// 自动 / 手动开关：开 = 自动认弦；关 = 手动，锁定当前认定的弦，没有
  /// 则锁 6 弦（低音弦），随后可点弦块换弦。
  void _onLockChanged(bool auto) {
    setState(() => _lockedString =
        auto ? null : math.max(0, _snapshot.value.targetStringIndex));
    _resetTracking();
  }

  /// 播放第 i 弦参考音：走共享试听（真实钢弦采样，A4 跟随用户设置），
  /// 连点以最后一次为准，旧加载任务晚到自动丢弃。首音真实采样播出后
  /// 顺手预热其余空弦，后续点弦直接命中缓存。
  Future<void> _playReference(TuningState state, int i) async {
    final real = await _audition.playNote(
        source: _auditionSource,
        stringNumber: 6 - i,
        midi: state.current.strings[i].midi,
        a4: state.a4);
    if (real) unawaited(_audition.warmUp(state.current.strings, state.a4));
  }

  bool _preferFlats(Note n) =>
      ['A#', 'C#', 'D#', 'F#', 'G#'].contains(n.name.substring(0, n.name.length - 1));

  void _showA4Dialog(BuildContext context, TuningState state) {
    double v = state.a4;
    showDialog(context: context, builder: (_) => AlertDialog(
      title: const Text('A4 参考音高'),
      content: StatefulBuilder(builder: (context, setD) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${v.toStringAsFixed(1)} Hz'),
          Slider(value: v, min: 430, max: 450, divisions: 40,
              label: v.toStringAsFixed(1),
              onChanged: (x) => setD(() => v = x)),
        ],
      )),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () { state.setA4(v); Navigator.pop(context); },
            child: const Text('确定')),
      ],
    ));
  }

  /// 调弦直达按钮行：右对齐「返回曲谱」，其左「保存调弦」。
  /// 保存钮仅当暂存还在（保存流程走完后消失——用户定稿）。
  Widget _jumpBar(BuildContext context, TuningState state, TuningJump jump) {
    final p = context.palette;
    final hasStaging = state.staging != null;
    return Row(mainAxisAlignment: MainAxisAlignment.end, children: [
      if (hasStaging)
        OutlinedButton.icon(
          onPressed: () => _saveStaging(context, state),
          icon: const Icon(Icons.bookmark_add_outlined, size: 18),
          label: const Text('保存调弦'),
          style: OutlinedButton.styleFrom(
            foregroundColor: p.ink,
            side: BorderSide(color: p.controlBorder),
            minimumSize: const Size(0, 40),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
          ),
        ),
      if (hasStaging) const SizedBox(width: 10),
      FilledButton.icon(
        onPressed: () => _returnToScore(context, state, jump),
        icon: const Icon(Icons.queue_music_outlined, size: 18),
        label: const Text('返回曲谱'),
        style: FilledButton.styleFrom(
          backgroundColor: p.primary,
          foregroundColor: p.ground,
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    ]);
  }

  /// 「保存调弦」：编辑器（名称预填曲名、音高锁定）→ 确定后暂存改名转正。
  /// 取消/关闭编辑器 = 没保存，暂存保持原样（仍可再点保存或返回）。
  ///
  /// 编辑器确认时若撞上已有同音高调弦 → **智能复用**（不新建、切到已有
  /// 的、暂存清掉）：此时返回条目 id ≠ 暂存 id，弹提示告知用户发生了
  /// 什么——这是全流程唯一"看起来保存成功、实际没新建"的静默分支
  /// （复核建议：提示加在调用方层，文案避开"保存"字样——本次没有新
  /// 条目入库）。
  Future<void> _saveStaging(BuildContext context, TuningState state) async {
    final s = state.staging;
    if (s == null) return;
    final title = s.name.substring(
        0, s.name.length - TuningState.stagingSuffix.length);
    final saved = await showPresetEditor(context, state,
        editing: s, lockNotes: true, initialName: title);
    if (saved == null || saved.id == s.id) return; // 正常转正或取消
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(tipBar(
        Text('已有同音高的调弦，已为你切换：「${saved.name}」'),
        behavior: SnackBarBehavior.floating));
  }

  /// 「返回曲谱」：删未保存的暂存（先清后结束会话：清理失败时保留会话
  /// 与「返回曲谱」入口，可重试），再重新打开该曲谱详情页。
  /// 详情页重建时按当前调弦刷新左上角（watch TuningState）。
  /// 清理**先于**导航完成：详情页加载会读调弦状态，不让两者赛跑。
  ///
  /// 路由栈还原为 [主界面, 曲谱库, 详情页]（与用户原来进入的路径一致）
  /// ——只 push 详情页的话，用户在曲谱里按返回会直接回主界面、跳过曲谱库。
  /// 「返回曲谱」进行中：防连点导致重复清理 / 重复导航。
  bool _returning = false;

  Future<void> _returnToScore(
      BuildContext context, TuningState state, TuningJump jump) async {
    final id = jump.scoreId;
    if (id == null || _returning) return;
    _returning = true;
    try {
      await state.clearStaging();
    } catch (_) {
      _returning = false;
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(tipBar(
            const Text('返回曲谱失败，请重试'),
            behavior: SnackBarBehavior.floating));
      }
      return; // 会话保留：还能再次点「返回曲谱」
    }
    jump.end();
    if (!context.mounted) {
      _returning = false;
      return;
    }
    final nav = Navigator.of(context, rootNavigator: true);
    nav.push(MaterialPageRoute(builder: (_) => const ScoresPage()));
    // 连续两次 push 需隔一帧（Navigator 不允许在同一帧内对未就绪的路由
    // 再 push）；曲谱库的入场动画被详情页立即盖住，视觉上直达曲谱。
    await WidgetsBinding.instance.endOfFrame;
    _returning = false;
    if (!context.mounted) return;
    nav.push(MaterialPageRoute(builder: (_) => ScoreDetailPage(scoreId: id)));
  }

  /// 预设面板「新建」后的联动（用户定稿）：用户新建的调弦与暂存**音高
  /// 一致** = 用户自行保存了它 → 切到新建的、删暂存（同一事务），底部
  /// 提示。保存钮随暂存消失而消失（_jumpBar 按 staging 判定）。
  Future<void> _afterCreate(
      BuildContext context, TuningState state, TuningPreset created) async {
    final s = state.staging;
    if (s == null) return;
    if (!presetMatchesMidis(created.strings, [for (final n in s.strings) n.midi])) {
      return;
    }
    try {
      await state.reuseStaging(s, created);
    } catch (_) {
      // 事务回滚：暂存还在、当前预设没变。新建的预设已在列表里，用户
      // 再选它一次即可重试（见 _selectPreset）。
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(tipBar(
            Text('切换失败，请在调弦列表中选择「${created.name}」重试'),
            behavior: SnackBarBehavior.floating));
      }
      return;
    }
    if (!context.mounted) return;
    // 文案（2026-12-01 用户定稿）：说清"它取代了暂存、就是保存的调弦"
    // ——旧文案"已保存为你新建的"没说清这层。保存钮随暂存清掉而消失，
    // 用户不需要再点保存。
    ScaffoldMessenger.of(context).showSnackBar(tipBar(
        Text(
            '与你暂存的调弦相同，已用「${created.name}」作为保存的调弦'),
        behavior: SnackBarBehavior.floating));
  }

  /// 从预设面板选中 [t]（面板已关）：与当前暂存同音高时按「复用」的同一
  /// 事务切换并清理（也是 _afterCreate 失败后的重试路径），否则普通切换。
  Future<void> _selectPreset(TuningState state, TuningPreset t) async {
    final s = state.staging;
    // 选中的是暂存自己 → 只切换当前预设，不能走复用（复用会把"暂存"删掉
    // 还把它设成当前，留下悬空引用）。
    if (s != null &&
        t.id != s.id &&
        presetMatchesMidis(t.strings, [for (final n in s.strings) n.midi])) {
      try {
        await state.reuseStaging(s, t);
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(tipBar(
              const Text('切换失败，请重试'),
              behavior: SnackBarBehavior.floating));
        }
      }
      return;
    }
    try {
      await state.select(t);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(tipBar(
            const Text('切换失败，请重试'),
            behavior: SnackBarBehavior.floating));
      }
    }
  }

  static bool _listEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 预设选择浮层：尺寸随窗口取（宽 320~420、高 420~640），超出内部滚动。
  /// 删除确认走公共 confirmDeletePreset（三处入口统一）。
  void _showPresetSheet(BuildContext context, TuningState state) {
    final mq = MediaQuery.of(context);
    showDialog(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
          width: (mq.size.width * 0.9).clamp(320.0, 420.0),
          height: (mq.size.height * 0.72).clamp(420.0, 640.0),
          child: PresetSheet(
            state: state,
            onSelect: (t) {
              unawaited(_selectPreset(state, t));
              Navigator.pop(dialogContext);
            },
            // 新建成功后做"自建同调弦 = 用户自行保存"联动（_afterCreate）。
            onCreate: () async {
              final created = await showPresetEditor(dialogContext, state);
              if (created != null && mounted) {
                await _afterCreate(this.context, state, created);
              }
            },
            onDuplicate: (t) async {
              final created =
                  await showPresetEditor(dialogContext, state, base: t);
              if (created != null && mounted) {
                await _afterCreate(this.context, state, created);
              }
            },
            // 编辑后同样联动（复核补充）：把已有预设改成与暂存同音高，
            // 语义上也是"用户保存了这个调弦"。被编辑的若就是暂存本身
            // （转正），_afterCreate 里 staging 已为 null、直接返回，不误删。
            onEdit: (t) async {
              final saved =
                  await showPresetEditor(dialogContext, state, editing: t);
              if (saved != null && mounted) {
                await _afterCreate(this.context, state, saved);
              }
            },
            onDelete: (t) => confirmDeletePreset(dialogContext, state, t),
          ),
        ),
      ),
    );
  }
}

/// 网格线与移动指示线的统一线宽（A1：两者粗细完全一致）。
const _gridStroke = 1.0;

/// 网格背景（T3）：~24px 小方格，以水平中央为轴线条不透明度从中央向
/// 两侧线性衰减至 0（主流调音器软件深底白网格的浅/暗主题等价物——ink 基线
/// 低透明度）。设计纠正轮：全高中央竖轴恢复且固定（1.5px ink@18%，比
/// 网格清晰的"正中央"基准轴，滑动目标环与之重合即调准）。
///
/// [flow] 非空时横线随它向下流动（0→1 走一格，到头回到起点；横线每
/// [spacing] 一条、样子相同，所以接缝处看不出跳动），竖线和中央基准线
/// 不动——背景在动，目标圆看起来在向前行进。
///
/// 类名公开是为了让测试能读到流动进度（同 FretboardPainter 的做法）。
class TunerGridPainter extends CustomPainter {
  TunerGridPainter({required this.ink, this.flow}) : super(repaint: flow);

  final Color ink;
  final Animation<double>? flow;

  @override
  void paint(Canvas canvas, Size size) {
    const spacing = 24.0;
    const centerAlpha = 0.10; // 网格基线：中心 10%，向两侧线性衰减
    final paint = Paint()..strokeWidth = _gridStroke;
    double alphaAt(double x) =>
        centerAlpha * (1 - ((x - size.width / 2).abs() / (size.width / 2)))
            .clamp(0.0, 1.0);

    // 竖线：以水平中央为一条网格线向两侧展开。
    final half = size.width / 2;
    final kMax = (half / spacing).ceil();
    for (var k = -kMax; k <= kMax; k++) {
      final x = half + k * spacing;
      if (x <= 0 || x >= size.width) continue;
      final a = alphaAt(x);
      if (a <= 0.004) continue;
      paint.color = ink.withValues(alpha: a);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    // 横线按 24px 分段，各段取其水平中心的透明度（相位从左缘起算）。
    // 不流动时第一条在 spacing 处；流动时从上边缘进来，一路流到下边缘。
    final first = flow == null ? spacing : spacing * flow!.value;
    for (var y = first; y < size.height; y += spacing) {
      for (var x = 0.0; x < size.width; x += spacing) {
        final a = alphaAt(x + spacing / 2);
        if (a <= 0.004) continue;
        paint.color = ink.withValues(alpha: a);
        canvas.drawLine(
            Offset(x, y),
            Offset(math.min(x + spacing, size.width), y),
            paint);
      }
    }

    // 固定中央基准轴（1.5px，比网格清晰、比滑动环浅）。
    canvas.drawLine(
        Offset(half, 0),
        Offset(half, size.height),
        Paint()
          ..strokeWidth = 1.5
          ..color = ink.withValues(alpha: 0.18));
  }

  @override
  bool shouldRepaint(TunerGridPainter oldDelegate) => oldDelegate.ink != ink;
}

/// 固定目标环下方的小尖（朝下小三角，主流调音器软件的定位针样式）。
class _TipPainter extends CustomPainter {
  _TipPainter({required this.ink});

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(_TipPainter oldDelegate) => oldDelegate.ink != ink;
}
