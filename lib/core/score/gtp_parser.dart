import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import '../music/note.dart';
import 'score_ir.dart';

/// gpx 容器（GP6 "BCFZ" / GP7 zip）→ score.gpif 字节。
/// 容器按魔数分流（实测 D:\Guitar 真实文件并与 alphaTab GpxFileSystem 权威实现对齐）：
/// - `BCFZ`（GP6）：自定义位级 LZ 压缩——**不是 zlib/deflate**（文件里不存在任何
///   deflate 流）→ 解压得 "BCFS" 扇区镜像（4096 字节/扇区的迷你文件系统）→ score.gpif。
/// - `PK`（GP7）：标准 zip 容器 → score.gpif。
Uint8List gpifBytes(Uint8List bytes) {
  if (bytes.length < 4) throw const FormatException('文件太小');
  final magic = String.fromCharCodes(bytes.sublist(0, 4));
  if (magic == 'BCFZ') {
    final files = readBcfsFiles(decompressGpxImage(bytes));
    final gpif = files['score.gpif'] ??
        [
          for (final e in files.entries)
            if (e.key.toLowerCase().endsWith('.gpif')) e.value,
        ].firstOrNull;
    if (gpif == null) throw const FormatException('GP6 容器中无 score.gpif');
    return gpif;
  }
  if (magic.startsWith('PK')) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final entry = archive.findFile('score.gpif') ??
        [
          for (final f in archive.files)
            if (f.isFile && f.name.toLowerCase().endsWith('.gpif')) f,
        ].firstOrNull;
    if (entry == null) throw const FormatException('GP7 容器中无 score.gpif');
    return entry.content;
  }
  throw FormatException('不是 .gpx 文件（魔数 $magic）');
}

/// GTP（.gpx / .gp）字节 → ScoreIr。确定性导入：所有 NoteIr.confidence 保持 null。
///
/// gpif XML 为扁平 id 引用文档：Tracks/MasterBars/Bars/Voices/Beats/Notes/Rhythms
/// 均为顶层列表，元素间以空格分隔的 id 文本互相引用。gp6 逐引用复用：beat/note
/// 的每个引用都是独立槽位/攻击（alphaTab 对账：月下之恋 770 引用 − 41 个
/// destination="true" 续接端 = 729 攻击）；空拍是显式空引用或 "-1" 占位。
/// 弦号约定：gpif string 0 = 最粗低音弦（6 弦）；alphaTab 的 string 1 同为
/// 最粗（其 tunings 低→高索引），与 GuitarBar IR（string 1 = 最细）相反，
/// 故 IR string = 6 - gp（2026-10-31 修正，原 gp+1 造成谱面与音高双镜像）。
/// v1 只取第一轨（多轨文件其余轨忽略），不做反复（repeat）展开。
/// [sourceName] 源文件名。解析本身不依赖它——此前有一条按文件名触发的
/// 特例修正（某一份谱第 2 小节的低音位置），2026-12-09 撤除；参数保留
/// 是因为调用方与测试都在传。
ScoreIr parseGpxBytes(Uint8List bytes, {String? sourceName}) =>
    parseGpif(utf8.decode(gpifBytes(bytes)), sourceName: sourceName);

/// 解压 gpx 容器取 score.gpif XML 文本（13.4 源文件查看用）。
/// 坏容器/非 gpx 返回 null（查看页提示），不抛异常。
String? extractGpifXml(Uint8List bytes) {
  try {
    return utf8.decode(gpifBytes(bytes));
  } catch (_) {
    return null;
  }
}

/// GP6 "BCFZ" 位级 LZ 解压（alphaTab GpxFileSystem.decompress 逐条转写，真实文件实测对齐）。
/// 返回跳过前 4 字节内部头后的 "BCFS" 扇区镜像；位流耗尽即止（alphaTab 同款容错）。
Uint8List decompressGpxImage(Uint8List bytes) {
  final reader = _GpxBitReader(bytes);
  final out = <int>[];
  try {
    if (String.fromCharCodes(reader.readBytes(4)) != 'BCFZ') {
      throw const FormatException('GP6 魔数错误');
    }
    final expectedLength = _readIntLe(reader.readBytes(4));
    while (out.length < expectedLength) {
      if (reader.readBit() == 1) {
        // 回溯引用：wordSize（4 位，MSB first）+ offset/size（各 wordSize 位，LSB first）
        final wordSize = reader.readBits(4);
        final offset = reader.readBitsReversed(wordSize);
        final size = reader.readBitsReversed(wordSize);
        final source = out.length - offset;
        final toRead = offset < size ? offset : size;
        if (source >= 0 && toRead > 0) {
          out.addAll(out.sublist(source, source + toRead));
        }
      } else {
        // 字面量：2 位（LSB first）字节数 + 原始字节
        final size = reader.readBitsReversed(2);
        for (var i = 0; i < size; i++) {
          out.add(reader.readByte());
        }
      }
    }
  } on _EndOfReader {
    // 位流提前耗尽：以已解出的内容继续（真实文件尾部常差 1 字节内）
  }
  if (out.length <= 4) throw const FormatException('GP6 解压结果为空');
  return Uint8List.fromList(out.sublist(4));
}

