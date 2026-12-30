// 共享试听（GuitarAudition）的自动化：测试替身记录音源文件、弦号、目标
// MIDI、倍率、发声顺序、停止事件和降级次数（GuitarBar-Guitar-Audio.md
// "建议先用测试替身…"）。真实采样与引擎由 Windows / iPad 实听验证。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_tuning.dart';
import 'package:guitarbar/core/music/note.dart';
import 'package:guitarbar/core/music/tuning_edit.dart' show standardTuningMidis;
import 'package:guitarbar/audio/synth.dart' show PlayMode;

class _FakePlayer implements AuditionPlayer {
  final List<String> oggLoads = [];
  final List<String> assetRequests = [];
  final List<({String sample, double scale, double volume, Duration delay})>
      plays = [];
  final List<int> stopped = [];
  final List<String> disposed = [];
  int pcmLoads = 0;
  int prepareCalls = 0;
  bool deviceUp = true;
  Completer<void>? prepareGate;
  bool engineDown = false;
  bool playFails = false;
  final Set<String> failFiles = {};
  final Map<String, Completer<void>> gates = {};
  final Set<int> _alive = {};
  int _nextVoice = 1;

  @override
  Future<void> prepare() async {
    prepareCalls++;
    if (prepareGate != null) await prepareGate!.future;
    if (engineDown) throw StateError('引擎不可用');
  }

  @override
  Future<AuditionSample> loadOgg(String key, Uint8List bytes) async {
    oggLoads.add(key);
    final gate = gates[key];
    if (gate != null) await gate.future;
    if (failFiles.contains(key)) throw StateError('解码失败');
    return AuditionSample('ogg:$key');
  }

  @override
  Future<AuditionSample> loadPcm(Int16List pcm) async {
    pcmLoads++;
    return AuditionSample('pcm:$pcmLoads');
  }

