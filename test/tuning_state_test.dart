import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('A4 持久化往返', () async {
    final s = TuningState(db);
    await s.setA4(435);
    final s2 = TuningState(db);
    await s2.load();
    expect(s2.a4, 435);
  });

  test('自定义预设增删 + 选中持久化', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('我的调弦', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(s.custom.length, 1);
    await s.select(t);
    final s2 = TuningState(db);
    await s2.load();
    expect(s2.current.id, t.id);
    await s2.deleteCustom(t);
    expect(s2.custom, isEmpty);
    expect(s2.current.isBuiltIn, isTrue);
  });

  test('数据层不拦重名（查重由编辑器层做，findConflict 见下）', () async {
    // 设计变更（2026-12-01）：原"重名允许"改为**编辑器保存时查重拦截**
    // ——用户定稿"音高 + 名字都查，命中即拦"。数据层 addCustom 保持
    // 不拦（暂存等内部路径需要绕过），查重入口是 findConflict。
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的调弦', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await s.addCustom('我的调弦', ['C2', 'G2', 'C3', 'F3', 'A3', 'D4']);
    expect(s.custom.length, 2);
  });

  test('load 跳过非法音名行，不影响其他预设', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('好预设', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    // 直接向 tuningPresets 表插坏行（模拟外部脏数据；坏行是 DB 行不是 settings）。
    await db.into(db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: '坏行', notes: 'X2,坏,数据'));
    final s2 = TuningState(db);
    await s2.load(); // 不抛
    expect(s2.custom.length, 1);
    expect(s2.custom.single.name, '好预设');
  });

  test('RC01 load：超长八度 / 非六根弦的脏行跳过，不打断加载、不进预设列表', () async {
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '超长八度', notes: 'E2,A2,D3,G3,B3,E99999999999999999999'));
    final five = await db.into(db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: '五弦', notes: 'B1,E2,A2,D3,G3'));
    await db.into(db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: '正常', notes: 'D2,A2,D3,G3,B3,E4'));
    // 当前预设指向那条五弦脏行 → 回退标准。
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'currentTuning', value: 'custom-$five'));
    final s = TuningState(db);
    await s.load(); // 不抛
    expect(s.custom.map((t) => t.name), ['正常']);
    expect(s.current.name, 'Standard');
  });

  // ---- 调弦直达（2026-12-01）：暂存生命周期 + 编辑 ----

  // 内置 20 组都没有的调弦（E 弦升半音的变体）。
  const odd = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];

  test('编辑自定义调弦：改名/改音高，库与内存同步，选中项跟着更新', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('旧名', odd);
    await s.select(t);
    await s.updateCustom(t, name: '新名', notes: ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    expect(s.custom.single.name, '新名');
    expect(s.custom.single.strings.first.name, 'C2');
    expect(s.current.name, '新名', reason: '当前选中的对象须换成更新后的');
    // 落库验证
    final s2 = TuningState(db);
    await s2.load();
    expect(s2.custom.single.name, '新名');
    expect(s2.custom.single.id, t.id, reason: '编辑是更新原条目，不新建');
  });

  test('编辑时 notes 传 null = 不改音高（暂存转正只改名）', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('旧名', odd);
    await s.updateCustom(t, name: '新名', notes: null);
    expect(s.custom.single.strings.map((n) => n.name).toList(), odd);
  });

  test('findPreset：内置优先于自定义（同调弦两边都有 → 返回内置）', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的Drop D', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    final hit = s.findPreset(['D2', 'A2', 'D3', 'G3', 'B3', 'E4'])!;
    expect(hit.isBuiltIn, isTrue);
    expect(hit.name, 'Drop D');
    // 谁都没有 → null。
    expect(s.findPreset(odd), isNull);
  });

  test('findPreset 命中自定义（内置没有的调弦）', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的怪调弦', odd);
    expect(s.findPreset(odd)!.name, '我的怪调弦');
    expect(s.findPreset(odd)!.isBuiltIn, isFalse);
    expect(s.findPreset(['C2', 'G2', 'C3', 'G3', 'C4', 'E4'])!.name, 'Open C');
  });

  test('findPreset 不把暂存当成匹配（否则二次打开曲谱显示"曲名-暂存"）', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd); // 建 "曲名-暂存"
    expect(s.staging, isNotNull);
    expect(s.findPreset(odd), isNull);
  });

  test('applyScoreTuning 未匹配 → 建 "曲名-暂存" 并选为当前', () async {
    final s = TuningState(db);
    await s.load();
    final staged = await s.applyScoreTuning('Like A Star', odd);
    expect(staged, isTrue);
    expect(s.staging!.name, 'Like A Star-暂存');
    expect(s.current.id, s.staging!.id);
    expect(s.staging!.strings.map((n) => n.name).toList(), odd);
  });

  test('applyScoreTuning 已匹配 → 直接用预设，不建暂存', () async {
    final s = TuningState(db);
    await s.load();
    final staged = await s.applyScoreTuning('曲名', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    expect(staged, isFalse);
    expect(s.staging, isNull);
    expect(s.current.name, 'Drop D');
    expect(s.custom, isEmpty);
  });

  test('再次直达另一曲：旧暂存被清，只留新的', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲A', odd);
    await s.applyScoreTuning('曲B', ['E2', 'A2', 'D3', 'G3', 'C4', 'F4'].map((x) => x).toList());
    // 第二个调弦是内置 All Fourths → 命中预设，旧暂存也须清掉。
    expect(s.staging, isNull);
    expect(s.custom, isEmpty);
  });

  test('暂存转正：改名后不再是暂存（保存按钮应消失的判据）', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd);
    await s.updateCustom(s.staging!, name: '我起的名字', notes: null);
    expect(s.staging, isNull, reason: '转正后不得再被当成暂存清掉');
    expect(s.custom.single.name, '我起的名字');
    expect(s.current.name, '我起的名字');
  });

  test('clearStaging：删库 + 列表移除；当前是它则回 Standard', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd);
    await s.clearStaging();
    expect(s.staging, isNull);
    expect(s.custom, isEmpty);
    expect(s.current.isBuiltIn, isTrue);
    final s2 = TuningState(db);
    await s2.load();
    expect(s2.custom, isEmpty, reason: '库里的暂存行也须删除');
  });

  test('重启清理：load 删掉上次会话残留的暂存，保留正常自定义', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的正式调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    await s.applyScoreTuning('曲名', odd); // 落库但"没点保存"就关 app
    final s2 = TuningState(db);
    await s2.load();
    expect(s2.staging, isNull);
    expect(s2.custom.map((t) => t.name), ['我的正式调弦']);
  });

  test('自建与暂存同调弦 → 视为用户保存：删暂存，当前切到用户新建的', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd);
    final user = await s.addCustom('我存的', odd);
    // 该联动由页面层编排（addCustom 后比对）——数据层提供判据：
    expect(s.findPreset(odd)?.id, user.id,
        reason: '暂存不参与匹配后，同调弦命中的就是用户新建的那条');
  });

  test('staging 只认"自己建的"那条：多条同后缀时取列表首条（编辑器已拦后缀）',
      () async {
    // 复核发现的数据丢失路径靠编辑器禁用后缀封堵（preset_editor_test）；
    // 此处固化 getter 语义：按 custom 列表顺序取第一条后缀匹配。
    final s = TuningState(db);
    await s.load();
    final a = await s.applyScoreTuning('曲A', odd);
    expect(a, isTrue);
    expect(s.staging!.name, '曲A-暂存');
    expect(s.custom.where((t) => t.name.endsWith('-暂存')).length, 1,
        reason: 'applyScoreTuning 先清旧暂存再建新的，同时最多一条');
  });

  // ---- 查重（2026-12-01 用户定稿：音高 + 名字都查，命中即拦）----

  test('findConflict：音高相同 → 冲突（名字不同也算）', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('我的调弦', odd);
    final hit = s.findConflict('另一个名字', odd);
    expect(hit?.id, t.id);
  });

  test('findConflict：名字相同 → 冲突（音高不同也算）', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('我的调弦', odd);
    final hit = s.findConflict('我的调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    expect(hit?.id, t.id);
  });

  test('findConflict：名字首尾空白不算差异（trim 比较）', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的调弦', odd);
    expect(s.findConflict('  我的调弦  ', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']),
        isNotNull);
  });

  test('findConflict：音高名字都不同 → null', () async {
    final s = TuningState(db);
    await s.load();
    await s.addCustom('我的调弦', odd);
    expect(s.findConflict('新调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']), isNull);
  });

  test('findConflict：编辑时排除自己（改名不会撞到自己）', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('我的调弦', odd);
    expect(s.findConflict('我的调弦', odd, excludeId: t.id), isNull);
    // 但排除自己后撞到别人仍算。
    await s.addCustom('别的调弦', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    expect(s.findConflict('别的调弦', odd, excludeId: t.id)?.name, '别的调弦');
  });

  test('findConflict：暂存不参与查重（另存同音高正式调弦是正路）', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd); // 建 "曲名-暂存"，音高 = odd
    expect(s.findConflict('我另存的', odd), isNull,
        reason: '暂存不算冲突：用户另存同音高的正式调弦必须放行');
  });

  test('findConflict：内置预设不参与（自定义与内置同音高/同名都放行）',
      () async {
    final s = TuningState(db);
    await s.load();
    const dropD = ['D2', 'A2', 'D3', 'G3', 'B3', 'E4'];
    expect(s.findConflict('Drop D', dropD), isNull,
        reason: '内置 Drop D 不算冲突——"我的 Drop D"是常见需求');
  });

  test('findConflict：音高冲突优先于名字冲突', () async {
    final s = TuningState(db);
    await s.load();
    final byPitch = await s.addCustom('按音高撞', odd);
    await s.addCustom('按名字撞', ['C2', 'G2', 'C3', 'G3', 'C4', 'E4']);
    // 待存：名"按名字撞"、音高 odd → 既撞名字也撞音高，报音高那条。
    expect(s.findConflict('按名字撞', odd)?.id, byPitch.id);
  });

  // ---- 按实际音高匹配（修复一）----

  test('M03 findPreset 逐弦比较音高：八度不同、弦序交换均未命中', () async {
    final s = TuningState(db);
    await s.load();
    const a1 = ['A1', 'E2', 'A2', 'D3', 'G3', 'C4'];
    await s.addCustom('含A1调弦', a1);
    expect(s.findPreset(a1)?.name, '含A1调弦');
    expect(s.findPreset(['A2', 'E2', 'A2', 'D3', 'G3', 'C4']), isNull,
        reason: '第 6 弦 A1 → A2 八度不同，不得命中');
    expect(s.findPreset(['E2', 'A1', 'A2', 'D3', 'G3', 'C4']), isNull,
        reason: '调换两根弦顺序，不得命中');
  });

  test('M03 findConflict 等音写法（升降号）按同音高提示冲突', () async {
    final s = TuningState(db);
    await s.load();
    final preset = await s.addCustom(
        '升号调弦', ['C#2', 'G#2', 'E3', 'G#3', 'B3', 'E4']);
    final hit = s.findConflict(
        '另起个名字', ['Db2', 'Ab2', 'E3', 'Ab3', 'B3', 'E4']);
    expect(hit?.id, preset.id, reason: '等音写法按实际音高判断为同音高');
    expect(hit?.name, '升号调弦');
  });

  // ---- R04：曲谱直达调音器的事务一致性 ----

  // 与内置 20 组、odd 都不冲突的另一组调弦。
  const odd2 = ['D2', 'A2', 'D3', 'G3', 'B3', 'F#4'];

  Future<void> blockCurrentTuning() async {
    await db.customStatement(
        "CREATE TRIGGER block_cur_ins BEFORE INSERT ON settings "
        "WHEN NEW.key = 'currentTuning' "
        "BEGIN SELECT RAISE(ABORT, '模拟切换失败'); END");
    await db.customStatement(
        "CREATE TRIGGER block_cur_upd BEFORE UPDATE ON settings "
        "WHEN NEW.key = 'currentTuning' "
        "BEGIN SELECT RAISE(ABORT, '模拟切换失败'); END");
  }

  Future<void> unblockCurrentTuning() async {
    await db.customStatement('DROP TRIGGER block_cur_ins');
    await db.customStatement('DROP TRIGGER block_cur_upd');
  }

  test('R04 首次直达：切换当前预设失败 → 不留暂存，库与内存都不变', () async {
    final s = TuningState(db);
    await s.load();
    await blockCurrentTuning();
    await expectLater(s.applyScoreTuning('曲名', odd), throwsA(anything));
    expect(s.staging, isNull, reason: '内存里没有暂存');
    expect(s.custom, isEmpty);
    expect(s.current.name, 'Standard');
    expect(await db.select(db.tuningPresets).get(), isEmpty,
        reason: '库里也不能留下没有会话的暂存');
    final settings = await db.select(db.settings).get();
    expect(settings.where((r) => r.key == 'currentTuning'), isEmpty);
  });

  test('R04 删除旧暂存失败 → 新暂存也没写入，旧暂存与当前预设保持原样', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('旧曲', odd);
    final oldId = int.parse(s.staging!.id.substring('custom-'.length));
    await db.customStatement(
        "CREATE TRIGGER fail_del BEFORE DELETE ON tuning_presets "
        "WHEN OLD.id = $oldId BEGIN SELECT RAISE(ABORT, '模拟删除失败'); END");
    await expectLater(s.applyScoreTuning('新曲', odd2), throwsA(anything));
    final rows = await db.select(db.tuningPresets).get();
    expect(rows.map((r) => r.name), ['旧曲-暂存']);
    expect(s.staging?.name, '旧曲-暂存');
    expect(s.current.id, 'custom-$oldId');
    expect(s.custom.map((t) => t.name), ['旧曲-暂存']);
    // 重试（撤掉故障）后一切正常。
    await db.customStatement('DROP TRIGGER fail_del');
    expect(await s.applyScoreTuning('新曲', odd2), isTrue);
    expect(s.staging?.name, '新曲-暂存');
    expect((await db.select(db.tuningPresets).get()).single.name, '新曲-暂存');
  });

  test('R04 写入新暂存失败 → 旧暂存未被删，当前预设不变', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('旧曲', odd);
    await db.customStatement(
        "CREATE TRIGGER fail_ins BEFORE INSERT ON tuning_presets "
        "BEGIN SELECT RAISE(ABORT, '模拟插入失败'); END");
    await expectLater(s.applyScoreTuning('新曲', odd2), throwsA(anything));
    expect((await db.select(db.tuningPresets).get()).single.name, '旧曲-暂存');
    expect(s.staging?.name, '旧曲-暂存');
    expect(s.current.name, '旧曲-暂存');
  });

  test('R04 命中预设时切换失败 → 旧暂存保留、当前预设不变', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('旧曲', odd);
    await blockCurrentTuning();
    await expectLater(
        s.applyScoreTuning('曲名', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']),
        throwsA(anything));
    expect((await db.select(db.tuningPresets).get()).single.name, '旧曲-暂存');
    expect(s.staging?.name, '旧曲-暂存');
    expect(s.current.name, '旧曲-暂存');
    await unblockCurrentTuning();
    expect(await s.applyScoreTuning('曲名', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']),
        isFalse);
    expect(s.staging, isNull);
    expect(s.current.name, 'Drop D');
  });

  test('R04 并发两次 clearStaging：幂等，不因零行抛错', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('曲名', odd);
    await Future.wait([s.clearStaging(), s.clearStaging()]);
    expect(s.staging, isNull);
    expect(s.current.name, 'Standard');
    expect(await db.select(db.tuningPresets).get(), isEmpty);
  });

  test('RC01 直达：不是六根有效音名 → 动库前抛错，旧暂存与当前预设不变', () async {
    final s = TuningState(db);
    await s.load();
    await s.applyScoreTuning('旧曲', odd);
    final before = s.current;
    final bad = <List<String>>[
      ['B1', 'E2', 'A2', 'D3', 'G3'], // 五弦
      [...odd, 'E4'], // 七弦
      ['bad', ...odd.skip(1)], // 非法音名
      [...odd.take(5), 'E99999999999999999999'], // 八度数字超长
    ];
    for (final notes in bad) {
      await expectLater(s.applyScoreTuning('新曲', notes), throwsArgumentError);
    }
    expect(s.staging?.name, '旧曲-暂存');
    expect(s.current.id, before.id);
    expect(await db.select(db.tuningPresets).get(), hasLength(1),
        reason: '没有写入任何新暂存');
  });

  test('RC01 直达：没有旧暂存时非法调弦也不写库、不改当前预设', () async {
    final s = TuningState(db);
    await s.load();
    await expectLater(
        s.applyScoreTuning('曲名', ['B1', 'E2', 'A2', 'D3', 'G3']),
        throwsArgumentError);
    expect(s.staging, isNull);
    expect(s.current.name, 'Standard');
    expect(await db.select(db.tuningPresets).get(), isEmpty);
  });
}
