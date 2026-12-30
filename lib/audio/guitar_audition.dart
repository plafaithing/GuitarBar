import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_soloud/flutter_soloud.dart' show AudioSource, SoundHandle;

import '../core/music/note.dart';
import 'sample_bank.dart';
import 'sample_tuning.dart';
import 'sound_engine.dart';
import 'synth.dart';

/// 试听调用方标识：每个页面 / 弹窗用自己的 id，播放句柄按来源各自管理。
typedef AuditionSource = String;

/// 音阶等顺序试听里的一个音。
typedef AuditionNote = ({int? stringNumber, int midi});

/// 已装载的音源（真实实现里 [raw] 是 soloud 的 AudioSource，测试替身用
/// 自己的标记对象）。
class AuditionSample {
  const AuditionSample(this.raw);
  final Object raw;
}

/// 一个发声句柄：真实实现里是 soloud 的 SoundHandle（int 句柄号），测试
/// 替身用自己的编号。
class AuditionVoice {
  const AuditionVoice(this.id);
  final int id;
}

/// 试听用到的引擎能力（[SoundEngine] 的窄接口）。
abstract class AuditionPlayer {
  /// 起播前确保引擎与输出设备可用；不可用时抛出。
  Future<void> prepare();

  /// 解码 ogg 字节为音源。
  Future<AuditionSample> loadOgg(String key, Uint8List bytes);

  /// 16-bit PCM → 音源。
  Future<AuditionSample> loadPcm(Int16List pcm);

  /// 立即发声；[scale] = 相对速度（移调）。
  AuditionVoice play(AuditionSample source, {double scale = 1, double volume = 1});

  /// [delay] 之后发声；返回的句柄在起播前可用 [stop] 撤销。
  AuditionVoice playAfter(AuditionSample source,
      {required Duration delay, double scale = 1, double volume = 1});

  /// 引擎时钟（顺序试听的节拍基准）。
  Duration now();

  /// 持有 / 释放输出设备：页面在前台时保持设备运行，点按不必每次重新
  /// 拉起（见 SoundEngine 的 holdAudioDevice）。
  void holdDevice();

  void releaseDevice();

  Future<void> stop(AuditionVoice voice);

  void setVolume(AuditionVoice voice, double volume);

  /// 句柄是否还在发声（自然播完即失效）。
  bool isAlive(AuditionVoice voice);

  Future<void> disposeSource(AuditionSample source);
}

/// 真实引擎适配。
class SoundEngineAuditionPlayer implements AuditionPlayer {
  const SoundEngineAuditionPlayer();

  @override
  Future<void> prepare() => SoundEngine.I.startDevice();

  @override
  Future<AuditionSample> loadOgg(String key, Uint8List bytes) async =>
      AuditionSample(await SoundEngine.I.loadOgg(key, bytes));

  @override
  Future<AuditionSample> loadPcm(Int16List pcm) async =>
      AuditionSample(await SoundEngine.I.loadPcm(pcm));

  @override
  AuditionVoice play(AuditionSample source, {double scale = 1, double volume = 1}) =>
      AuditionVoice(SoundEngine.I
          .playScaled(source.raw as AudioSource, scale: scale, volume: volume)
          .id);

  @override
  AuditionVoice playAfter(AuditionSample source,
          {required Duration delay, double scale = 1, double volume = 1}) =>
      AuditionVoice(SoundEngine.I
          .scheduleAt(source.raw as AudioSource,
              atTime: SoundEngine.I.engineNow() + delay,
              scale: scale,
              volume: volume)
          .id);

  @override
  Duration now() => SoundEngine.I.engineNow();

  @override
  void holdDevice() => holdAudioDevice(this);

  @override
  void releaseDevice() => releaseAudioDevice(this);

  @override
  Future<void> stop(AuditionVoice voice) =>
      voice.id < 0 ? Future.value() : SoundEngine.I.stop(SoundHandle(voice.id));

  @override
  void setVolume(AuditionVoice voice, double volume) {
    if (voice.id >= 0) SoundEngine.I.setVoiceVolume(SoundHandle(voice.id), volume);
  }

  @override
  bool isAlive(AuditionVoice voice) =>
      voice.id >= 0 && SoundEngine.I.getIsValidVoiceHandle(SoundHandle(voice.id));

  @override
  Future<void> disposeSource(AuditionSample source) =>
      SoundEngine.I.disposeSource(source.raw as AudioSource);
}

class _SourceState {
  /// 最近一次请求的序号：晚到的旧请求据此丢弃。
  int seq = 0;

  /// 有请求还在加载音源。
  bool pending = false;

