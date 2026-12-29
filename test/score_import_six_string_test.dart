// RC01：导入时拒绝已确认非六弦的曲谱（从 importScore / importFiles 入口验证）。
// 四个 Guitar Pro 解析分支各用一份最小有效文件；拒绝后库、文件目录都无残留，
// 用户原文件保留。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/ocr_text.dart';
import 'package:guitarbar/core/score/pdf_raster.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:image/image.dart' as imgpkg;
import 'package:path/path.dart' as p;

/// 最小 GP5（v5.10）：一轨一小节一拍。[stringCount] = 音轨头声明的弦数，
/// [tunings] = 7 个调弦槽（高→低，未用为 0）。
Uint8List gp5Bytes({
  int stringCount = 6,
  List<int> tunings = const [64, 59, 55, 50, 45, 40, 0],
}) {
  final b = BytesBuilder();
  final version = 'FICHIER GUITAR PRO v5.10'.codeUnits;
  b.addByte(version.length);
  b.add(version);
  b.add(List<int>.filled(30 - version.length, 0));
  void ibs(String s) {
    final raw = s.codeUnits;
    b.add([raw.length + 1, 0, 0, 0, raw.length, ...raw]);
  }

  for (var i = 0; i < 9; i++) {
    ibs(i == 0 ? 'T' : '');
  }
  b.add([0, 0, 0, 0]); // notice
  b.add([1, 0, 0, 0]); // lyrics trackChoice
  for (var i = 0; i < 5; i++) {
    b.add(List<int>.filled(8, 0));
  }
  b.add(List<int>.filled(4 + 4 + 11, 0)); // RSE master effect
  b.add(List<int>.filled(30, 0)); // page setup
  for (var i = 0; i < 10; i++) {
    ibs('');
  }
  ibs(''); // tempoName
  b.add([70, 0, 0, 0]); // tempo
  b.addByte(0); // hideTempo
  b.addByte(0); // key
  b.add([0, 0, 0, 0]); // octave
  b.add(List<int>.filled(64 * 12, 0)); // MIDI 通道
  for (var k = 0; k < 19; k++) {
    b.add([0, 0]); // 跳转表
  }
  b.add([0, 0, 0, 0]); // master reverb
  b.add([1, 0, 0, 0]); // measureCount
  b.add([1, 0, 0, 0]); // trackCount
  b.add([0x03, 4, 4, 2, 2, 2, 2, 0, 0]); // 小节头
  b.addByte(0); // 首轨前空字节
  b.addByte(0); // flags1
  final name = 'Track'.codeUnits;
  b.addByte(name.length);
  b.add(name);
  b.add(List<int>.filled(40 - name.length, 0));
  b.add([stringCount & 0xFF, (stringCount >> 8) & 0xFF, 0, 0]);
  for (final t in tunings) {
    b.add([t & 0xFF, (t >> 8) & 0xFF, 0, 0]);
  }
  b.add(List<int>.filled(4, 0)); // port
  b.add([1, 0, 0, 0]); // channel
  b.add([1, 0, 0, 0]); // effectChannel
  b.add([24, 0, 0, 0]); // fretCount
  b.add(List<int>.filled(4, 0)); // capo
  b.add(List<int>.filled(4, 0)); // color
  b.add([0, 0]); // flags2
  b.add(List<int>.filled(3 + 12 + 4 + 4 + 4, 0)); // RSE 静态段
  b.add([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]);
  b.add(List<int>.filled(4, 0)); // 轨 EQ
  ibs('');
  ibs('');
  b.addByte(0); // 全部音轨后的空字节
  // 小节：voice0 一拍（1 弦空弦），voice1 一拍休止。
  b.add([1, 0, 0, 0]);
  b.add([0x00, 0x00, 0x40, 0x20, 0x01, 0x00, 0x00, 0, 0]);
  b.add([1, 0, 0, 0]);
  b.add([0x40, 0x02, 0x00, 0x00, 0, 0, 0]);
  return b.toBytes();
}