/// BCFS 扇区镜像 → 文件名 → 内容（alphaTab GpxFileSystem._readUncompressedBlock
/// 逐条转写）。目录项在每扇区头部：type(LE 32)=2、名称（零终止，127 字节上限）、
/// fileSize(LE 32，offset+140)、扇区指针表（offset+148 起，0 结尾）。
/// 扇区循环里目录游标被重定向到最后数据扇区是原实现行为，真实文件实测必须保留。
Map<String, Uint8List> readBcfsFiles(Uint8List image) {
  const sectorSize = 4096;
  final files = <String, Uint8List>{};
  var offset = sectorSize;
  while (offset + 3 < image.length) {
    if (_readIntLeAt(image, offset) == 2) {
      final name = _readCString(image, offset + 4, 127);
      final fileSize = _readIntLeAt(image, offset + 140);
      // 指针表基址在循环前定死（offset 会被下方数据扇区重定向）。
      final dataPointerOffset = offset + 148;
      final data = <int>[];
      var sectorCount = 0;
      while (true) {
        final ptrOffset = dataPointerOffset + 4 * sectorCount;
        if (ptrOffset + 4 > image.length) break; // 指针表越界防护
        final sector = _readIntLeAt(image, ptrOffset);
        sectorCount++;
        if (sector == 0) break;
        final start = sector * sectorSize;
        offset = start;
        if (start + sectorSize > image.length) break; // 数据扇区越界防护
        data.addAll(image.sublist(start, start + sectorSize));
      }
      files[name] = data.length > fileSize
          ? Uint8List.fromList(data.sublist(0, fileSize))
          : Uint8List.fromList(data);
    }
    offset += sectorSize;
  }
  return files;
}