  /// 本来源当前的发声句柄。
  final List<AuditionVoice> voices = [];

  /// 合成兜底的临时音源：记下所属请求与原定的释放计时器。
  final List<({AuditionSample sample, Timer timer, int token})> temps = [];
}

/// 共享试听：调音器、自定义调弦、和弦库、指板都用它发声。
///
/// 优先播放曲谱所用的真实钢弦采样（[SteelSampleBank] 选样），按用户设置
/// 的 A4 换算移调；采样缺失、解码失败或移调超限时，本次请求整体降级到
/// 合成拨弦（[pluck] / [voicingPcm]），不混用两套音源。
///
/// 连点以最后一次操作为准：上一个音短暂淡出后停掉，旧请求晚到时丢弃；
/// [stop] 撤销该来源的待播请求并停止余音。
class GuitarAudition extends ChangeNotifier {
  GuitarAudition({
    AuditionPlayer? player,
    Future<Uint8List> Function(String assetPath)? assetLoader,
  })  : _player = player ?? const SoundEngineAuditionPlayer(),
        _assetLoader = assetLoader ?? _loadAsset;

  /// 全应用共享实例（采样缓存与加载任务共用）。
  static final GuitarAudition I = GuitarAudition();

  /// 允许的移调倍率范围。采样覆盖 MIDI 40–76，目标 28–88 时实际落在
  /// 0.5–2.0；超出两端的请求改选更接近的采样，仍超限则降级合成，
  /// 避免引擎限幅后静默播错八度。
  static const minSpeed = 0.25;
  static const maxSpeed = 4.0;

  /// 上一个音淡出到停止的间隔。
  static const _fadeOut = Duration(milliseconds: 40);

  /// 同类失败提示的最小间隔（避免连点时反复弹提示）。
  static const _errorNoticeGap = Duration(seconds: 8);

  final AuditionPlayer _player;
  final Future<Uint8List> Function(String assetPath) _assetLoader;

  final Map<String, AuditionSample> _sources = {};
  final Map<String, Future<AuditionSample?>> _loading = {};
  final Map<AuditionSource, _SourceState> _states = {};
  Timer? _liveness;

  /// 最近一次失败的原因（供页面显示）。
  String? lastError;

  /// 失败回调（引擎不可用等需要告知用户的情况）；同类失败按
  /// [_errorNoticeGap] 限频。
  void Function(String message)? onError;
  DateTime? _lastErrorAt;

  /// 是否有来源正在发声或还在加载音源（调音器据此暂停校准计时）。
  bool get isSounding =>
      _states.values.any((s) => s.pending || s.voices.isNotEmpty);

  /// 已发起的试听请求数（每个新请求加一）。页面用它区分"余音一直没停"
  /// 和"又有新的点按"，给兜底超时计时。
  int get starts => _starts;
  int _starts = 0;

  /// [source] 是否正在发声或还在加载音源。
  bool isSoundingFor(AuditionSource source) {
    final s = _states[source];
    return s != null && (s.pending || s.voices.isNotEmpty);
  }

  static Future<Uint8List> _loadAsset(String path) async {
    final data = await rootBundle.load(path);
    return data.buffer.asUint8List();
  }

  /// 单音试听。[stringNumber] 6 = 最粗弦、1 = 最细弦；不传时在全部普通
  /// 拨弦采样里取移调最近的。[midi] 是实际发声音高。返回是否用了真实
  /// 采样（false = 降级到合成拨弦）。
  Future<bool> playNote({
    required AuditionSource source,
    int? stringNumber,
    required int midi,
    required double a4,
    bool downstroke = false,
    double volume = 1,
  }) =>
      _run(source, (st, token) async {
        final pick = _pick(
            stringNumber: stringNumber,
            midi: midi,
            a4: a4,
            downstroke: downstroke);
        final real = pick == null ? null : await _source(pick.file);
        if (_stale(st, token)) {
          _finish(st, token);
          return false;
        }
        final AuditionSample sample;
        final double scale;
        if (pick != null && real != null) {
          sample = real;
          scale = pick.speed;
        } else {
          sample = await _player.loadPcm(pluck(Note(midi).frequency(a4)));
          scale = 1;
          if (_stale(st, token)) {
            unawaited(_player.disposeSource(sample).catchError((Object _) {}));
            _finish(st, token);
            return false;
          }
          _holdTemp(st, token, sample);
        }
        st.voices.add(_player.play(sample, scale: scale, volume: volume));
        _finish(st, token);
        return real != null;
      });

