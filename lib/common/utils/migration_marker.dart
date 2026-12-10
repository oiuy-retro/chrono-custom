import 'package:clock_app/common/utils/list_storage.dart';
import 'package:get_storage/get_storage.dart';

/// One-time migrations are remembered in two places: GetStorage (used by
/// 0.6.0-custom.1 pre-releases 4 and 5) and a small file. GetStorage keeps a
/// separate in-memory copy in every isolate and each one rewrites the whole
/// file, so a flag written by one isolate can be lost by another; the file
/// cannot.
bool isMigrationDone(String key, GetStorage storage) =>
    storage.read(key) == true || textFileExistsSync('migration_$key');

Future<void> markMigrationDone(String key, GetStorage storage) async {
  await saveTextFile('migration_$key', 'done');
  await storage.write(key, true);
}