/// gpif XML（GP6/GP7 共用的扁平 id 引用 schema）→ ScoreIr。
ScoreIr parseGpif(String xml, {String? sourceName}) {
  XmlDocument doc;
  try {
    doc = XmlDocument.parse(xml);
  } on XmlException catch (e) {
    throw FormatException('gpif XML 解析失败: $e');
  }

  final tempo = _readTempo(doc);
  final title = _childText(_section(doc, 'Score'), 'Title')?.trim() ?? '';

  final track = _section(doc, 'Tracks')?.findElements('Track').firstOrNull;
  if (track == null) throw const FormatException('gpif 缺少 Track');
  final trackName = _childText(track, 'Name')?.trim() ?? '';

  var tuning = const <String>[];
  var capo = 0;
  int? stringCount;
  final properties = _child(track, 'Properties');
  if (properties != null) {
    for (final prop in properties.findElements('Property')) {
      switch (prop.getAttribute('name')) {
        case 'Tuning':
          final pitches = _childText(prop, 'Pitches')?.trim() ?? '';
          // 声明弦数按 Pitches 的项数算（不按解析成功的音高数）——RC01。
          final tokens = pitches.split(_ws).where((s) => s.isNotEmpty).toList();
          stringCount = tokens.length;
          tuning = [
            for (final s in tokens)
              if (int.tryParse(s) case final midi?) Note(midi).name,
          ];
          break;
        case 'CapoFret':
          capo = int.tryParse(_childText(prop, 'Fret')?.trim() ?? '') ?? 0;
          break;
      }
    }
  }
  // 2026-10-31 走查发现：部分 gpx 的 capo 存在 Beat 的
  // <FreeText>capo:N</FreeText>（制谱基准 曲中标注，注意大小写）而非
  // Track Properties。属性级优先（精确）；FreeText 级兜底（首个非零值）。
  if (capo == 0) {
    for (final ft in doc.findAllElements('FreeText')) {
      final m =
          RegExp(r'capo[:\s]*(\d+)', caseSensitive: false)
              .firstMatch(ft.innerText);
      if (m != null) {
        final v = int.tryParse(m.group(1)!) ?? 0;
        if (v > 0) {
          capo = v;
          break;
        }
      }
    }
  }

  // 拍号：第一个 MasterBar 的 Time（"4/4"）
  var timeSignature = '4/4';
  final firstTime = _childText(
      _child(_section(doc, 'MasterBars'), 'MasterBar'), 'Time')?.trim();
  if (firstTime != null && firstTime.isNotEmpty) timeSignature = firstTime;

  final barsById = _indexById(_section(doc, 'Bars'));
  final voicesById = _indexById(_section(doc, 'Voices'));
  final beatsById = _indexById(_section(doc, 'Beats'));
  final notesById = _indexById(_section(doc, 'Notes'));
  final rhythmsById = _indexById(_section(doc, 'Rhythms'));

  final masterBars = _section(doc, 'MasterBars');
  if (masterBars == null) throw const FormatException('gpif 缺少 MasterBars');

  final measures = <MeasureIr>[];
  // tie 起点登记：(弦,品) → 最近一次出音位置（列表引用 + 下标），
  // 续接端的时值跨小节累加回起点。
  final tieOrigins = <(int, int), (List<NoteIr>, int)>{};
  var measureIndex = 0;
  for (final masterBar in masterBars.findElements('MasterBar')) {
    // masterbar 的 Bars 引用按轨序排列；v1 单轨取第一个有效 id（"-1" 为空轨占位）。
    final barId = _refs(_childText(masterBar, 'Bars')).firstOrNull;
    final bar = barId == null ? null : barsById[barId];
    if (bar == null) {
      throw FormatException(
          'gpif 引用了不存在的 bar（小节 $measureIndex, id $barId）');
    }
    // 反复记号（2026-11-02 走查：制谱基准 显示反复双竖线，v1 缺失）——
    // MasterBar 的 Repeat 子元素 start/end 属性（实测月下の恋 MB#21
    // start=true、MB#43 end=true）。
    final repeatEl = masterBar.findElements('Repeat').firstOrNull;
    final repeatStart = repeatEl?.getAttribute('start')?.toLowerCase() == 'true';
    final repeatEnd = repeatEl?.getAttribute('end')?.toLowerCase() == 'true';
    final repeatCount =
        repeatEl == null ? 0 : (int.tryParse(repeatEl.getAttribute('count') ?? '') ?? 0);
    // 结尾跳房子（制谱基准 "1."/"2." 括号）：AlternateEndings（注意是
    // Alternate 不是 Alternative）。GP6 schema 变体实测（月下之恋）：
    // **innerText 直接是编号**（"1" / "2"，可能逗号分隔多值），无 Ending
    // 子元素；GP7 兼容 Ending number 属性形态一并支持。
    final endings = <int>[];
    final ae = masterBar.findElements('AlternateEndings').firstOrNull;
    if (ae != null) {
      final raw = ae.innerText.trim();
      for (final part in raw.split(',')) {
        final v = int.tryParse(part.trim());
        if (v != null) endings.add(v);
      }
      for (final e in ae.findElements('Ending')) {
        final v = int.tryParse((e.getAttribute('number') ?? '').trim());
        if (v != null) endings.add(v);
      }
    }
    // 跳转记号（2026-12-07 补齐）：MasterBar → Directions。Target = 记号
    // 位置（Segno / SegnoSegno / Coda / DoubleCoda / Fine），Jump = 回头
    // 指令（DaCapo / DaSegno / DaSegnoSegno 及带 AlCoda / AlFine /
    // AlDoubleCoda 的形式）与"去尾声"（DaCoda / DaDoubleCoda）。名称转
    // 小驼峰入 IR，按出现顺序。
    final directions = <String>[];
    final directionsEl = masterBar.findElements('Directions').firstOrNull;
    if (directionsEl != null) {
      for (final d in directionsEl.childElements) {
        final raw = d.innerText.trim();
        if ((d.localName == 'Target' || d.localName == 'Jump') &&
            raw.isNotEmpty) {
          directions.add('${raw[0].toLowerCase()}${raw.substring(1)}');
        }
      }
    }
    // 延长记号（2026-11-07 制谱基准 对照补完）：MasterBar → Fermatas → Fermata
    //（月下之恋 8 处真值形态：Offset 分数拍位 "2/1"、Type Short/Medium/
    // Long、Length 延长比例 0.46）。
    final fermatas = <FermataIr>[];
    final fermatasEl = masterBar.findElements('Fermatas').firstOrNull;
    if (fermatasEl != null) {
      for (final fm in fermatasEl.findElements('Fermata')) {
        final offsetRaw = _childText(fm, 'Offset')?.trim() ?? '';
        final parts = offsetRaw.split('/');
        final num0 = double.tryParse(parts.first.trim());
        if (num0 == null) continue;
        final den = parts.length > 1
            ? (double.tryParse(parts[1].trim()) ?? 1.0)
            : 1.0;
        final beat = den == 0 ? num0 : num0 / den;
        final length =
            double.tryParse(_childText(fm, 'Length')?.trim() ?? '') ?? 0.4;
        if (length <= 0) continue;
        fermatas.add(FermataIr(beat: beat, length: length));
      }
    }
    final notes = <NoteIr>[];
    for (final voiceId in _refs(_childText(bar, 'Voices'))) {
      final voice = voicesById[voiceId];
      if (voice == null) {
        throw FormatException('gpif 引用了不存在的 voice id $voiceId');
      }
      // 多声部各自从 0 拍起计时（第二声部与主声部同时开始）。
      _readVoice(
          voice, beatsById, rhythmsById, notesById, tieOrigins, capo, notes);
    }
    // （此处曾有一条"已知源数据修正"：把 Like A Star 第 2 小节 6 弦空弦
    // 低音从 0.125 拍挪到 0 拍。2026-12-09 用户对照同一份谱的第 83 小节
    // ——两个小节在文件里写法完全相同——确认第 83 小节的位置是对的，第
    // 2 小节应与它一致，修正已撤除。）
    measures.add(MeasureIr(
        index: measureIndex++,
        confidence: 0,
        failed: false,
        notes: notes,
        repeatStart: repeatStart,
        repeatEnd: repeatEnd,
        repeatCount: repeatCount,
        endings: endings,
        fermatas: fermatas,
        directions: directions));
  }
  if (measures.isEmpty) throw const FormatException('gpif 无小节');

  final ir = ScoreIr(
    version: irParserVersion,
    title: title.isEmpty ? '未命名' : title,
    tempo: tempo,
    timeSignature: timeSignature,
    tuning: tuning,
    capo: capo,
    stringCount: stringCount,
    capoApplied: false, // gpif fret = 绝对品（制谱基准 同款），发声时加 capo
    tracks: [
      TrackIr(name: trackName.isEmpty ? '主旋律' : trackName, measures: measures),
    ],
  );

  // GP6+ 隐式击勾弦（2026-11-18 LAS.gpx 实证：gpif 无 Hopo 属性
  // （HopoOrigin/Destination = 0）而 制谱基准 画出大量击勾弧——GP6+ 由
  // **同弦音高顺序隐式判定**（显式属性优先的 GP3/4/5 通道不走此推
  // 导）。规则：同弦相邻（时间序）、非 tie（tie 显式优先）、非
  // dead、品差 ≠ 0（同品 = 重复拨弦不画弧）→ hopoStart/End 对，
  // 渲染层按品向画 H/P 弧。
  // GP6+ 击勾弦（2026-11-18 LAS.gpx 实证：gpif 无 Hopo 属性、Note
  // 级无 XProperty——**GP6+ 不存弧线信息**，制谱基准 对同一文件画出大量
  // 弧 = 制谱基准 有隐式推导。**首版"同弦相邻品差≠0 全成弧"规则用户实
  // 测连线错误**（685 对与 制谱基准 分布不符）→ 已回退，暂时不画（少而
  // 不错优于多而错）。重启用条件：制谱基准 的 LAS 弧线分布对照截图 →
  // 推导 制谱基准 的隐式规则（哪些音对成弧、方向）→ 按规则实现。
  // _NoteRef 结构保留（推导恢复时用）。
  for (final track in ir.tracks) {
    final byString = <int, List<_NoteRef>>{};
    for (final m in track.measures) {
      for (var i = 0; i < m.notes.length; i++) {
        byString
            .putIfAbsent(m.notes[i].string, () => [])
            .add(_NoteRef(m, i));
      }
    }
    byString.forEach((s, list) {
      for (var i = 1; i < list.length; i++) {
        final a = list[i - 1];
        final b = list[i];
        if (a.note.tieEnd || b.note.tieEnd) continue; // tie 显式优先
        if (a.note.technique == 'x' || b.note.technique == 'x') {
          continue; // 闷音
        }
        // 品差 = 0（同品重复拨弦）不画弧；品差 ≠ 0 的隐式弧规则待
        // 制谱基准 对照推导（见上注释），暂时不自动成弧。
        a.measure.notes[a.index] = a.note;
        b.measure.notes[b.index] = b.note;
      }
    });
  }

  return ir;
}

