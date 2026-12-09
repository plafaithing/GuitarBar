// GP3 / GP4 二进制格式的扫弦方向（2026-12-07，按文件格式的方向定义核对）。
//
// 文件格式对扫弦方向有明确定义：v3 / v4 文件的拍效果里，扫弦占两个
// 字节——第 1 个是 strokeDown（向下扫）、第 2 个是 strokeUp（向上扫）
//（v5 文件两个字节对调，见 gp5_parser_test）。方向含义：
// - 向下扫：手从低音弦扫向高音弦 → 低音弦先响；在六线谱上（高音弦在
//   上）是从下往上走 → 箭头尖端朝上，即 IR 的 'up'；
// - 向上扫：高音弦先响，箭头尖端朝下，即 IR 的 'down'。
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/gp34_parser.dart';

/// 最小 GP3 / GP4 字节流：一轨、一小节（4/4）、一拍四分音（6 弦空弦），
/// 该拍带扫弦效果，[down]/[up] 为两个扫弦字节的值；GP4 可再带拨片方向
/// 字节 [pickStroke]（1 = Up，2 = Down）。
Uint8List _minimalGp34(
    {required bool v4, int down = 0, int up = 0, int? pickStroke}) {
  final b = BytesBuilder();
  final version = (v4 ? 'FICHIER GUITAR PRO v4.00' : 'FICHIER GUITAR PRO v3.00')
      .codeUnits;
  b.addByte(version.length);
  b.add(version);
  b.add(List<int>.filled(30 - version.length, 0));
  // readInfo：8 个 IntByteSizeString + notice
  for (var i = 0; i < 8; i++) {
    b.add([i == 0 ? 2 : 1, 0, 0, 0]); // I32 = 内容长度 + 1
    b.addByte(i == 0 ? 1 : 0); // U8 内容长度
    if (i == 0) b.addByte(0x54); // 标题 "T"
  }
  b.add([0, 0, 0, 0]); // notice 条数
  b.addByte(0); // triplet feel
  if (v4) {
    // readLyrics：I32 + 5 ×（I32 + IntSizeString）
    b.add(List<int>.filled(4 + 5 * 8, 0));
  }
  b.add([120, 0, 0, 0]); // tempo
  b.add([0, 0, 0, 0]); // key
  if (v4) b.addByte(0); // octave
  b.add(List<int>.filled(64 * 12, 0)); // MIDI 通道
  b.add([1, 0, 0, 0]); // measureCount
  b.add([1, 0, 0, 0]); // trackCount
  // 小节头：拍号两段都写
  b.add([0x03, 4, 4]);
  // 音轨
  b.addByte(0); // flags1
  b.addByte(4);
  b.add('Trak'.codeUnits);
  b.add(List<int>.filled(36, 0));
  b.add([6, 0, 0, 0]); // stringCount
  for (final t in [64, 59, 55, 50, 45, 40, 0]) {
    b.add([t, 0, 0, 0]); // 调弦，高→低
  }
  b.add(List<int>.filled(4 * 5 + 4, 0)); // port/channel/effect/fretCount/capo/color
  // 小节：一拍，带拍效果（flags 0x08）
  b.add([1, 0, 0, 0]); // beatCount
  b.addByte(0x08); // beat flags：有效果
  b.addByte(0x00); // 时值：四分
  b.addByte(0x40); // 效果标志：带扫弦
  if (v4) b.addByte(pickStroke == null ? 0x00 : 0x02); // GP4 的第二个效果标志字节
  b.addByte(down); // strokeDown
  b.addByte(up); // strokeUp
  if (v4 && pickStroke != null) b.addByte(pickStroke);
  b.addByte(0x02); // stringFlags：6 弦（bit = 1 << (7 - string)）
  b.add([0x20, 0x01, 0x00]); // note：普通音，0 品
  return b.toBytes();
}

void main() {
  for (final v4 in [true, false]) {
    final name = v4 ? 'GP4' : 'GP3';
    group('$name 扫弦方向', () {
      test('第 1 个字节（strokeDown = 向下扫）→ 箭头朝上', () {
        final ir = parseGp34Bytes(_minimalGp34(v4: v4, down: 1));
        expect(ir.tracks.single.measures.single.notes.single.brush, 'up');
      });

      test('第 2 个字节（strokeUp = 向上扫）→ 箭头朝下', () {
        final ir = parseGp34Bytes(_minimalGp34(v4: v4, up: 1));
        expect(ir.tracks.single.measures.single.notes.single.brush, 'down');
      });

      test('两个字节都是 0：没有扫弦', () {
        final ir = parseGp34Bytes(_minimalGp34(v4: v4));
        expect(ir.tracks.single.measures.single.notes.single.brush, isNull);
      });
    });
  }

  test('GP4 拨片方向与扫弦按同一个方向定义换算：1 = Up（向上扫）记为箭头朝下',
      () {
    // 2026-12-08 审查修正。文件里拨片方向字节 1 = Up（向上扫，高音弦
    // 先响）、2 = Down（向下扫）；IR 记谱面箭头的朝向，换算与扫弦一致。
    String? pickStrokeOf(int? value) => parseGp34Bytes(
            _minimalGp34(v4: true, pickStroke: value))
        .tracks
        .single
        .measures
        .single
        .notes
        .single
        .pickStroke;
    expect(pickStrokeOf(1), 'down', reason: '向上扫 = 谱面箭头朝下');
    expect(pickStrokeOf(2), 'up', reason: '向下扫 = 谱面箭头朝上');
    expect(pickStrokeOf(null), isNull, reason: '没有拨片方向');
  });
}
