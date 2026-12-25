// 曲谱库的筛选与显示依据（2026-12-11 规格书 2.2）：调弦归属、拼音搜索、
// 调弦下拉的三层收敛、命中高亮。纯 Dart，不需要界面。
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/scores/score_filter.dart';

const _standard = 'E2,A2,D3,G3,B3,E4';
const _dadgad = 'D2,A2,D3,G3,A3,D4';
const _rare = 'C#2,G#2,E3,G#3,B3,E4';

Score _score(int id, String title,
    {String type = 'gtp',
    String? tuning = _standard,
    bool playable = true,
    int? capo,
    int? bpm}) {
  final now = DateTime(2026, 12, 11);
  return Score(
      id: id,
      title: title,
      sourceType: type,
      sourcePath: 'scores/$id/source',
      irJson: playable ? '{"measures":[]}' : null,
      tuning: tuning,
      noteUrl: null,
      deletedAt: null,
      createdAt: now,
      updatedAt: now,
      pinned: false,
      lastOpenedAt: null,
      capo: capo,
      bpm: bpm);
}

TuningState _tuning(AppDatabase db) => TuningState(db);

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  group('调弦归属', () {
    test('命中内置预设显示预设名；没命中显示紧凑音名；没设置显示未设置', () {
      final t = _tuning(db);
      final preset = resolveTuning(_dadgad, t);
      expect(preset.label, 'DADGAD');
      expect(preset.isRaw, isFalse);
      expect(preset.key, startsWith('preset:'));

      final raw = resolveTuning(_rare, t);
      expect(raw.label, 'C#2-G#2-E3-G#3-B3-E4');
      expect(raw.isRaw, isTrue);

      for (final empty in [null, '', ' , ']) {
        final unset = resolveTuning(empty, t);
        expect(unset.isUnset, isTrue);
        expect(unset.label, '未设置调弦');
        expect(unset.key, unsetTuningKey);
      }
    });

    test('新增自定义调弦后，同一份曲谱立即按新预设名显示（不用重新导入）', () async {
      final t = _tuning(db);
      expect(resolveTuning(_rare, t).isRaw, isTrue);
      final custom = await t.addCustom('押尾特殊调弦', _rare.split(','));
      expect(resolveTuning(_rare, t).label, '押尾特殊调弦');
      await t.updateCustom(custom, name: '改过的名字');
      expect(resolveTuning(_rare, t).label, '改过的名字');
    });
  });

  group('按实际音高匹配（修复一）', () {
    test('M02 升号/降号两种写法解析出同一预设名与预设 ID', () async {
      final t = _tuning(db);
      await t.load();
      final preset = await t.addCustom(
          '夜航调弦', ['D2', 'A2', 'D3', 'F#3', 'B3', 'D4']);
      final sharp = resolveTuning('D2,A2,D3,F#3,B3,D4', t);
      final flat = resolveTuning('D2,A2,D3,Gb3,B3,D4', t);
      expect(sharp.label, '夜航调弦');
      expect(flat.label, '夜航调弦');
      expect(sharp.key, 'preset:${preset.id}');
      expect(flat.key, sharp.key);
    });
  });

  group('搜索', () {
    test('曲名、全拼、首字母都能搜到；大小写不敏感', () {
      final s = _score(1, '风之诗 (押尾光太郎)');
      final haystack =
          searchHaystack(s, resolveTuning(s.tuning, _tuning(db)), pinyinKeys(s.title));
      expect(matchesTokens(haystack, splitTokens('风之')), isTrue);
      expect(matchesTokens(haystack, splitTokens('FZS')), isTrue);
      expect(matchesTokens(haystack, splitTokens('yaweiguang')), isTrue);
      expect(matchesTokens(haystack, splitTokens('不存在的词')), isFalse);
    });

    test('短词同时查曲名、调弦和类型；空格分词取交集', () {
      final t = _tuning(db);
      final dadgad = _score(1, 'Twilight', tuning: _dadgad);
      final standardPdf = _score(2, '卡农', type: 'pdf', tuning: null, playable: false);
      final like = _score(3, 'Like A Star');
      bool hit(Score s, String q) => matchesTokens(
          searchHaystack(s, resolveTuning(s.tuning, t), pinyinKeys(s.title)),
          splitTokens(q));

      // 调弦片段：dad 命中 DADGAD，不命中另外两首。
      expect(hit(dadgad, 'dad'), isTrue);
      expect(hit(standardPdf, 'dad'), isFalse);
      expect(hit(like, 'dad'), isFalse);
      // 只记得原始音名也能搜：D2 只出现在 DADGAD 的音名里。
      expect(hit(dadgad, 'D2'), isTrue);
      expect(hit(like, 'D2'), isFalse);
      // 类型：pdf 只命中 PDF 谱；image / 图片 都能搜到图片谱。
      expect(hit(standardPdf, 'pdf'), isTrue);
      expect(hit(dadgad, 'pdf'), isFalse);
      // 输入"未设置"能搜到没设置调弦的谱。
      expect(hit(standardPdf, '未设置'), isTrue);
      expect(hit(like, '未设置'), isFalse);
      // 交集：押尾 dadgad。
      final liuxingyun = _score(4, '流行云 (押尾桑)', tuning: _dadgad);
      expect(hit(liuxingyun, '押尾 dadgad'), isTrue);
      expect(hit(dadgad, '押尾 dadgad'), isFalse);
    });

    test('命中片段：合并重叠、大小写不敏感', () {
      expect(hitRanges('DADGAD', ['d']), [
        (0, 1),
        (2, 3),
        (5, 6)
      ]);
      // "押尾 dadgad"：da 命中第 3、7 位，ad 命中第 4、7 位——第 3 到 5
      // 位相连合并成一段，第 6 位的 g 没命中，所以是两段。
      expect(hitRanges('押尾 dadgad', ['da', 'ad']), [(3, 6), (7, 9)]);
      // 相邻的命中连成一段。
      expect(hitRanges('aaa', ['a', 'aa']), [(0, 3)]);
      expect(hitRanges('Twilight', ['zzz']), isEmpty);
      expect(hitRanges('Twilight', []), isEmpty);
    });
  });

  group('调弦下拉', () {
    test('按曲数降序；未命中预设的原始音名单独一组', () {
      final t = _tuning(db);
      final scores = [
        _score(1, 'a', tuning: _dadgad),
        _score(2, 'b', tuning: _dadgad),
        _score(3, 'c'),
        _score(4, 'd', tuning: _rare),
        _score(5, 'e', type: 'pdf', tuning: null),
      ];
      final refs = {for (final s in scores) s.id: resolveTuning(s.tuning, t)};
      final menu = tuningMenuData(scores, refs);
      expect(menu.unsetCount, 1);
      expect([for (final o in menu.presets) (o.label, o.count)],
          [('DADGAD', 2), ('Standard', 1)]);
      expect([for (final o in menu.raws) o.label], ['C#2-G#2-E3-G#3-B3-E4']);
    });

    test('超过 5 种特殊调弦时，曲数最少的那些归入"其他特殊调弦"', () {
      final t = _tuning(db);
      // 第 1 种出现 3 次，第 2 种 2 次，第 3–7 种各 1 次 → 第 3 到 7 种折叠。
      final scores = [
        for (var i = 0; i < 3; i++) _score(100 + i, 's1-$i', tuning: 'A1,A2,A3,A4,A5,A6'),
        for (var i = 0; i < 2; i++) _score(200 + i, 's2-$i', tuning: 'B1,B2,B3,B4,B5,B6'),
        for (var k = 3; k <= 7; k++) _score(k * 1000, 's$k', tuning: '${k}1,${k}2,${k}3,${k}4,${k}5,${k}6'),
      ];
      final refs = {for (final s in scores) s.id: resolveTuning(s.tuning, t)};
      final menu = tuningMenuData(scores, refs);
      expect(menu.raws, hasLength(7));
      final collapsed = collapsedKeys(menu.raws);
      // 7 种里保留曲数最多的 5 种，其余 2 种折叠。
      expect(collapsed, hasLength(2));
      expect(collapsed.contains(menu.raws[0].key), isFalse);
      expect(collapsed.contains(menu.raws[4].key), isFalse);
      expect(collapsed.contains(menu.raws[5].key), isTrue);
      expect(collapsed.contains(menu.raws[6].key), isTrue);
      // 不超过 5 种时不折叠。
      expect(collapsedKeys(menu.raws.take(5).toList()), isEmpty);
    });

    test('选了具体调弦时严格排除未设置调弦的曲谱；选"未设置"只留未设置的', () {
      final t = _tuning(db);
      final unset = resolveTuning(null, t);
      final preset = resolveTuning(_standard, t);
      final raw = resolveTuning(_rare, t);
      final collapsed = {raw.key};

      expect(matchesTuningFilter(unset, preset.key, collapsed), isFalse);
      expect(matchesTuningFilter(unset, raw.key, collapsed), isFalse);
      expect(matchesTuningFilter(unset, otherSpecialTuningKey, collapsed), isFalse);
      expect(matchesTuningFilter(preset, preset.key, collapsed), isTrue);
      expect(matchesTuningFilter(preset, unsetTuningKey, collapsed), isFalse);
      expect(matchesTuningFilter(unset, unsetTuningKey, collapsed), isTrue);
      expect(matchesTuningFilter(raw, otherSpecialTuningKey, collapsed), isTrue);
      expect(matchesTuningFilter(preset, otherSpecialTuningKey, collapsed), isFalse);
      // 没有筛选时全部通过。
      expect(matchesTuningFilter(unset, null, collapsed), isTrue);
    });
  });

  test('类型显示名', () {
    expect(scoreTypeLabel('gtp'), 'GTP');
    expect(scoreTypeLabel('pdf'), 'PDF');
    expect(scoreTypeLabel('image'), '图片');
  });

  group('PDF/图片谱的变调夹与速度展示（V1.4 3.3）', () {
    test('GTP 保持原样不显示；Capo 0 = 无变调夹也不显示', () {
      expect(capoBpmLabel(_score(1, 'g', type: 'gtp', capo: 2, bpm: 96)), '');
      expect(capoBpmLabel(_score(2, 'p', type: 'pdf')), '');
      expect(capoBpmLabel(_score(3, 'p', type: 'pdf', capo: 0)), '');
      expect(capoBpmLabel(_score(4, 'p', type: 'pdf', capo: 2)), 'Capo 2');
      expect(capoBpmLabel(_score(5, 'i', type: 'image', bpm: 96)), '96 BPM');
      expect(capoBpmLabel(_score(6, 'p', type: 'pdf', capo: 2, bpm: 96)),
          'Capo 2 · 96 BPM');
    });

    test('设置了调弦的 PDF 谱：调弦归属、下拉、搜索与 GTP 同通道', () {
      final t = _tuning(db);
      final pdf = _score(1, '预填 PDF', type: 'pdf', tuning: _dadgad, playable: false);
      final ref = resolveTuning(pdf.tuning, t);
      // 命中预设显示预设名。
      expect(ref.label, 'DADGAD');
      // 下拉：与 GTP 曲谱合在一起按曲数计数。
      final gtp = _score(2, 'Twilight', tuning: _dadgad);
      final scores = [pdf, gtp];
      final refs = {for (final s in scores) s.id: resolveTuning(s.tuning, t)};
      final menu = tuningMenuData(scores, refs);
      expect([for (final o in menu.presets) (o.label, o.count)], [('DADGAD', 2)]);
      // 搜索：调弦名（含音名片段）能搜到 PDF 谱。
      final hay = searchHaystack(pdf, ref, pinyinKeys(pdf.title));
      expect(matchesTokens(hay, splitTokens('dadgad')), isTrue);
      expect(matchesTokens(hay, splitTokens('D2')), isTrue);
    });
  });
}