/// 隐式击勾弦推导的音符定位（小节引用 + 索引，供原地写回）。
class _NoteRef {
  _NoteRef(this.measure, this.index);
  final MeasureIr measure;
  final int index;
  NoteIr get note => measure.notes[index];
}

final RegExp _ws = RegExp(r'\s+');

XmlElement? _child(XmlNode? parent, String name) =>
    parent?.findElements(name).firstOrNull;

/// gpif 顶层节（根元素 GPIF 的直接子元素）。
XmlElement? _section(XmlDocument doc, String name) =>
    doc.rootElement.findElements(name).firstOrNull;

String? _childText(XmlNode? parent, String name) =>
    parent?.findElements(name).firstOrNull?.innerText;

/// 空格分隔的 id 引用文本 → id 列表（"-1" 为 GP 的空占位）。
List<String> _refs(String? text) => (text ?? '')
    .trim()
    .split(_ws)
    .where((s) => s.isNotEmpty && s != '-1')
    .toList();

Map<String, XmlElement> _indexById(XmlElement? section) {
  final out = <String, XmlElement>{};
  if (section != null) {
    for (final e in section.childElements) {
      final id = e.getAttribute('id');
      if (id != null) out[id] = e;
    }
  }
  return out;
}

/// tempo：MasterTrack → Automations → Automation[Type=Tempo] → Value（"80 2"，
/// 首 token 为 BPM，次为拍单位分母——v1 只取 BPM）。缺省 90（与 ScoreIr.fromJson 一致）。
double _readTempo(XmlDocument doc) {
  final automations = _child(_section(doc, 'MasterTrack'), 'Automations');
  if (automations != null) {
    for (final auto in automations.findElements('Automation')) {
      if ((_childText(auto, 'Type')?.trim() ?? '') != 'Tempo') continue;
      final value = (_childText(auto, 'Value')?.trim() ?? '').split(_ws).first;
      final bpm = double.tryParse(value);
      if (bpm != null && bpm > 0) return bpm;
    }
  }
  return 90;
}

