import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/ui/scores/play_start.dart';

// 起播点规则（2026-12-03 用户需求）：AB 段播放优先级最高——已设好 A、B
// 两点时从 A 点开始；没有 AB 段则按插针位置播放（默认曲谱初始位置）。
// 背景：此前停止状态下设置 AB 不生效（点记在了备用播放器上、位置取到
// 的是 0），点播放只会从插针位置起播。
void main() {
  test('已设 A、B 两点：从 A 点开始，插针位置不参与', () {
    expect(playStartSeconds(loopA: 8, loopB: 16, needle: 30), 8);
    expect(playStartSeconds(loopA: 8, loopB: 16), 8);
    expect(playStartSeconds(loopA: 8, loopB: 16, needle: 0), 8);
  });

  test('没有 AB 段：按插针位置开始；没有插针则从曲谱开头', () {
    expect(playStartSeconds(needle: 12.5), 12.5);
    expect(playStartSeconds(), 0.0);
  });

  test('只设了 A 或只设了 B：不算 AB 段，按插针位置开始', () {
    expect(playStartSeconds(loopA: 8, needle: 20), 20);
    expect(playStartSeconds(loopB: 16, needle: 20), 20);
    expect(playStartSeconds(loopA: 8), 0.0);
    expect(playStartSeconds(loopB: 16), 0.0);
  });

  test('A 不小于 B（未成段）：按插针位置开始', () {
    expect(playStartSeconds(loopA: 16, loopB: 16, needle: 4), 4);
    expect(playStartSeconds(loopA: 20, loopB: 16, needle: 4), 4);
  });

  test('停止态设置 A/B 取的位置：插针位置，没有插针则曲谱开头', () {
    expect(loopMarkSeconds(playing: false, position: 0, needle: 9), 9);
    expect(loopMarkSeconds(playing: false, position: 0), 0.0);
    // 播放中/暂停中：取当前播放位置（现有行为不变）。
    expect(loopMarkSeconds(playing: true, position: 7.5, needle: 9), 7.5);
  });
}