  @override
  AuditionVoice play(AuditionSample source,
      {double scale = 1, double volume = 1}) {
    if (playFails) throw StateError('引擎中途失效');
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: Duration.zero
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  AuditionVoice playAfter(AuditionSample source,
      {required Duration delay, double scale = 1, double volume = 1}) {
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: delay
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  bool deviceRunning() => deviceUp;

  @override
  void holdDevice() {}

  @override
  void releaseDevice() {}

  @override
  Future<void> stop(AuditionVoice voice) async {
    stopped.add(voice.id);
    _alive.remove(voice.id);
  }

  @override
  void setVolume(AuditionVoice voice, double volume) {}

  @override
  bool isAlive(AuditionVoice voice) => _alive.contains(voice.id);

  @override
  Future<void> disposeSource(AuditionSample source) async {
    disposed.add(source.raw as String);
  }
}

/// 采样文件名末尾的三位数字 = 采样自身的 MIDI。
int _sampleMidiOf(String sample) =>
    int.parse(RegExp(r'-(\d{3})-none-none\.ogg$').firstMatch(sample)!.group(1)!);

/// 选样逻辑给出的发声音高（采样 MIDI × 移调 × A4 换算），不含采样实测
/// 音准校正——校正由单独的用例验证。
double _soundingMidi(String sample, double scale, double a4) {
  final file = sample.replaceFirst('ogg:', '');
  return _sampleMidiOf(file) +
      12 *
          math.log(scale * 440 / a4 / sampleSpeedCorrection(file)) /
          math.ln2;
}

void main() {
  late _FakePlayer player;
  late GuitarAudition audition;

  setUp(() {
    player = _FakePlayer();
    audition = GuitarAudition(
        player: player, assetLoader: (path) async => Uint8List(0));
  });

  tearDown(() async {
    audition.stop('t');
    audition.stop('p');
    audition.stop('q');
    await Future<void>.delayed(const Duration(milliseconds: 80));
  });

  test('A01 第 6 弦 E2：与曲谱同一份采样，A4=440 时移调倍率 1', () async {
    final expectFile =
        SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: 40)!.file;
    final real = await audition.playNote(
        source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(real, isTrue);
    expect(player.oggLoads, [expectFile]);
    expect(player.plays.single.sample, 'ogg:$expectFile');
    expect(player.plays.single.scale,
        closeTo(sampleSpeedCorrection(expectFile), 1e-9));
    expect(player.pcmLoads, 0, reason: '正常资源下不走合成');
  });

  test('实测音准校正：D 弦 4 品采样偏锐约 10 音分，播放倍率相应降低', () async {
    const file = 'Mrg12-Pck-Sus-Up-01-4D50-054-none-none.ogg';
    expect(sampleCents[file], greaterThan(5));
    await audition.playNote(source: 't', stringNumber: 4, midi: 54, a4: 440);
    expect(player.plays.single.sample, 'ogg:$file');
    expect(player.plays.single.scale,
        closeTo(math.pow(2, -sampleCents[file]! / 1200), 1e-9));
  });

  test('A02 A4=442：倍率乘 442/440，第 5 弦 A2 实际发 110.5Hz', () async {
    await audition.playNote(
        source: 't', stringNumber: 5, midi: 45, a4: 442);
    final p = player.plays.single;
    expect(p.scale,
        closeTo(442 / 440 * sampleSpeedCorrection(p.sample.replaceFirst('ogg:', '')), 1e-9));
    final hz = 442 * math.pow(2, (_soundingMidi(p.sample, p.scale, 442) - 69) / 12);
    expect(hz, closeTo(110.5, 1e-6));
  });

  test('A03 六弦 × MIDI 28–88：倍率在范围内、换算回目标音高、无降级', () async {
    for (var s = 1; s <= 6; s++) {
      for (var midi = 28; midi <= 88; midi++) {
        final before = player.plays.length;
        final real = await audition.playNote(
            source: 't', stringNumber: s, midi: midi, a4: 440);
        expect(real, isTrue, reason: '弦 $s MIDI $midi 应走真实采样');
        final p = player.plays[before];
        expect(p.scale, greaterThanOrEqualTo(GuitarAudition.minSpeed));
        expect(p.scale, lessThanOrEqualTo(GuitarAudition.maxSpeed));
        expect(_soundingMidi(p.sample, p.scale, 440), closeTo(midi, 1e-6),
            reason: '弦 $s MIDI $midi 音高不得错位');
      }
    }
    expect(player.pcmLoads, 0);
  });

  test('A07 编辑器连续录入 D A D F# B D 与手选 A1：按实际弦号和 MIDI 请求',
      () async {
    const entered = [38, 45, 50, 54, 59, 62];
    for (var i = 0; i < 6; i++) {
      final real = await audition.playNote(
          source: 'p', stringNumber: 6 - i, midi: entered[i], a4: 440);
      expect(real, isTrue);
    }
    await audition.playNote(source: 'p', stringNumber: 6, midi: 33, a4: 440);
    expect(player.plays, hasLength(7));
    for (var i = 0; i < 7; i++) {
      final p = player.plays[i];
      final want = i < 6 ? entered[i] : 33;
      expect(_soundingMidi(p.sample, p.scale, 440), closeTo(want, 1e-6));
    }
    expect(player.oggLoads.first, contains('6E40-040'),
        reason: '第 6 弦 D2 用本弦空弦采样移调');
  });

  test('连点以最后一次为准：上一个音淡出后停止，旧请求晚到时丢弃', () async {
    const a = 'Mrg12-Pck-Sus-Up-01-6E40-040-none-none.ogg';
    const b = 'Mrg12-Pck-Sus-Up-01-5A45-045-none-none.ogg';
    final gate = Completer<void>();
    player.gates[a] = gate;
    final slow = audition.playNote(
        source: 't', stringNumber: 6, midi: 38, a4: 440); // 慢加载的旧请求
    await audition.playNote(source: 't', stringNumber: 5, midi: 45, a4: 440);
    expect(player.plays.single.sample, 'ogg:$b');
    final firstVoice = player.plays.length;
    gate.complete();
    expect(await slow, isFalse, reason: '晚到的旧请求不发声');
    expect(player.plays, hasLength(firstVoice));

    // 再点一次同一个音：上一个音被淡出并停止。
    await audition.playNote(source: 't', stringNumber: 5, midi: 45, a4: 440);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(player.stopped, hasLength(1));
  });

  test('A08 同一文件的并发加载合并成一个任务；加载中 stop 后不发声', () async {
    const a = 'Mrg12-Pck-Sus-Up-01-6E40-040-none-none.ogg';
    final gate = Completer<void>();
    player.gates[a] = gate;
    final f1 = audition.playNote(source: 'p', stringNumber: 6, midi: 40, a4: 440);
    final f2 = audition.playNote(source: 'q', stringNumber: 6, midi: 40, a4: 440);
    await Future<void>.delayed(Duration.zero); // 让两次请求都走到加载这一步
    expect(player.oggLoads, [a], reason: '并发请求同一文件只加载一次');
    expect(audition.isSoundingFor('p'), isTrue);
    gate.complete();
    expect(await f1, isTrue);
    expect(await f2, isTrue);
    expect(player.plays, hasLength(2), reason: '两个来源各自发声');

    // 加载中退出页面：撤销后迟到不发声。
    final gate2 = Completer<void>();
    player.gates[a] = gate2;
    final f3 = audition.playNote(source: 'p', stringNumber: 6, midi: 40, a4: 440);
    audition.stop('p');
    expect(audition.isSoundingFor('p'), isFalse);
    gate2.complete();
    expect(await f3, isFalse);
    expect(player.plays, hasLength(2));
    // 再次进入可正常试听。
    expect(await audition.playNote(source: 'p', stringNumber: 6, midi: 40, a4: 440),
        isTrue);
    expect(player.plays, hasLength(3));
  });

  test('A09 单音采样缺失 → 降级合成只播一份；恢复后重新用真实采样', () async {
    const a = 'Mrg12-Pck-Sus-Up-01-6E40-040-none-none.ogg';
    player.failFiles.add(a);
    final real = await audition.playNote(
        source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(real, isFalse);
    expect(player.pcmLoads, 1);
    expect(player.plays.single.sample, 'pcm:1');
    player.failFiles.clear();
    expect(await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440),
        isTrue);
    expect(player.plays.last.sample, 'ogg:$a');
  });

  test('A09 和弦缺一份采样 → 整组降级合成，不混用、不半组漏音', () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    const frets = [0, 2, 2, 0, 0, 0];
    final missing = SteelSampleBank.resolve(
        string: 6,
        fret: 0,
        soundingMidi: tuning[0].midi,
        downstroke: true)!.file; // 下扫用下拨采样层
    player.failFiles.add(missing);
    final real = await audition.playVoicing(
        source: 't', tuning: tuning, frets: frets, mode: PlayMode.strumDown, a4: 440);
    expect(real, isFalse);
    expect(player.plays, hasLength(1), reason: '只播一份完整结果');
    expect(player.plays.single.sample, 'pcm:1');
    expect(player.pcmLoads, 1);
  });

  test('A09 引擎不可用：安全结束、记录原因、同类提示限频', () async {
    final messages = <String>[];
    audition.onError = messages.add;
    player.engineDown = true;
    expect(await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440),
        isFalse);
    expect(await audition.playNote(source: 't', stringNumber: 5, midi: 45, a4: 440),
        isFalse);
    expect(player.plays, isEmpty);
    expect(audition.lastError, contains('音频输出设备启动失败'));
    expect(messages, hasLength(1), reason: '8 秒内同类失败只提示一次');
    expect(audition.isSounding, isFalse, reason: '失败后不留挂起状态');
  });