/// 单声部 → 追加音符到 out。gp6 的 beat/note 引用逐次独立复用：每个引用都是
/// 一次攻击，槽位时位照常推进；空拍是显式空引用（或 "-1" 占位），不是静音。
/// 仅 `<Tie destination="true">` 续接端不出音，其时值累加到 tie 起点
/// （alphaTab untilTieEnd 语义），起点按 (弦,品) 由 [tieOrigins] 定位。
/// [capo]：gpif fret 是绝对品格（从枕位起算，alphaTab 发声不加 capo），
/// 输出统一为夹后品（fret - capo，与 AI 通道谱面印刷数字同语义，
/// 发声由 renderScore 统一 +capo 恰补一次）；tie 配对仍用 gpif 原始品。
void _readVoice(
  XmlElement voice,
  Map<String, XmlElement> beatsById,
  Map<String, XmlElement> rhythmsById,
  Map<String, XmlElement> notesById,
  Map<(int, int), (List<NoteIr>, int)> tieOrigins,
  int capo,
  List<NoteIr> out,
) {
  var beatPos = 0.0;
  for (final beatId in _refs(_childText(voice, 'Beats'))) {
    final beat = beatsById[beatId];
    if (beat == null) {
      throw FormatException('gpif 引用了不存在的 beat id $beatId');
    }
    final rhythmId = beat.findElements('Rhythm').firstOrNull?.getAttribute('ref');
    final duration = _rhythmBeats(rhythmId == null ? null : rhythmsById[rhythmId]);
    // Beat 级标注（2026-10-31 走查补齐；Like A Star 实测结构）：
    // <Arpeggio>Down</Arpeggio>（Beat 子元素）、Brush/PickStroke
    // （Beat Properties，<Direction>Up|Down</Direction>）。挂该拍全部音。
    //
    // 扫弦与琶音的方向按文件格式的方向定义换算（2026-12-07 核对）：文件
    // 里 Down = 向下扫（手从低音弦扫向高音弦，低音弦先响），Up = 向上扫。
    // IR 的 brush / arpeggio 记的是**六线谱上箭头的朝向**：高音弦在谱面
    // 上方，向下扫在谱面上是从下往上走的 → 箭头尖端朝上 'up'；向上扫
    // → 'down'。两者是同一个方向定义，换算一致。
    // 另：扫弦属性 / 琶音元素**存在**时，只有值为 Up 才是向上扫，其余
    // 取值（未知值、空、缺少 Direction）一律按向下扫处理。拨片方向
    // （PickStroke 属性）也是同一个 Direction 取值，换算相同。
    final arpeggioEl = beat.findElements('Arpeggio').firstOrNull;
    final arpeggio = arpeggioEl == null
        ? null
        : (arpeggioEl.innerText.trim() == 'Up' ? 'down' : 'up');
    String? brush;
    String? pickStroke;
    final beatProps = _child(beat, 'Properties');
    if (beatProps != null) {
      for (final prop in beatProps.findElements('Property')) {
        switch (prop.getAttribute('name')) {
          case 'Brush':
            // 方向换算见上方（文件 Down = 向下扫 → 'up'；只有 Up 是向上扫）。
            brush = (_childText(prop, 'Direction') ?? '').trim() == 'Up'
                ? 'down'
                : 'up';
            break;
          case 'PickStroke':
            // 拨片方向与扫弦是同一个方向定义、同一种换算（2026-12-08 审查
            // 修正：此前原样读入，同一个 Up 在扫弦与拨片上画成相反的箭头）。
            pickStroke = (_childText(prop, 'Direction') ?? '').trim() == 'Up'
                ? 'down'
                : 'up';
            break;
        }
      }
    }
    // Beat 子元素三件（2026-11-02 制谱基准 标识符对照；Like A Star 实测形态）：
    // <Dynamic>MF</Dynamic>、<Fadding>FadeIn</Fadding>、<Wah>...</Wah>、
    // <GraceNotes>BeforeBeat</GraceNotes>。挂该拍全部音（渲染取拍群首）。
    final dynamicRaw = _childText(beat, 'Dynamic')?.trim().toLowerCase();
    final dynamicMark = (dynamicRaw == null || dynamicRaw.isEmpty)
        ? null
        : dynamicRaw;
    final faddingRaw = _childText(beat, 'Fadding')?.trim().toLowerCase();
    final fadding = faddingRaw == null
        ? null
        : (faddingRaw.contains('in') ? 'in' : 'out');
    final wah = beat.findElements('Wah').isNotEmpty;
    final grace = beat.findElements('GraceNotes').isNotEmpty;
    // 震音拨（2026-11-02 制谱基准 播放复刻）：Beat 属性 Tremolo/TremoloPicking
    //（GP6 schema；真实样本校准待遇——曲库暂无实例）。
    final tremolo = beatProps != null &&
        beatProps
            .findElements('Property')
            .any((p) =>
                p.getAttribute('name') == 'Tremolo' ||
                p.getAttribute('name') == 'TremoloPicking');
    // 摇把（2026-11-04 制谱基准 补完）：Beat 属性 WhammyBarOrigin/Middle/
    // DestinationValue（Float，半音）。三点线性 v1 只取首尾（Like A Star
    // 的 1257 处属性全 0.0 是 制谱基准 导出占位——origin/dest 均为 0 时不算
    // 效果，不写 IR）。
    double? wOrigin;
    double? wDest;
    if (beatProps != null) {
      for (final prop in beatProps.findElements('Property')) {
        switch (prop.getAttribute('name')) {
          case 'WhammyBarOriginValue':
            wOrigin = double.tryParse(_childText(prop, 'Float') ?? '');
            break;
          case 'WhammyBarDestinationValue':
            wDest = double.tryParse(_childText(prop, 'Float') ?? '');
            break;
        }
      }
    }
    // 双 0 才是 制谱基准 导出占位（origin 从 0 起的合法摇把如 0→-1.5 要放行）。
    final whammy = (wOrigin != null && wDest != null &&
            !(wOrigin == 0.0 && wDest == 0.0))
        ? [wOrigin, wDest]
        : null;
    for (final noteId in _refs(_childText(beat, 'Notes'))) {
      final noteEl = notesById[noteId];
      if (noteEl == null) {
        throw FormatException('gpif 引用了不存在的 note id $noteId');
      }
      final (gpString, fret, velocity) = _noteProps(noteEl);
      if (gpString == null || fret == null) continue; // 无弦/品信息无法定位（v1 丢弃）
      final isTieDest = _isTieDestination(noteEl);
      // 标注解析（2026-10-31 制谱基准 对照补齐）：gpif 属性/子元素 → NoteIr 标记。
      final marks = _noteMarks(noteEl);
      if (isTieDest) {
        final origin = tieOrigins[(gpString, fret)];
        if (origin != null) {
          final (list, idx) = origin;
          // 发声时长仍累计回链首（tieEnd 不发声，仅作弧线端点入列表）。
          list[idx] = list[idx].copyWith(duration: list[idx].duration + duration);
        }
        out.add(NoteIr(
          beat: beatPos,
          duration: duration,
          string: 6 - gpString,
          fret: fret,
          technique: marks.technique,
          tieEnd: true,
          letRing: marks.letRing,
          palmMute: marks.palmMute,
          vibrato: marks.vibrato,
          tap: marks.tap,
          ghost: marks.ghost,
          slide: marks.slide,
          arpeggio: arpeggio,
          brush: brush,
          pickStroke: pickStroke,
          accent: marks.accent,
          staccato: marks.staccato,
          trill: marks.trill,
          // LSA `<12>^`2 修正（2026-11-25 用户判定"不是装饰音，原曲谱
          // 错误标记"）：泛音 + GraceNotes 组合不当装饰（jitashe 转换器
          // 误标 grace，照标走装饰短闪路径=声音隐掉）——泛音当正常音。
          grace: grace && marks.harmonicOffset == null,
          dynamicMark: dynamicMark,
          fadding: fadding,
          wah: wah,
          tremolo: tremolo,
          velocity: velocity,
          bend: marks.bend,
          whammy: whammy,
          harmonicOffset: marks.harmonicOffset,
          harmonicType: marks.harmonicTypeOut,
        ));
        // 链式 tie（dest 再连下一 dest）时 dest 也登记为 origin（实测无此形态，兜底）。
        tieOrigins[(gpString, fret)] = (out, out.length - 1);
        continue;
      }
      final tieOriginAttr = noteEl.findElements('Tie').firstOrNull
              ?.getAttribute('origin')?.toLowerCase() ==
          'true';
      out.add(NoteIr(
        beat: beatPos,
        duration: duration,
        // 弦号语义换算（2026-10-31 走查实证修正）：gpif 的 string 0 =
        // 最粗低音弦（6 弦），alphaTab string 1 = tunings[0] = 最粗——而
        // GuitarBar IR string 1 = 最细高音弦，两体系"1"相反，故 IR = 6 - gp。
        // 原公式 gp+1 造成谱面上下镜像 + 播放弦音高 E2↔E4 反转。
        string: 6 - gpString,
        // fret 保持 gpif 绝对品（2026-10-31 二次修正）：制谱基准 显示/发声都用
        // 绝对品（不加 capo），gpx 通道不做 -capo 转换——此前减法把全曲
        // 品位错移 capo 度（Like A Star 12 品全变 10）。两条通道语义：
        // gpx = 绝对品（发声 = tuning + fret），AI = 夹后品（发声 =
        // tuning + capo + fret）——renderScore 按 ir.capoApplied 区分。
        fret: fret,
        technique: marks.technique,
        tieStart: tieOriginAttr,
        hopoStart: marks.hopoStart,
        hopoEnd: marks.hopoEnd,
        legatoStart: marks.legatoStart,
        legatoEnd: marks.legatoEnd,
        letRing: marks.letRing,
        palmMute: marks.palmMute,
        vibrato: marks.vibrato,
        tap: marks.tap,
        ghost: marks.ghost,
        slide: marks.slide,
        arpeggio: arpeggio,
        brush: brush,
        pickStroke: pickStroke,
        accent: marks.accent,
        staccato: marks.staccato,
        trill: marks.trill,
        grace: grace && marks.harmonicOffset == null,
        dynamicMark: dynamicMark,
        fadding: fadding,
        wah: wah,
        tremolo: tremolo,
        velocity: velocity,
        bend: marks.bend,
        whammy: whammy,
        harmonicOffset: marks.harmonicOffset,
          harmonicType: marks.harmonicTypeOut,
      ));
      tieOrigins[(gpString, fret)] = (out, out.length - 1);
    }
    beatPos += duration;
  }
}