  /// 和弦试听：保留 [PlayMode] 的齐奏 / 琶音 / 下扫 / 上扫与原有弦序、
  /// 间隔；[frets] 下标 0 = 第 6 弦，null = 闷弦不发声。返回是否用了真实
  /// 采样（任一弦的采样不可用时整组降级合成）。
  Future<bool> playVoicing({
    required AuditionSource source,
    required List<Note> tuning,
    required List<int?> frets,
    required PlayMode mode,
    required double a4,
    double volume = 0.7,
  }) =>
      _run(source, (st, token) async {
        // 先把本次要用的音源全部备好，再决定走真实采样还是整组降级。
        final sounding = <int>[for (var i = 0; i < 6; i++) if (frets[i] != null) i];
        final parts = <({AuditionSample sample, double scale, Duration delay})>[];
        var allReal = true;
        for (var k = 0; k < sounding.length; k++) {
          final i = sounding[k];
          final pick = _pick(
              stringNumber: 6 - i,
              midi: tuning[i].midi + frets[i]!,
              a4: a4,
              downstroke: mode == PlayMode.strumDown);
          if (pick == null) {
            allReal = false;
            break;
          }
          final sample = await _source(pick.file);
          if (sample == null) {
            allReal = false;
            break;
          }
          parts.add((
            sample: sample,
            scale: pick.speed,
            delay: _stagger(mode, k, sounding.length),
          ));
        }
        if (_stale(st, token)) {
          _finish(st, token);
          return false;
        }
        if (allReal) {
          for (final p in parts) {
            st.voices.add(p.delay == Duration.zero
                ? _player.play(p.sample, scale: p.scale, volume: volume)
                : _player.playAfter(p.sample,
                    delay: p.delay, scale: p.scale, volume: volume));
          }
          _finish(st, token);
          return true;
        }
        final pcm = await _player.loadPcm(voicingPcm(tuning, frets, mode, a4: a4));
        if (_stale(st, token)) {
          unawaited(_player.disposeSource(pcm).catchError((Object _) {}));
          _finish(st, token);
          return false;
        }
        st.voices.add(_player.play(pcm));
        // 合成结果总长 1.2 秒 + 最后一弦的延迟：按它释放，别切掉尾音。
        _holdTemp(st, token, pcm,
            extra: sounding.isEmpty
                ? Duration.zero
                : _stagger(mode, sounding.length - 1, sounding.length));
        _finish(st, token);
        return false;
      });

  /// 按顺序播放一组单音（音阶）：[interval] 是相邻两音的间隔；[stop] 会
  /// 清掉尚未起播的音符。边装边排——第一个音装好就播，其余按节拍调度，
  /// 到点还没装好的音装好即播（顺延）；不再等整段装完才出声（冷采样时
  /// 那段等待就是"点了没反应"）。中途某音采样不可用时，该音与其后的音
  /// 降级合成（已播出的不回头改）。返回是否全部用了真实采样。
  Future<bool> playSequence({
    required AuditionSource source,
    required List<AuditionNote> notes,
    required Duration interval,
    required double a4,
    double volume = 1,
  }) =>
      _run(source, (st, token) async {
        var allReal = true;
        Duration? t0;
        for (var k = 0; k < notes.length; k++) {
          final n = notes[k];
          final pick = allReal
              ? _pick(stringNumber: n.stringNumber, midi: n.midi, a4: a4)
              : null;
          var sample = pick == null ? null : await _source(pick.file);
          var scale = pick == null ? 1.0 : pick.speed;
          var temp = false;
          if (sample == null) {
            allReal = false;
            scale = 1.0;
            sample = await _player.loadPcm(pluck(Note(n.midi).frequency(a4)));
            temp = true;
          }
          final remain =
              k == 0 ? Duration.zero : t0! + interval * k - _player.now();
          if (_stale(st, token)) {
            if (temp) {
              unawaited(_player.disposeSource(sample).catchError((Object _) {}));
            }
            _finish(st, token);
            return false;
          }
          // 合成音源按自己的起播时刻释放（释放音源会停掉它未起播的声部）。
          if (temp) {
            _holdTemp(st, token, sample,
                extra: remain.isNegative ? Duration.zero : remain);
          }
          if (k == 0) {
            st.voices.add(_player.play(sample, scale: scale, volume: volume));
            t0 = _player.now();
          } else {
            st.voices.add(remain > Duration.zero
                ? _player.playAfter(sample,
                    delay: remain, scale: scale, volume: volume)
                : _player.play(sample, scale: scale, volume: volume));
          }
        }
        _finish(st, token);
        return allReal;
      });

  /// 撤销 [source] 的待播请求并停止余音。
  void stop(AuditionSource source) {
    final st = _states[source];
    if (st == null) return;
    st.seq++;
    st.pending = false;
    _silence(st);
    _releaseTemps(st);
    _notify();
  }