/// 最小 GP4：每轨 (声明弦数, 7 个调弦槽)，每轨一小节一拍。
Uint8List gp34Bytes({
  List<(int, List<int>)> tracks = const [(6, [64, 59, 55, 50, 45, 40, 0])],
}) {
  final b = BytesBuilder();
  final version = 'FICHIER GUITAR PRO v4.00'.codeUnits;
  b.addByte(version.length);
  b.add(version);
  b.add(List<int>.filled(30 - version.length, 0));
  for (var i = 0; i < 8; i++) {
    b.add([i == 0 ? 2 : 1, 0, 0, 0]);
    b.addByte(i == 0 ? 1 : 0);
    if (i == 0) b.addByte(0x54);
  }
  b.add([0, 0, 0, 0]); // notice
  b.addByte(0); // triplet feel
  b.add(List<int>.filled(4 + 5 * 8, 0)); // lyrics
  b.add([120, 0, 0, 0]); // tempo
  b.add([0, 0, 0, 0]); // key
  b.addByte(0); // octave
  b.add(List<int>.filled(64 * 12, 0));
  b.add([1, 0, 0, 0]); // measureCount
  b.add([tracks.length, 0, 0, 0]);
  b.add([0x03, 4, 4]); // 小节头
  for (final (count, tunings) in tracks) {
    b.addByte(0); // flags1
    b.addByte(4);
    b.add('Trak'.codeUnits);
    b.add(List<int>.filled(36, 0));
    b.add([count & 0xFF, (count >> 8) & 0xFF, 0, 0]);
    for (final t in tunings) {
      b.add([t & 0xFF, (t >> 8) & 0xFF, 0, 0]);
    }
    b.add(List<int>.filled(24, 0)); // port/channel/effectChannel/fretCount/capo/color
  }
  for (var t = 0; t < tracks.length; t++) {
    b.add([1, 0, 0, 0]); // beatCount
    b.add([0x00, 0x00, 0x40, 0x20, 0x01, 0x00]); // 一拍：1 弦空弦
  }
  return b.toBytes();
}

/// 最小 GP2（v2.21）：8 轨，第 0 轨声明 [stringCount] 弦、调弦高→低，
/// 一小节一拍（最低弦空弦）；其余轨是哑轨。
Uint8List gtp12Bytes({int stringCount = 6, List<int>? tunings}) {
  final b = BytesBuilder();
  final version = 'FICHIER GUITAR PRO v2.21'.codeUnits;
  b.addByte(version.length);
  b.add(version);
  b.add(List<int>.filled(30 - version.length, 0));
  void bsob(String s) {
    final raw = s.codeUnits;
    b.add([raw.length + 1, raw.length, ...raw]);
  }

  bsob('Tr');
  bsob('');
  bsob('');
  b.add([120, 0, 0, 0]); // tempo
  b.add([0, 0, 0, 0]); // tripletFeel
  b.add([0, 0, 0, 0]); // key
  for (var t = 0; t < 8; t++) {
    final count = t == 0 ? stringCount : 6;
    b.add([count & 0xFF, (count >> 8) & 0xFF, 0, 0]);
    for (var i = 0; i < count; i++) {
      final v = t == 0 ? (tunings ?? const [64, 59, 55, 50, 45, 40])[i] : 0;
      b.add([v & 0xFF, (v >> 8) & 0xFF, 0, 0]);
    }
  }
  b.add([1, 0, 0, 0]); // measureCount
  for (var t = 0; t < 8; t++) {
    b.add([25, 0, 0, 0]); // program
    b.add([24, 0, 0, 0]); // frets
    bsob(t == 0 ? 'Trk' : '');
    b.addByte(0); // solo
    b.add(List<int>.filled(16, 0));
    b.add([0, 0, 0, 0]); // offset
  }
  b.add(List<int>.filled(10, 0));
  b.addByte(4); // numerator
  b.addByte(4); // denominator
  b.add(List<int>.filled(6, 0));
  for (var t = 0; t < 8; t++) {
    b.add([0, 0, t == 0 ? 1 : 0, ...List<int>.filled(9, 0)]);
  }
  b.add(List<int>.filled(2, 0));
  b.addByte(0); // 小节 flags
  // 第 0 轨的一拍。
  b.add([0, 0, 0, 0]); // 拍头占位
  b.addByte(0); // 时值：四分
  b.addByte(0); // flags1
  b.addByte(0); // flags2
  b.addByte(0x01); // 弦位：bit 0 = 最低弦
  b.addByte(0); // 效果
  b.addByte(0); // 装饰音
  b.addByte(0); // 品位
  b.addByte(0); // 力度
  return b.toBytes();
}

