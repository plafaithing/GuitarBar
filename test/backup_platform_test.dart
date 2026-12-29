// R01：iPad 备份文件操作（类型组、导出通道）的测试接缝验证。
// Windows 测试环境 Platform.isIOS 恒为 false，用 debugForceIOS 模拟 iOS 分支。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
// FileSelectorPlatform 测试替身挂 instance 用；XFile 由同一包提供。
// ignore: unnecessary_import
import 'package:file_selector/file_selector.dart';
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/backup.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/data/file_export_channel.dart';
import 'package:path/path.dart' as p;

class _RecordingSelector extends FileSelectorPlatform {
  List<XTypeGroup>? lastGroups;
  XFile? pickResult;
  FileSaveLocation? saveLocation;
  String? lastSuggestedName;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async {
    lastGroups = acceptedTypeGroups;
    return pickResult;
  }

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    lastSuggestedName = options.suggestedName;
    return saveLocation;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;
  late FileSelectorPlatform oldSelector;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel(fileExportChannelName);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    tmp = await Directory.systemTemp.createTemp('gb-platform-test-');
    oldSelector = FileSelectorPlatform.instance;
    debugForceIOS = null;
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
    FileSelectorPlatform.instance = oldSelector;
    debugForceIOS = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('iOS 导入 JSON / ZIP 传 uniformTypeIdentifiers，取消静默返回', () async {
    debugForceIOS = true;
    final selector = _RecordingSelector();
    FileSelectorPlatform.instance = selector;

    expect(await pickBackupFile(), isNull);
    final jsonGroup = selector.lastGroups!.single;
    expect(jsonGroup.uniformTypeIdentifiers, ['public.json']);
    expect(jsonGroup.extensions, isNull);

    expect(await importArchiveFromFile(), isFalse);
    final zipGroup = selector.lastGroups!.single;
    expect(zipGroup.uniformTypeIdentifiers, ['public.zip-archive']);
    expect(zipGroup.extensions, isNull);
  });

  test('iOS 选入 JSON：有效文件解析校验，损坏文件抛中文异常', () async {
    debugForceIOS = true;
    final selector = _RecordingSelector();
    FileSelectorPlatform.instance = selector;

    final good = File(p.join(tmp.path, 'backup.json'))
      ..writeAsStringSync(jsonEncode({
        'version': 2,
        'sessions': [],
        'presets': [
          {'id': 1, 'name': 'one', 'notes': 'D2,A2,D3,G3,B3,E4'}
        ],
        'settings': {'a4': '440'},
      }));
    selector.pickResult = XFile(good.path);
    final parsed = await pickBackupFile();
    expect(parsed, isNotNull);
    expect(parsed!.presetCount, 1);

    final bad = File(p.join(tmp.path, 'bad.json'))
      ..writeAsStringSync('{not json');
    selector.pickResult = XFile(bad.path);
    await expectLater(
        pickBackupFile(),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('不是有效的 JSON'))));

    selector.pickResult = null; // 取消
    expect(await pickBackupFile(), isNull);
  });

  test('非 iOS 导入仍用 extensions 过滤', () async {
    debugForceIOS = false;
    final selector = _RecordingSelector();
    FileSelectorPlatform.instance = selector;

    expect(await pickBackupFile(), isNull);
    expect(selector.lastGroups!.single.extensions, ['json']);
    expect(selector.lastGroups!.single.uniformTypeIdentifiers, isNull);

    expect(await importArchiveFromFile(), isFalse);
    expect(selector.lastGroups!.single.extensions, ['zip']);
    expect(selector.lastGroups!.single.uniformTypeIdentifiers, isNull);
  });

  test('iOS 导出 JSON 调 file_export.saveFile，true/false/异常透传', () async {
    debugForceIOS = true;
    MethodCall? captured;
    Object? reply = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      captured = call;
      if (reply is Exception) throw reply;
      return reply;
    });

    expect(await exportToFile(db), isTrue);
    expect(captured!.method, 'saveFile');
    final args = captured!.arguments as Map;
    expect(args['name'], startsWith('guitarbar-backup-'));
    expect(args['name'], endsWith('.json'));
    final bytes = args['bytes'] as Uint8List;
    final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    expect(decoded['version'], 2);

    // 取消（原生回 false）：不抛错、返回 false。
    captured = null;
    reply = false;
    expect(await exportToFile(db), isFalse);
    expect(captured!.method, 'saveFile');

    // 原生失败：异常交给调用方提示，可再点按钮重试。
    reply = PlatformException(code: 'write_failed', message: '空间不足');
    await expectLater(exportToFile(db), throwsA(isA<PlatformException>()));
  });

  test('iOS 导出归档包走同一通道（字节为有效 zip）', () async {
    debugForceIOS = true;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });

    expect(await exportArchiveToFile(db, dataRoot: tmp), isTrue);
    final args = calls.single.arguments as Map;
    expect(args['name'], startsWith('guitarbar-archive-'));
    expect(args['name'], endsWith('.zip'));
    final bytes = args['bytes'] as Uint8List;
    expect(bytes.sublist(0, 2), [0x50, 0x4B]); // PK
  });

  test('非 iOS 导出保持 file_selector 保存位置流程，取消返回 false', () async {
    debugForceIOS = false;
    final selector = _RecordingSelector();
    FileSelectorPlatform.instance = selector;

    final out = p.join(tmp.path, 'out.json');
    selector.saveLocation = FileSaveLocation(out);
    expect(await exportToFile(db), isTrue);
    expect(File(out).existsSync(), isTrue);
    expect(selector.lastSuggestedName, endsWith('.json'));

    selector.saveLocation = null;
    expect(await exportToFile(db), isFalse);

    final zipPath = p.join(tmp.path, 'out.zip');
    selector.saveLocation = FileSaveLocation(zipPath);
    expect(await exportArchiveToFile(db, dataRoot: tmp), isTrue);
    expect(File(zipPath).readAsBytesSync().sublist(0, 2), [0x50, 0x4B]);

    selector.saveLocation = null;
    expect(await exportArchiveToFile(db, dataRoot: tmp), isFalse);
  });
}