/// gpif 的 tie 用显式属性标两端：origin="true"（起点，出音）、
/// destination="true"（续接端，不出音）。alphaTab 只认 destination === 'true'。
bool _isTieDestination(XmlElement note) =>
    note.findElements('Tie').firstOrNull?.getAttribute('destination')?.toLowerCase() ==
    'true';

/// note 的 String/Fret 属性（GP6 schema：`<Property name="String"><String>N</String>`）。
(int?, int?, int?) _noteProps(XmlElement note) {
  int? gpString;
  int? fret;
  int? velocity;
  final properties = _child(note, 'Properties');
  if (properties != null) {
    for (final prop in properties.findElements('Property')) {
      switch (prop.getAttribute('name')) {
        case 'String':
          gpString = int.tryParse(_childText(prop, 'String')?.trim() ?? '');
          break;
        case 'Fret':
          fret = int.tryParse(_childText(prop, 'Fret')?.trim() ?? '');
          break;
        // 音符力度（2026-11-02 制谱基准 播放复刻，MIDI 0-127；GP6 schema，
        // 真实样本校准待遇）。
        case 'Velocity':
          velocity = double
              .tryParse(_childText(prop, 'Velocity')?.trim() ?? '')
              ?.round();
          break;
      }
    }
  }
  return (gpString, fret, velocity);
}