/// 最小 GPX（zip 容器 + score.gpif）：一轨一小节一拍，声明调弦 [pitches]。
Uint8List gpxBytes(String pitches) {
  final xml = '''<?xml version="1.0" encoding="UTF-8"?>
<GPIF>
  <Score><Title><![CDATA[T]]></Title></Score>
  <MasterTrack>
    <Tracks>0</Tracks>
    <Automations>
      <Automation><Type>Tempo</Type><Value>90 2</Value></Automation>
    </Automations>
  </MasterTrack>
  <Tracks>
    <Track id="0">
      <Name><![CDATA[Steel]]></Name>
      <Properties>
        <Property name="Tuning"><Pitches>$pitches</Pitches></Property>
      </Properties>
    </Track>
  </Tracks>
  <MasterBars><MasterBar><Time>4/4</Time><Bars>0</Bars></MasterBar></MasterBars>
  <Bars><Bar id="0"><Voices>0</Voices></Bar></Bars>
  <Voices><Voice id="0"><Beats>0</Beats></Voice></Voices>
  <Beats><Beat id="0"><Rhythm ref="0" /><Notes>0</Notes></Beat></Beats>
  <Notes>
    <Note id="0">
      <Properties>
        <Property name="String"><String>0</String></Property>
        <Property name="Fret"><Fret>0</Fret></Property>
      </Properties>
    </Note>
  </Notes>
  <Rhythms><Rhythm id="0"><NoteValue>Quarter</NoteValue></Rhythm></Rhythms>
</GPIF>''';
  final archive = Archive()
    ..addFile(ArchiveFile.bytes('score.gpif', utf8.encode(xml)));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

class _FakeRasterizer implements PdfRasterizer {
  const _FakeRasterizer({this.firstPage});
  final String? firstPage;
  @override
  final double dpi = 200;
  @override
  Future<List<Uint8List>> renderPages(File pdf) async =>
      [Uint8List.fromList([1])];
  @override
  Future<String?> firstPageText(File pdf) async => firstPage;
}

/// 文字识别不可用（不引入平台通道）。
class _NoOcr implements OcrBackend {
  @override
  Future<bool> isAvailable() async => false;
  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;
  @override
  Future<String?> recognizePng(Uint8List png) async => null;
}

Uint8List _tinyPng() {
  final img = imgpkg.Image(width: 1, height: 1);
  return Uint8List.fromList(imgpkg.encodePng(img));
}

void main() {
  late Directory filesRoot; // 曲谱文件根（ScoreFiles）
  late Directory src; // 用户原文件目录
  late AppDatabase db;
  late ScoreRepository repo;

  setUp(() {
    filesRoot = Directory.systemTemp.createTempSync('sixstring-files');
    src = Directory.systemTemp.createTempSync('sixstring-src');
    db = AppDatabase(NativeDatabase.memory());
    repo = ScoreRepository(db, ScoreFiles(filesRoot),
        rasterizer: const _FakeRasterizer(), ocr: _NoOcr());
  });
  tearDown(() async {
    await db.close();
    filesRoot.deleteSync(recursive: true);
    src.deleteSync(recursive: true);
  });

  File file(String name, List<int> bytes) =>
      File(p.join(src.path, name))..writeAsBytesSync(bytes);

  /// 拒绝后不留任何东西：库无记录、文件目录无子项、用户原文件还在。
  Future<void> expectRejected(File f, String messagePart) async {
    await expectLater(
        repo.importScore(title: 'x', source: f),
        throwsA(isA<ScoreRejectedException>()
            .having((e) => e.message, 'message', contains(messagePart))));
    expect(await repo.listScores(), isEmpty, reason: '库无新增');
    expect(filesRoot.listSync(), isEmpty, reason: '文件目录无残留');
    expect(f.existsSync(), isTrue, reason: '用户原文件保留');
  }

  test('RC01-A 四 / 五 / 七 / 十二弦：拒绝并显示实际弦数', () async {
    for (final n in [4, 5, 7]) {
      final f = file('n$n.gp5',
          gp5Bytes(stringCount: n, tunings: const [64, 59, 55, 50, 45, 40, 35]));
      await expectRejected(f, '检测到 $n 弦曲谱，目前仅支持六弦吉他，未导入');
    }
    // 十二弦：按声明的弦数判断（gpif 声明 12 个音高）。
    await expectRejected(
        file('twelve.gpx', gpxBytes('40 45 50 55 59 64 40 45 50 55 59 64')),
        '检测到 12 弦曲谱，目前仅支持六弦吉他，未导入');
  });

  test('RC01-B 批量：成功 2、跳过 2，逐份给出原因，其余正常入库', () async {
    final files = [
      file('six.gp5', gp5Bytes()),
      file('seven.gp5', gp5Bytes(stringCount: 7)),
      file('six2.gp5', gp5Bytes(tunings: const [62, 57, 53, 50, 45, 38, 0])),
      file('five.gp5', gp5Bytes(stringCount: 5)),
    ];
    final errors = <String, String>{};
    final ok = await repo.importFiles(files, onProgress: (done, total, name, error) {
      if (error != null) errors[name] = error;
    });
    expect(ok, 2, reason: '跳过不计入成功');
    expect(errors.keys.toList(), ['seven', 'five']);
    expect(errors['seven'], '检测到 7 弦曲谱，目前仅支持六弦吉他，未导入');
    expect(errors['five'], '检测到 5 弦曲谱，目前仅支持六弦吉他，未导入');
    final titles = [for (final s in await repo.listScores()) s.title];
    expect(titles, containsAll(['six', 'six2']));
    expect(titles, hasLength(2));
  });

  test('RC01-C 六弦特殊调弦 / 六弦主轨加四弦伴奏 / 扩展名错标：正常导入', () async {
    final special = await repo.importScore(
        title: '特殊',
        source: file('special.gp5',
            gp5Bytes(tunings: const [62, 57, 53, 50, 45, 38, 0])));
    expect(special.tuning, 'D2,A2,D3,F3,A3,D4');

    final withAccompaniment = await repo.importScore(
        title: '主轨加伴奏',
        source: file('two.gp4', gp34Bytes(tracks: const [
          (6, [64, 59, 55, 50, 45, 40, 0]),
          (4, [43, 38, 33, 28, 0, 0, 0]),
        ])));
    expect(withAccompaniment.tuning, 'E2,A2,D3,G3,B3,E4',
        reason: '只判断实际导入的主轨');

    final mislabeled = await repo.importScore(
        title: '错标', source: file('actually-gp5.gtp', gp5Bytes()));
    expect(mislabeled.tuning, 'E2,A2,D3,G3,B3,E4');
    expect(await repo.listScores(), hasLength(3));
  });

  test('RC01-D 无调弦信息或只识别到五个音名的 PDF / 图片：不拒绝', () async {
    final scan = await repo.importScore(
        title: '扫描件', source: file('scan.pdf', [1, 2, 3]));
    expect(scan.tuning, isNull);
    final five = await ScoreRepository(db, ScoreFiles(filesRoot),
            rasterizer: const _FakeRasterizer(firstPage: 'Tuning: E A D G B'),
            ocr: _NoOcr())
        .importScore(title: '五音', source: file('five.pdf', [1, 2, 3]));
    expect(five.sourceType, 'pdf');
    final image = await repo.importScore(
        title: '图片', source: file('a.png', _tinyPng()));
    expect(image.sourceType, 'image');
    expect(await repo.listScores(), hasLength(3));
  });

  test('RC01-F 四个解析分支：六弦入库，非六弦拦截并清理', () async {
    final six = <String, (String, Uint8List)>{
      'gtp12': ('.gtp', gtp12Bytes()),
      'gp34': ('.gp4', gp34Bytes()),
      'gp5': ('.gp5', gp5Bytes()),
      'gpx': ('.gpx', gpxBytes('40 45 50 55 59 64')),
    };
    final seven = <String, (String, Uint8List)>{
      'gtp12': (
        '.gtp',
        gtp12Bytes(stringCount: 7, tunings: const [64, 59, 55, 50, 45, 40, 35])
      ),
      'gp34': ('.gp4', gp34Bytes(tracks: const [(7, [64, 59, 55, 50, 45, 40, 35])])),
      'gp5': ('.gp5', gp5Bytes(stringCount: 7)),
      'gpx': ('.gpx', gpxBytes('35 40 45 50 55 59 64')),
    };
    for (final flavor in six.keys) {
      final (ext, sixBytes) = six[flavor]!;
      final row = await repo.importScore(
          title: '$flavor 六弦', source: file('$flavor-6$ext', sixBytes));
      expect(row.tuning, 'E2,A2,D3,G3,B3,E4', reason: '$flavor 六弦');
      final before = (await repo.listScores()).length;
      await expectLater(
          repo.importScore(
              title: '$flavor 七弦',
              source: file('$flavor-7$ext', seven[flavor]!.$2)),
          throwsA(isA<ScoreRejectedException>()
              .having((e) => e.message, 'message', contains('7 弦'))),
          reason: '$flavor 七弦');
      expect((await repo.listScores()).length, before);
      expect(filesRoot.listSync().whereType<Directory>().length, before,
          reason: '$flavor 拒绝后无残留目录');
    }
  });

  test('声明六弦但调弦部分损坏：按解析失败拒绝，不说成别的乐器', () async {
    final f = file('broken.gp5',
        gp5Bytes(tunings: const [64, 59, 55, 50, 45, 0, 0]));
    await expectRejected(f, '调弦数据损坏');
    expect(
        () => repo.importScore(title: 'x', source: f),
        throwsA(isA<ScoreRejectedException>().having(
            (e) => e.message, 'message', isNot(contains('弦曲谱')))));
  });

  test('未识别到调弦（未声明弦数 / 调弦全空）：不拒绝', () async {
    final undeclared = await repo.importScore(
        title: '未声明', source: file('zero.gp5', gp5Bytes(stringCount: 0)));
    expect(undeclared.tuning, isEmpty);
    final allEmpty = await repo.importScore(
        title: '全空',
        source: file('empty.gp5',
            gp5Bytes(tunings: const [0, 0, 0, 0, 0, 0, 0])));
    expect(allEmpty.tuning, isEmpty);
  });

  test('reparseGtp：不支持的结果不覆盖旧数据', () async {
    final row = await repo.importScore(
        title: '六弦', source: file('ok.gp5', gp5Bytes()));
    final saved = File(repo.files.sourceFile(row.id, row.sourcePath).path)
      ..writeAsBytesSync(gp5Bytes(stringCount: 7));
    expect(await repo.reparseGtp(row.id), isNull);
    final after = await repo.getScore(row.id);
    expect(after!.tuning, 'E2,A2,D3,G3,B3,E4');
    expect(ScoreIr.fromJson(jsonDecode(after.irJson!) as Map<String, dynamic>)
        .stringCount, 6);
    expect(saved.existsSync(), isTrue);
  });
}