  /// 停掉全部来源的待播请求与余音。页面常驻保活（切页签不会 dispose），
  /// 离页停声只能显式调：切页签、退后台时由 RootPage 调用。
  void stopAll() {
    for (final st in _states.values) {
      st.seq++;
      st.pending = false;
      _silence(st);
      _releaseTemps(st);
    }
    _notify();
  }

  /// 页面进入前台时持有输出设备、离开时释放（见 SoundEngine 的
  /// holdAudioDevice）。
  void holdDevice() => _player.holdDevice();

  void releaseDevice() => _player.releaseDevice();

  /// 预热 [tuning] 六根空弦的采样（之后点按直接命中缓存）。
  Future<void> warmUp(List<Note> tuning, double a4) async {
    for (var i = 0; i < tuning.length; i++) {
      final pick = _pick(stringNumber: 6 - i, midi: tuning[i].midi, a4: a4);
      if (pick != null) await _source(pick.file);
    }
  }

  /// 释放全部缓存音源（关机清理用）。
  Future<void> disposeAll() async {
    for (final s in _states.values) {
      s.seq++;
      s.pending = false;
      _silence(s);
    }
    _liveness?.cancel();
    _liveness = null;
    final all = List.of(_sources.values);
    _sources.clear();
    for (final s in all) {
      unawaited(_player.disposeSource(s).catchError((Object _) {}));
    }
    _notify();
  }

  // ---- 内部 ----

  _SourceState _state(AuditionSource source) =>
      _states.putIfAbsent(source, _SourceState.new);

  /// 新请求开始：序号加一、进入加载态、淡出上一个音；上一个请求留下的
  /// 合成音源随之释放。
  int _begin(_SourceState st) {
    final previous = st.seq;
    st.seq++;
    st.pending = true;
    _starts++;
    _silence(st);
    _releaseTemps(st, token: previous);
    _notify();
    return st.seq;
  }

  bool _stale(_SourceState st, int token) => st.seq != token;

  /// 一次试听请求的公共外壳：登记新请求、确保引擎可用；播放途中出错
  /// （引擎中途失效等）时不让异常抛给界面回调，也不留下挂起状态。
  Future<bool> _run(
    AuditionSource source,
    Future<bool> Function(_SourceState st, int token) body,
  ) async {
    final st = _state(source);
    final token = _begin(st);
    try {
      if (!await _prepare(st, token)) return false;
      return await body(st, token);
    } catch (e) {
      _fail('播放失败，请重试', e);
      _releaseTemps(st, token: token, after: Duration.zero);
      if (!_stale(st, token)) {
        st.pending = false;
        _notify();
      }
      return false;
    }
  }

  /// 起播前确保引擎与设备可用；失败时记录原因、限频提示。
  Future<bool> _prepare(_SourceState st, int token) async {
    try {
      await _player.prepare();
      return true;
    } catch (e) {
      _fail('音频输出设备启动失败，请检查音频设备后重试', e);
      if (!_stale(st, token)) st.pending = false;
      _notify();
      return false;
    }
  }

  /// 请求结束：清加载态（被更新的请求顶掉时不动状态）。
  void _finish(_SourceState st, int token) {
    if (!_stale(st, token)) {
      st.pending = false;
      _notify();
    }
  }

  /// 淡出并停掉本来源当前的句柄（含尚未起播的调度音）。
  void _silence(_SourceState st) {
    if (st.voices.isEmpty) return;
    final old = List.of(st.voices);
    st.voices.clear();
    for (final v in old) {
      _player.setVolume(v, 0);
    }
    Timer(_fadeOut, () {
      for (final v in old) {
        unawaited(_player.stop(v).catchError((Object _) {}));
      }
    });
  }