  test('A05 和弦：闷弦不发声；齐奏同时、琶音 220ms、下扫 25ms、上扫反序',
      () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    const frets = [0, null, 2, 2, null, 0]; // 5、2 弦闷弦
    Future<List<Duration>> delays(PlayMode mode) async {
      player.plays.clear();
      final real = await audition.playVoicing(
          source: 't', tuning: tuning, frets: frets, mode: mode, a4: 440);
      expect(real, isTrue);
      expect(player.plays, hasLength(4));
      return [for (final p in player.plays) p.delay];
    }

    expect(await delays(PlayMode.pluckAll),
        everyElement(Duration.zero));
    expect(await delays(PlayMode.arpeggio), [
      Duration.zero,
      const Duration(milliseconds: 220),
      const Duration(milliseconds: 440),
      const Duration(milliseconds: 660),
    ]);
    expect(await delays(PlayMode.strumDown), [
      Duration.zero,
      const Duration(milliseconds: 25),
      const Duration(milliseconds: 50),
      const Duration(milliseconds: 75),
    ]);
    expect(await delays(PlayMode.strumUp), [
      const Duration(milliseconds: 75),
      const Duration(milliseconds: 50),
      const Duration(milliseconds: 25),
      Duration.zero,
    ]);
    // 有效弦及品位正确：6 弦空弦、4 弦 2 品、3 弦 2 品、1 弦空弦。
    final sounding = [
      for (final p in player.plays) _soundingMidi(p.sample, p.scale, 440)
    ];
    const want = [40, 52, 57, 64];
    for (var i = 0; i < want.length; i++) {
      expect(sounding[i], closeTo(want[i], 1e-6));
    }
  });

  test('A09 播放途中引擎失效：异常不外抛、不留挂起状态、记录原因', () async {
    player.playFails = true;
    expect(await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440),
        isFalse);
    expect(player.plays, isEmpty);
    expect(audition.lastError, contains('播放失败'));
    expect(audition.isSounding, isFalse, reason: '失败后不留挂起状态');

    // 合成兜底阶段失效（音源已建、起播时抛错）：临时音源被释放。
    player.failFiles.add('Mrg12-Pck-Sus-Up-01-5A45-045-none-none.ogg');
    expect(await audition.playNote(source: 't', stringNumber: 5, midi: 45, a4: 440),
        isFalse);
    expect(player.pcmLoads, 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.disposed, ['pcm:1'], reason: '临时音源在出错时被释放');
    expect(audition.isSounding, isFalse);
  });

  test('A09 琶音降级合成：音源按最后一弦的起播时刻释放，不切尾音', () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    const frets = [0, 0, 0, 0, 0, 0]; // 6 根都响：最后一弦延迟 220×5 ms
    player.failFiles.add(
        SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: 40)!.file);
    final real = await audition.playVoicing(
        source: 't', tuning: tuning, frets: frets, mode: PlayMode.arpeggio, a4: 440);
    expect(real, isFalse);
    expect(player.plays.single.sample, 'pcm:1');
    await Future<void>.delayed(const Duration(milliseconds: 1700));
    expect(player.disposed, isEmpty, reason: '1.5 秒时最后一弦还没起播');
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(player.disposed, ['pcm:1']);
  });

  test('A05 下扫用下拨采样层，其余模式用上拨层', () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    const frets = [0, null, null, null, null, null];
    await audition.playVoicing(
        source: 't', tuning: tuning, frets: frets, mode: PlayMode.strumDown, a4: 440);
    expect(player.plays.single.sample,
        'ogg:Mrg12-Pck-Sus-Down-01-6E40-040-none-none.ogg');
    await audition.playVoicing(
        source: 't', tuning: tuning, frets: frets, mode: PlayMode.strumUp, a4: 440);
    expect(player.plays.last.sample,
        'ogg:Mrg12-Pck-Sus-Up-01-6E40-040-none-none.ogg');
  });

  test('A06 音阶：按顺序间隔发声；stop 清掉未起播的音符', () async {
    final real = await audition.playSequence(
      source: 't',
      notes: const [(stringNumber: 6, midi: 40), (stringNumber: 5, midi: 45), (stringNumber: 4, midi: 50)],
      interval: const Duration(milliseconds: 300),
      a4: 440);
    expect(real, isTrue);
    expect([for (final p in player.plays) p.delay], [
      Duration.zero,
      const Duration(milliseconds: 300),
      const Duration(milliseconds: 600),
    ]);
    audition.stop('t');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(player.stopped, hasLength(3), reason: '含尚未起播的调度音');
    expect(audition.isSounding, isFalse);
  });

  test('已确认可用后点按不再重准备；设备停了或会话被改写后重新确认', () async {
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.prepareCalls, 1);
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.prepareCalls, 1, reason: '已准备且设备在运行：直接起声');

    // 设备停了：重新确认。
    player.deviceUp = false;
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.prepareCalls, 2);
    player.deviceUp = true;

    // 会话被改写（录音启停 / 路由变化 / 系统中断 / 退后台）：作废后重新确认。
    audition.invalidatePrepare('test');
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.prepareCalls, 3);
  });

  test('并发准备合并成一次；preparePlayback 已确认时不再重准备', () async {
    final gate = Completer<void>();
    player.prepareGate = gate;
    final a = audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    final b = audition.playNote(source: 'p', stringNumber: 5, midi: 45, a4: 440);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    gate.complete();
    await Future.wait([a, b]);
    expect(player.prepareCalls, 1);

    player.prepareGate = null;
    await audition.preparePlayback();
    expect(player.prepareCalls, 1);
  });

  test('上一音等新音可播时才淡出（准备 / 装载期间不提前掐断）', () async {
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    final second =
        SteelSampleBank.resolve(string: 5, fret: 0, soundingMidi: 45)!.file;
    final gate = Completer<void>();
    player.gates[second] = gate;
    final fut = audition.playNote(source: 't', stringNumber: 5, midi: 45, a4: 440);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(player.stopped, isEmpty, reason: '新音还没播，上一音不掐断');
    gate.complete();
    await fut;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(player.stopped, hasLength(1));
  });

  test('和弦装载中途请求已过期：不再等后面的采样', () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    const frets = [0, 0, 0, 0, 0, 0];
    final gates = <Completer<void>>[];
    // 第一批的最后一弦与第二批三根弦都卡在闸门后；只放行第一批。
    for (var i = 2; i < 6; i++) {
      final file = SteelSampleBank.resolve(
          string: 6 - i, fret: 0, soundingMidi: tuning[i].midi)!.file;
      final g = Completer<void>();
      player.gates[file] = g;
      gates.add(g);
    }
    try {
      final fut = audition.playVoicing(
          source: 't',
          tuning: tuning,
          frets: frets,
          mode: PlayMode.pluckAll,
          a4: 440);
      for (var i = 0; i < 200 && player.oggLoads.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(player.oggLoads, hasLength(3), reason: '第一批已发起');
      audition.stop('t'); // 请求过期
      gates.first.complete(); // 放行第一批
      expect(await fut, isFalse);
      expect(player.oggLoads, hasLength(3), reason: '过期后不再装第二批');
      expect(player.plays, isEmpty, reason: '过期请求不播');
    } finally {
      for (final g in gates) {
        if (!g.isCompleted) g.complete();
      }
    }
  });

  test('预热只装载不发声：之后点按直接命中缓存', () async {
    await audition.warmUpNotes(
        const [(stringNumber: 6, midi: 40), (stringNumber: null, midi: 60)],
        440);
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    await audition.warmUpVoicing(tuning, const [0, null, null, null, null, 0], 440);
    expect(player.plays, isEmpty);
    final loaded = player.oggLoads.length;
    expect(loaded, greaterThanOrEqualTo(3));
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.oggLoads, hasLength(loaded), reason: '缓存命中');
  });

  test('stopAll：停掉全部来源的余音与待播音（切页签 / 退后台）', () async {
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    await audition.playSequence(
        source: 'p',
        notes: const [(stringNumber: 6, midi: 40), (stringNumber: 5, midi: 45)],
        interval: const Duration(milliseconds: 300),
        a4: 440);
    expect(audition.isSounding, isTrue);
    audition.stopAll();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(player.stopped, hasLength(3));
    expect(audition.isSounding, isFalse);
  });

  test('音阶装载途中请求已过期：不再装后面的采样，也不播', () async {
    final files = [
      for (final m in [40, 45, 50])
        SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: m)!.file,
    ];
    // 第 2 个音卡在闸门后；过期后第 3 个音的采样不该再装。
    final gate = Completer<void>();
    player.gates[files[1]] = gate;
    final fut = audition.playSequence(
        source: 't',
        notes: const [
          (stringNumber: 6, midi: 40),
          (stringNumber: 6, midi: 45),
          (stringNumber: 6, midi: 50),
        ],
        interval: const Duration(milliseconds: 300),
        a4: 440);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    audition.stop('t');
    gate.complete();
    expect(await fut, isFalse);
    expect(player.oggLoads, [files[0], files[1]], reason: '过期后不再装第 3 个');
    expect(player.plays, isEmpty);
  });

  test('预热空弦后点按不再加载；无弦号时取移调最近的普通拨弦采样', () async {
    final tuning = [for (final m in standardTuningMidis) Note(m)];
    await audition.warmUp(tuning, 440);
    expect(player.oggLoads, hasLength(6));
    final before = player.oggLoads.length;
    await audition.playNote(source: 't', stringNumber: 6, midi: 40, a4: 440);
    expect(player.oggLoads, hasLength(before), reason: '缓存命中');

    await audition.playNote(source: 't', midi: 60, a4: 440);
    final p = player.plays.last;
    expect(_sampleMidiOf(p.sample), 59, reason: 'MIDI 60 最近的是 2 弦空弦 B3');
  });
}