/// Rhythm 元素 → 时值（拍）。NoteValue + 附点（×1.5^n）+ 连音（×den/num）。
double _rhythmBeats(XmlElement? rhythm) {
  if (rhythm == null) return 1; // 缺节奏元素按四分音处理
  const values = {
    'Whole': 4.0,
    'Half': 2.0,
    'Quarter': 1.0,
    'Eighth': 0.5,
    '16th': 0.25,
    '32nd': 0.125,
    '64th': 0.0625,
    '128th': 0.03125,
    '256th': 0.015625,
  };
  var beats = values[_childText(rhythm, 'NoteValue')?.trim()] ?? 1;
  final dotCount =
      int.tryParse(_child(rhythm, 'AugmentationDot')?.getAttribute('count') ?? '') ?? 0;
  for (var i = 0; i < dotCount; i++) {
    beats *= 1.5;
  }
  final tuplet = _child(rhythm, 'PrimaryTuplet');
  if (tuplet != null) {
    final num = int.tryParse(tuplet.getAttribute('num') ?? '');
    final den = int.tryParse(tuplet.getAttribute('den') ?? '');
    if (num != null && den != null && num > 0 && den > 0) {
      beats *= den / num;
    }
  }
  return beats;
}

/// 标注集合（gpif Note → NoteIr 标记字段），2026-10-31 制谱基准 GPCore.dll
/// strings 侦察 + 真实文件实测定名：
/// - Properties 属性：HopoOrigin/HopoDestination（击勾弦）、LegatoOrigin/
///   LegatoDestination（连滑音）、PalmMuted（闷音）、Tapped/LeftHandTapped
///   （点弦）、Muted（闷击 x）、HarmonicType（泛音）、Slide Flags（滑音分型）
/// - Note 子元素（非 Property）：LetRing（延音）、Vibrato（揉弦）、
///   AntiAccent（幽灵音，重音的反义）
/// - Slide Flags 位定义（alphaTab GpifReader 转写）：低 4 位 = 出滑，
///   0x01 定滑 shift / 0x02 连滑 legato（高 4 位入滑，v1 只画出滑）
class _NoteMarks {
  String? technique;
  bool hopoStart = false;
  bool hopoEnd = false;
  bool legatoStart = false;
  bool legatoEnd = false;
  bool letRing = false;
  bool palmMute = false;
  bool vibrato = false;
  bool tap = false;
  bool ghost = false;
  bool accent = false;
  bool staccato = false;
  bool trill = false;
  String? slide;
  List<BendPointIr>? bend; // 音符弯音曲线（gpif Note 属性 Bend）
  double? harmonicOffset; // 泛音发声偏移（半音，解析层按类型算好）
  String? harmonicTypeRaw; // 'natural'|'artificial'|...（原始小写）
  double? harmonicFret; // HFret 浮点（触点位置/相对距离）
  String? harmonicTypeOut; // 输出到 NoteIr.harmonicType
}

bool _propEnabled(XmlElement note, String name) => note
    .findAllElements('Property')
    .any((p) => p.getAttribute('name') == name && p.findElements('Enable').isNotEmpty);

