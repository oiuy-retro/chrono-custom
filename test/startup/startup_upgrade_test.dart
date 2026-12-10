import 'dart:convert';
import 'dart:io';

import 'package:clock_app/alarm/logic/alarm_defaults_migration.dart';
import 'package:clock_app/alarm/types/alarm.dart';
import 'package:clock_app/common/data/paths.dart';
import 'package:clock_app/common/utils/list_storage.dart';
import 'package:clock_app/settings/data/settings_schema.dart';
import 'package:clock_app/settings/logic/initialize_settings.dart';
import 'package:clock_app/theme/logic/theme_migration.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void _copy(Directory from, Directory to) {
  to.createSync(recursive: true);
  for (final e in from.listSync()) {
    final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (e is File) {
      e.copySync('${to.path}/$name');
    } else if (e is Directory) {
      _copy(e, Directory('${to.path}/$name'));
    }
  }
}

/// Starts the app's data layer the way main() does, on a data folder copied
/// from a build that was run earlier (fixtures captured from upstream 0.6.0
/// and pre-releases 1 and 4).
Future<Directory> _startFrom(String fixture) async {
  final tmp = Directory.systemTemp.createTempSync('chrono_upgrade');
  _copy(Directory('test/fixtures/upgrade/$fixture'), tmp);
  PathProviderPlatform.instance = _FakePathProvider(tmp.path);

  // GetStorage lives for the whole test run: reset it to the fixture's state.
  final storage = GetStorage();
  await storage.erase();
  final gs = jsonDecode(File('test/fixtures/upgrade/$fixture/GetStorage.gs')
      .readAsStringSync()) as Map<String, dynamic>;
  for (final e in gs.entries) {
    await storage.write(e.key, e.value);
  }
  await initializeAppDataDirectory();
  return tmp;
}

