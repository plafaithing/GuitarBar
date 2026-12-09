import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/play_metronome.dart';

// 播放打点三态（2026-12-07 用户需求）：把原来的"开/关"改成三选，
// 点同一个按钮循环切换，不新增控件。
void main() {
  test('三态循环：关 → 仅视觉 → 声音+视觉 → 关', () {
    var m = TickMode.off;
    m = m.next;
    expect(m, TickMode.visual);
    m = m.next;
    expect(m, TickMode.full);
    m = m.next;
    expect(m, TickMode.off, reason: '循环回起点');
  });

  test("仅视觉 = 有预备拍与灯排、但不发声；关 = 两者都没有", () {
    expect(TickMode.off.hasTicks, isFalse);
    expect(TickMode.off.hasVisual, isFalse);
    expect(TickMode.visual.hasTicks, isFalse);
    expect(TickMode.visual.hasVisual, isTrue);
    expect(TickMode.full.hasTicks, isTrue);
    expect(TickMode.full.hasVisual, isTrue);
  });

  test('持久化往返', () {
    for (final m in TickMode.values) {
      expect(TickMode.fromStorage(m.toStorage), m);
    }
    expect(TickMode.fromStorage(null), TickMode.full, reason: '缺省 = 声音+视觉（原有默认）');
    expect(TickMode.fromStorage('乱码'), TickMode.full, reason: '坏值回落默认');
    // 兼容 12-01 的旧开关存法：'0' = 关。
    expect(TickMode.fromStorage('0'), TickMode.off);
  });
}
