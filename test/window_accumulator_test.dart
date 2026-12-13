import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/mic_pitch_stream.dart';

void main() {
  test('累计到 hop 出窗，窗口大小正确', () {
    final acc = PitchWindower(windowSamples: 10, hopSamples: 5);
    final windows = acc.add(List.generate(12, (i) => i.toDouble()));
    expect(windows.length, 1);
    expect(windows.single.length, 10);
    expect(windows.single.first, 0); // 最早样本在窗口头
    expect(acc.add(List.generate(5, (i) => (100 + i).toDouble())).length, 1);
  });

  test('样本不足不出窗', () {
    final acc = PitchWindower(windowSamples: 10, hopSamples: 5);
    expect(acc.add(List.generate(4, (i) => i.toDouble())), isEmpty);
  });

  test('windowRms 门限语义', () {
    expect(windowRms(List.filled(4096, 0.0)), 0);
    expect(windowRms(List.filled(4096, 0.8)), closeTo(0.8, 1e-12));
    expect(windowRms(List.filled(4096, 0.004)), closeTo(0.004, 1e-9));
  });

  // 两道音量门槛（2026-12-11 调音器稳定性升级；12-12 起门槛跟着底噪走）。
  // 门槛按实测底噪抬高，固定值只是下限——下面前五条先喂一个很低的电平
  // 当底噪，验证的就是固定值那一档。
  group('RmsGate', () {
    test('底噪唤不醒；达到起音门槛才唤醒', () {
      final gate = RmsGate()..feed(0.0002);
      expect(gate.feed(0.0008), isFalse, reason: '底噪高于保持门槛但低于起音门槛');
      expect(gate.feed(0.0019), isFalse);
      expect(gate.feed(0.0020), isTrue, reason: '拨弦');
    });
    test('唤醒后余振低于起音门槛仍然保持追踪', () {
      final gate = RmsGate()..feed(0.0002);
      gate.feed(0.02);
      expect(gate.feed(0.0010), isTrue, reason: '余振：在两道门槛之间');
      expect(gate.feed(0.0007), isTrue);
    });
    test('连续 2 个窗口低于保持门槛后回到未唤醒', () {
      final gate = RmsGate()..feed(0.0002);
      gate.feed(0.02);
      expect(gate.feed(0.0004), isTrue, reason: '第 1 个太安静的窗口');
      expect(gate.feed(0.0004), isTrue, reason: '第 2 个：还没超过 2 个');
      expect(gate.feed(0.0004), isFalse, reason: '第 3 个：回到未唤醒');
      expect(gate.feed(0.0008), isFalse, reason: '之后要重新达到起音门槛');
    });
    test('中间有一个窗口不太安静，计数从头来', () {
      final gate = RmsGate()..feed(0.0002);
      gate.feed(0.02);
      gate.feed(0.0004);
      gate.feed(0.0004);
      expect(gate.feed(0.0008), isTrue);
      expect(gate.feed(0.0004), isTrue);
      expect(gate.feed(0.0004), isTrue);
      expect(gate.feed(0.0004), isFalse);
    });
    test('reset 回到未唤醒', () {
      final gate = RmsGate()..feed(0.0002);
      gate.feed(0.02);
      gate.reset();
      expect(gate.feed(0.0010), isFalse);
    });

    test('底噪高时门槛跟着抬高：底噪唤不醒，明显高于底噪的琴声才唤醒', () {
      final gate = RmsGate();
      // 本机原始信号通道实测的环境底噪约 0.02；固定门槛 0.002 会被它
      // 一直当成琴声。
      for (var i = 0; i < 5; i++) {
        expect(gate.feed(0.02), isFalse);
      }
      expect(gate.noiseFloor, closeTo(0.02, 1e-6));
      expect(gate.attackLevel, closeTo(0.07, 1e-6));
      expect(gate.feed(0.04), isFalse, reason: '只比底噪高一倍：不算琴声');
      expect(gate.feed(0.1), isTrue, reason: '明显高于底噪');
      expect(gate.feed(0.05), isTrue, reason: '保持门槛低于唤醒门槛');
      expect(gate.feed(0.01), isTrue, reason: '第 1 个太安静的窗口');
      expect(gate.feed(0.01), isTrue);
      expect(gate.feed(0.01), isFalse, reason: '连续超过 2 个窗口太安静');
    });

    test('持续时间很长的声音不会把底噪估计顶起来', () {
      final gate = RmsGate()..feed(0.001);
      for (var i = 0; i < 500; i++) {
        gate.feed(0.3); // 约二十秒不间断的琴声
      }
      expect(gate.noiseFloor, lessThan(0.0013), reason: '只允许极缓慢地上浮');
      // 琴声停下：照常过 3 个太安静的窗口后回到未唤醒。
      expect(gate.feed(0.001), isTrue);
      expect(gate.feed(0.001), isTrue);
      expect(gate.feed(0.001), isFalse);
      expect(gate.feed(0.0015), isFalse, reason: '之后的底噪仍然唤不醒');
    });

    test('开头是全零的数字静音时，之后的底噪不会被当成琴声', () {
      final gate = RmsGate();
      expect(gate.feed(0.0), isFalse);
      expect(gate.feed(0.0), isFalse);
      expect(gate.noiseFloor, 0, reason: '全零不作为底噪估计');
      // 随后出现的真实底噪立即成为底噪估计，门槛抬到它之上。
      expect(gate.feed(0.02), isFalse);
      expect(gate.attackLevel, greaterThan(0.06));
      expect(gate.feed(0.02), isFalse);
      expect(gate.feed(0.02), isFalse);
    });
  });

  test('滑窗内容：第二窗为末尾 windowSamples', () {
    final acc = PitchWindower(windowSamples: 10, hopSamples: 5);
    acc.add(List.generate(12, (i) => i.toDouble()));
    // 12 样本后余 _sinceLast=2，第二个 add 的第 3 个样本触发出窗：
    // 窗口 = 全部已见样本的末尾 10 个。
    final w2 = acc.add([for (var i = 100; i < 105; i++) i.toDouble()]);
    expect(w2.single, [5, 6, 7, 8, 9, 10, 11, 100, 101, 102]);
  });

  test('trim 分支：超 4 倍窗口后仍正确出窗', () {
    final acc = PitchWindower(windowSamples: 10, hopSamples: 5);
    final windows = acc.add(List.generate(60, (i) => i.toDouble()));
    expect(windows, isNotEmpty);
    expect(windows.last.last, 59);
  });
}