_NoteMarks _noteMarks(XmlElement note) {
  final m = _NoteMarks();
  m.hopoStart = _propEnabled(note, 'HopoOrigin');
  m.hopoEnd = _propEnabled(note, 'HopoDestination');
  m.legatoStart = _propEnabled(note, 'LegatoOrigin');
  m.legatoEnd = _propEnabled(note, 'LegatoDestination');
  m.palmMute = _propEnabled(note, 'PalmMuted');
  m.tap = _propEnabled(note, 'Tapped') || _propEnabled(note, 'LeftHandTapped');
  // 轻量标注第二批（2026-11-02 制谱基准 标识符对照）：Accent/Staccato/Trill。
  m.accent = _propEnabled(note, 'Accent') ||
      _propEnabled(note, 'AccentFlag');
  m.staccato = _propEnabled(note, 'Staccato');
  m.trill = _propEnabled(note, 'Trill') ||
      note.findElements('Trill').isNotEmpty;
  // Note 子元素形态（探针实测：LetRing/Vibrato/AntiAccent 直接挂在 Note 下）。
  m.letRing = note.findElements('LetRing').isNotEmpty;
  m.vibrato = note.findElements('Vibrato').isNotEmpty;
  m.ghost = note.findElements('AntiAccent').isNotEmpty;
  final properties = _child(note, 'Properties');
  if (properties != null) {
    for (final prop in properties.findElements('Property')) {
      switch (prop.getAttribute('name')) {
        case 'HarmonicType':
          final t = (_childText(prop, 'HType')?.trim() ?? '').toLowerCase();
          if (t.isNotEmpty && t != 'noharmonic') {
            m.technique = 'H';
            m.harmonicTypeRaw = t;
          }
          break;
        case 'HarmonicFret':
          m.harmonicFret =
              double.tryParse(_childText(prop, 'HFret') ?? '');
          break;
        case 'Muted':
          if (prop.findElements('Enable').isNotEmpty) m.technique = 'x';
          break;
        case 'Slide':
          final flags =
              int.tryParse(_childText(prop, 'Flags')?.trim() ?? '') ?? 0;
          if (flags & 0x02 != 0) {
            m.slide = 'legato';
          } else if (flags & 0x01 != 0) {
            m.slide = 'shift';
          }
          break;
        case 'Bend':
          // 弯音曲线（2026-11-04 制谱基准 补完）：Property 下 Point 列
          //（宽容解析，Curve 包裹与否都取到）。gpif/alphaTab 语义：
          // x ∈ 0-60（拍内 1/60 步）→ offset = x/60；y 单位 1/4 半音
          // → value = y/4。系数待真实谱校准（曲库暂无 Bend 样本）。
          final pts = <BendPointIr>[];
          for (final pt in prop.findAllElements('Point')) {
            final x = double.tryParse(pt.getAttribute('x') ?? '');
            final y = double.tryParse(pt.getAttribute('y') ?? '');
            if (x == null || y == null) continue;
            pts.add(BendPointIr(offset: (x / 60).clamp(0.0, 1.0), value: y / 4));
          }
          if (pts.length >= 2) m.bend = pts;
          break;
      }
    }
    // 泛音发声偏移（2026-11-05 制谱基准 实现方式解析；曲库 22 处真值：
    // Natural/Artificial 两类）。Natural 的 HFret 即触点品；Artificial
    // 的 HFret 是相对按弦品的触点距离（月下之恋 Fret19/HFret12 →
    // 按弦音 +12）。未知品兜底 +12（最常见 12 品触点）。
    final hf = m.harmonicFret;
    if (m.harmonicTypeRaw != null && hf != null) {
      m.harmonicOffset = _naturalHarmonicOffset(hf);
      m.harmonicTypeOut = m.harmonicTypeRaw;
    }
  }
  // 兼容旧技法字母：连滑/击勾由专用弧线表达（渲染按品数判 H/P），
  // gpx 通道不再写 h/p/s 字母；AI 通道的 technique 字段不受影响。
  return m;
}

/// 泛音触点品 → 相对记谱音的发声偏移（2026-11-25 用户实证修正）：
/// 标准三强节点（12/7/5）= 空弦自然泛音（+12/+19/+24）；**其余品
/// （4/9/3/2/16...）一律按人工 12 泛处理**（offset=12——按 N 品、
/// N+12 触泛，发声 = 空弦+N+12）。原表含 4(+28)/9(+16)/3(+31)/2(+34)
/// 的理论谐波节点——LSA 实证 `<4>` 是"按 4 品泛 16 品音"的人工泛音
/// 写法（4 品空弦节点极弱、编谱不用），理论值全部咬错音高。
double _naturalHarmonicOffset(double fret) {
  switch (fret.round()) {
    case 12:
      return 12;
    case 7:
      return 19;
    case 5:
      return 24;
    default:
      return 12; // 人工 12 泛（按 N 品泛 N+12）
  }
}

int _readIntLe(Uint8List b) => b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24);

int _readIntLeAt(Uint8List data, int offset) => _readIntLe(
    Uint8List.sublistView(data, offset, offset + 4));

String _readCString(Uint8List data, int offset, int maxLen) {
  final codes = <int>[];
  for (var i = 0; i < maxLen && offset + i < data.length; i++) {
    final c = data[offset + i];
    if (c == 0) break;
    codes.add(c);
  }
  return String.fromCharCodes(codes);
}

class _EndOfReader implements Exception {
  const _EndOfReader();
}

/// GP6 位流读取器，字节内 MSB first（alphaTab BitReader 转写）。
class _GpxBitReader {
  _GpxBitReader(this._source);

  final Uint8List _source;
  int _bytePos = 0;
  int _currentByte = 0;
  int _bitPos = 8;

  int readBit() {
    if (_bitPos >= 8) {
      if (_bytePos >= _source.length) throw const _EndOfReader();
      _currentByte = _source[_bytePos++];
      _bitPos = 0;
    }
    final value = (_currentByte >> (8 - _bitPos - 1)) & 1;
    _bitPos++;
    return value;
  }

  /// 高位在前。
  int readBits(int count) {
    var bits = 0;
    for (var i = count - 1; i >= 0; i--) {
      bits |= readBit() << i;
    }
    return bits;
  }

  /// 低位在前（GP6 的 offset/size/字面量计数字段）。
  int readBitsReversed(int count) {
    var bits = 0;
    for (var i = 0; i < count; i++) {
      bits |= readBit() << i;
    }
    return bits;
  }

  int readByte() => readBits(8);

  Uint8List readBytes(int count) {
    final out = Uint8List(count);
    for (var i = 0; i < count; i++) {
      out[i] = readByte();
    }
    return out;
  }
}