Future<void> _startApp() async {
  await initializeStorage(false);
  await initializeSettings();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    PathProviderPlatform.instance = _FakePathProvider(
        Directory.systemTemp.createTempSync('chrono_gs').path);
    await GetStorage.init();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter_system_ringtones'), (c) async => []);
  });

  for (final fixture in ['upstream', 'pre1', 'pre4']) {
    test('upgrading from $fixture keeps the alarms and settings', () async {
      final tmp = await _startFrom(fixture);
      await _startApp();

      final alarms = await loadList<Alarm>('alarms');
      expect(alarms.length, 2);
      expect(alarms.map((a) => a.label), containsAll(['Gym', '']));

      // Settings from the old build still load, and pre5/6 additions exist.
      expect(appSettings.getSetting("Theme").value, isNotNull);
      final json =
          jsonDecode(File('${tmp.path}/Clock/Settings.txt').readAsStringSync())
              as Map<String, dynamic>;
      expect(json['version'], settingsSchemaVersion);
      // Every JSON data file is still valid JSON after start-up.
      for (final key in ['alarms', 'timers', 'color_schemes', 'tags']) {
        jsonDecode(File('${tmp.path}/Clock/$key.txt').readAsStringSync());
      }
    });
  }

  test('clean install starts', () async {
    final tmp = Directory.systemTemp.createTempSync('chrono_clean');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    await GetStorage().erase();
    await initializeAppDataDirectory();
    await _startApp();
    expect(await loadList<Alarm>('alarms'), isEmpty);
    jsonDecode(File('${tmp.path}/Clock/Settings.txt').readAsStringSync());
  });

  group('damaged data does not stop start-up', () {
    test(
        'empty Settings.txt (the "Unexpected end of input (at character 1)" '
        'crash) falls back to defaults and keeps the alarms', () async {
      final tmp = await _startFrom('pre4');
      File('${tmp.path}/Clock/Settings.txt').writeAsStringSync('');
      await _startApp();
      expect((await loadList<Alarm>('alarms')).length, 2);
      expect(appSettings.getSetting("Theme").value, isNotNull);
    });

    test('empty Settings.txt is restored from its backup when there is one',
        () async {
      final tmp = await _startFrom('pre4');
      final settings = File('${tmp.path}/Clock/Settings.txt');
      final good = settings.readAsStringSync();
      File('${tmp.path}/Clock/Settings.txt.bak').writeAsStringSync(good);
      settings.writeAsStringSync('');
      await _startApp();
      expect(jsonDecode(settings.readAsStringSync())['version'],
          settingsSchemaVersion);
      expect(File('${tmp.path}/Clock/Settings.txt.damaged').existsSync(),
          false); // nothing to keep: the file was empty
    });

    test('garbage in Settings.txt does not throw', () async {
      final tmp = await _startFrom('pre4');
      File('${tmp.path}/Clock/Settings.txt').writeAsStringSync('\u0000\u0000{');
      await _startApp();
      expect(File('${tmp.path}/Clock/Settings.txt.damaged').existsSync(), true);
    });

    test('empty or damaged alarms.txt gives an empty list, not a crash',
        () async {
      final tmp = await _startFrom('pre4');
      final alarms = File('${tmp.path}/Clock/alarms.txt');
      final good = alarms.readAsStringSync();
      alarms.writeAsStringSync('');
      expect(await loadList<Alarm>('alarms'), isEmpty);
      alarms.writeAsStringSync('Instance of \'Alarm\'');
      expect(loadListSync<Alarm>('alarms'), isEmpty);
      expect(File('${tmp.path}/Clock/alarms.txt.damaged').existsSync(), true);

      // With a backup the alarms come back.
      File('${tmp.path}/Clock/alarms.txt.bak').writeAsStringSync(good);
      expect((await loadList<Alarm>('alarms')).length, 2);
    });

    test('one unreadable alarm does not hide the others', () async {
      final tmp = await _startFrom('pre4');
      final file = File('${tmp.path}/Clock/alarms.txt');
      final list = jsonDecode(file.readAsStringSync()) as List;
      list.insert(1, 42); // not an alarm
      file.writeAsStringSync(jsonEncode(list));
      expect((await loadList<Alarm>('alarms')).length, 2);
      expect(File('${tmp.path}/Clock/alarms.txt.damaged').existsSync(), true);
    });

    test('a damaged sort index does not throw', () async {
      final tmp = await _startFrom('pre4');
      File('${tmp.path}/Clock/alarms-sort-index.txt').writeAsStringSync('');
      await _startApp();
    });
  });

  group('migrations', () {
    test('run once even if the GetStorage flag is lost', () async {
      final tmp = await _startFrom('pre1');
      await _startApp();
      expect(
          File('${tmp.path}/Clock/migration_$randomStartDefaultMigrationKey.txt')
              .existsSync(),
          true);
      expect(
          File('${tmp.path}/Clock/migration_$themeMigrationKey.txt')
              .existsSync(),
          true);

      final random = appSettings
          .getGroup("Alarm")
          .getGroup("Default Settings")
          .getGroup("Sound and Vibration")
          .getGroup("Sound")
          .getSetting("start_melody_at_random_pos");
      random.setValueWithoutNotify(false);
      await GetStorage().remove(randomStartDefaultMigrationKey);
      await migrateAlarmDefaults();
      expect(random.value, false, reason: 'must not run a second time');
    });

    test('a background isolate start does not write settings or migrate',
        () async {
      final tmp = await _startFrom('pre1');
      final before = File('${tmp.path}/Clock/Settings.txt').readAsStringSync();
      await initializeStorage(false, false);
      await initializeSettings(false);
      expect(File('${tmp.path}/Clock/Settings.txt').readAsStringSync(), before);
      expect(
          File('${tmp.path}/Clock/migration_$themeMigrationKey.txt')
              .existsSync(),
          false);
    });
  });

  group('saving', () {
    test('another reader never sees an empty file while it is rewritten',
        () async {
      final tmp = await _startFrom('pre4');
      final content = jsonEncode({'a': 'x' * 20000});
      await saveTextFile('race_test', content);
      int reads = 0;
      bool running = true;
      final writer = () async {
        for (int i = 0; i < 300; i++) {
          await saveTextFile('race_test', content);
        }
        running = false;
      }();
      while (running) {
        final text = File('${tmp.path}/Clock/race_test.txt').readAsStringSync();
        expect(text.isNotEmpty, true);
        expect(text, content);
        reads++;
        await Future<void>.delayed(Duration.zero);
      }
      await writer;
      expect(reads, greaterThan(0));
      // No temporary files are left behind.
      expect(
          Directory('${tmp.path}/Clock')
              .listSync()
              .where((e) => e.path.contains('.tmp-')),
          isEmpty);
    });
  });
}