  void _notify() {
    if (isSounding) {
      _liveness ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
        for (final st in _states.values) {
          st.voices.removeWhere((v) => !_player.isAlive(v));
        }
        if (!isSounding) {
          _liveness?.cancel();
          _liveness = null;
        }
        notifyListeners();
      });
    } else {
      _liveness?.cancel();
      _liveness = null;
    }
    notifyListeners();
  }

  void _fail(String message, Object error) {
    lastError = '$message（$error）';
    debugPrint('[audition] $message: $error');
    final now = DateTime.now();
    if (_lastErrorAt != null &&
        now.difference(_lastErrorAt!) < _errorNoticeGap) {
      return;
    }
    _lastErrorAt = now;
    onError?.call(message);
  }

  /// 合成兜底的临时音源：登记到本来源，播放完（拨弦约 1.2 秒 + [extra]，
  /// extra 是它起播前的延迟——释放音源会停掉它尚未起播的声部）后释放；
  /// 停止、被新请求顶掉或出错时提前释放。
  void _holdTemp(_SourceState st, int token, AuditionSample sample,
      {Duration extra = Duration.zero}) {
    late final Timer timer;
    timer = Timer(const Duration(milliseconds: 1500) + extra, () {
      st.temps.removeWhere((t) => t.timer == timer);
      unawaited(_player.disposeSource(sample).catchError((Object _) {}));
    });
    st.temps.add((sample: sample, timer: timer, token: token));
  }

  /// 提前释放合成音源。[token] 非空时只释放该次请求的（被新请求顶掉的旧
  /// 请求）；为空时全部（stop）。默认稍等淡出完成再释放。
  void _releaseTemps(_SourceState st,
      {int? token, Duration after = const Duration(milliseconds: 100)}) {
    final old = [
      for (final t in st.temps)
        if (token == null || t.token == token) t
    ];
    if (old.isEmpty) return;
    st.temps.removeWhere((t) => token == null || t.token == token);
    for (final t in old) {
      t.timer.cancel();
    }
    Timer(after, () {
      for (final t in old) {
        unawaited(_player.disposeSource(t.sample).catchError((Object _) {}));
      }
    });
  }

  /// 采样音源：缓存优先；同一文件的并发加载合并成一个任务；失败不记
  /// 负缓存（下次请求重试）。
  Future<AuditionSample?> _source(String file) {
    final hit = _sources[file];
    if (hit != null) return Future.value(hit);
    final inflight = _loading[file];
    if (inflight != null) return inflight;
    final future = _assetLoader('assets/sounds/steel/$file')
        .then((bytes) {
      return _player.loadOgg(file, bytes);
    })
        .then<AuditionSample?>((sample) {
      _sources[file] = sample;
      return sample;
    }).catchError((Object e) {
      debugPrint('[audition] 采样装载失败 $file: $e');
      return null;
    }).whenComplete(() {
      _loading.remove(file);
    });
    _loading[file] = future;
    return future;
  }

  /// 和弦各弦的发声间隔：齐奏同时；琶音 0.22 秒；扫弦 0.025 秒，上扫
  /// 时弦序反过来（与 voicingPcm 同口径）。
  static Duration _stagger(PlayMode mode, int order, int count) =>
      switch (mode) {
        PlayMode.pluckAll => Duration.zero,
        PlayMode.arpeggio => Duration(milliseconds: 220 * order),
        PlayMode.strumDown => Duration(milliseconds: 25 * order),
        PlayMode.strumUp => Duration(milliseconds: 25 * (count - 1 - order)),
      };

  /// 选样：优先本弦普通拨弦；倍率超限时改用移调最近的普通拨弦采样
  /// （可跨弦）；仍超限返回 null，调用方降级合成。
  ({String file, double speed})? _pick({
    int? stringNumber,
    required int midi,
    required double a4,
    bool downstroke = false,
  }) {
    final a4Scale = a4 / 440.0;
    // 最终倍率 = 选样移调 × A4 换算 × 采样实测音准校正（见 sample_tuning.dart）。
    double finalSpeed(({String file, double speed}) r) =>
        r.speed * a4Scale * sampleSpeedCorrection(r.file);
    bool inRange(({String file, double speed}) r) {
      final s = finalSpeed(r);
      return s >= minSpeed && s <= maxSpeed;
    }

    ({String file, double speed})? best;
    if (stringNumber != null) {
      final own = SteelSampleBank.resolve(
          string: stringNumber,
          fret: 0,
          soundingMidi: midi,
          downstroke: downstroke);
      if (own != null && inRange(own)) best = own;
    }
    if (best == null) {
      // 跨弦找移调最小的普通拨弦采样；距离并列取更低的那个（半音下移
      // 听感优于上移，与 SteelSampleBank.resolve 同口径）。
      var bestDist = double.infinity;
      for (var s = 1; s <= 6; s++) {
        final r = SteelSampleBank.resolve(
            string: s, fret: 0, soundingMidi: midi, downstroke: downstroke);
        if (r == null || !inRange(r)) continue;
        final dist = (12 * math.log(r.speed) / math.ln2).abs();
        if (dist < bestDist ||
            (dist == bestDist && r.speed < 1 && best!.speed > 1)) {
          bestDist = dist;
          best = r;
        }
      }
    }
    // 倍率 = 选样移调 × A4 换算 × 采样实测音准校正（见 sample_tuning.dart）。
    return best == null ? null : (file: best.file, speed: finalSpeed(best));
  }
}
