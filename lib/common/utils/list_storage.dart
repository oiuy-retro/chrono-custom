import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:clock_app/common/data/paths.dart';
import 'package:clock_app/common/types/json.dart';
import 'package:clock_app/common/utils/json_serialize.dart';
import 'package:clock_app/developer/logic/logger.dart';
import 'package:get_storage/get_storage.dart';
import 'package:path/path.dart' as path;
import 'package:queue/queue.dart';
import 'package:watcher/watcher.dart';

final queue = Queue();
final watcherSubscriptions = <String, StreamSubscription>{};

void watchTextFile(String key, void Function(WatchEvent) callback) {
  String appDataDirectory = getAppDataDirectoryPathSync();
  // File file = File(path.join(appDataDirectory, '$key.txt'));
  // file.watch().listen((event) {
  //   if (event == FileSystemEvent.MODIFY) {
  //     callback(file.readAsStringSync());
  //   }
  // });
  var watcher = FileWatcher(path.join(appDataDirectory, '$key.txt'));
  StreamSubscription subscription = watcher.events.listen(callback);
  watcher.events.listen(callback);
  if (watcherSubscriptions[key] != null) {
    watcherSubscriptions[key]?.cancel();
  }
  watcherSubscriptions[key] = subscription;
}

void unwatchTextFile(String key) {
  watcherSubscriptions[key]?.cancel();
}

void watchList<T extends JsonSerializable>(
    String key, void Function(WatchEvent) callback) {
  watchTextFile(key, (event) async {
    callback(event);
  });
}

void unwatchList(String key) {
  unwatchTextFile(key);
}

List<T> loadListSync<T extends JsonSerializable>(String key) {
  try {
    return _listFromJsonText<T>(key, loadJsonTextSync(key, '[]'));
  } catch (e) {
    logger.e("Error loading list ($key): $e");
    return [];
  }
}

Future<List<T>> loadList<T extends JsonSerializable>(String key) async {
  // Chrono Custom: never throws because of a damaged file. A file that is
  // empty or not valid JSON is replaced by its last good backup if there is
  // one, otherwise by an empty list; the damaged file is kept as
  // <key>.txt.damaged.
  try {
    return _listFromJsonText<T>(key, loadJsonTextSync(key, '[]'));
  } catch (e) {
    logger.e("Error loading list ($key): $e");
    return [];
  }
}

List<T> _listFromJsonText<T extends JsonSerializable>(String key, String text) {
  try {
    return listFromString<T>(text);
  } catch (e) {
    // The JSON is fine but some item did not match. Keep every item that
    // does, and keep a copy of the original file.
    logger.e("Error decoding items of $key, keeping the readable ones: $e");
    _keepDamagedCopy(key);
    final decoded = json.decode(text);
    if (decoded is! List) return [];
    final factory = fromJsonFactories[T]!;
    final items = <T>[];
    for (final raw in decoded) {
      try {
        items.add(factory(raw) as T);
      } catch (itemError) {
        logger.e("Skipping unreadable item in $key: $itemError");
      }
    }
    return items;
  }
}

Future<void> saveList<T extends JsonSerializable>(
    String key, List<T> list) async {
  await saveTextFile(key, listToString(list));
}

Future<void> initList<T extends JsonSerializable>(
    String key, List<T> list) async {
  await initTextFile(key, listToString(list));
}

Future<void> initTextFile(String key, String value) async {
  if (GetStorage().read('init_$key') == null) {
    GetStorage().write('init_$key', true);
    if (!textFileExistsSync(key)) {
      logger.i("Initializing $key");
      await saveTextFile(key, value);
    }
  }
}

int _tmpCounter = 0;

File _dataFile(String key, [String suffix = '']) =>
    File(path.join(getAppDataDirectoryPathSync(), '$key.txt$suffix'));

bool _isValidJson(String text) {
  if (text.trim().isEmpty) return false;
  try {
    json.decode(text);
    return true;
  } catch (_) {
    return false;
  }
}

/// Chrono Custom: the file is written to a temporary file in the same folder
/// and then renamed over the real one. Renaming is atomic, so another isolate
/// (the alarm, boot and foreground-service isolates all read these files)
/// never sees an empty or half-written file. Upstream truncated the file in
/// place, which another isolate could read as an empty string, and which
/// left an empty file if the app was stopped mid-write. The previous good
/// content is kept as <key>.txt.bak.
Future<void> saveTextFile(String key, String content) async {
  await queue.add(() async {
    final File file = _dataFile(key);
    final File tmp = _dataFile(
        key, '.tmp-$pid-${Isolate.current.hashCode}-${_tmpCounter++}');
    try {
      await tmp.writeAsString(content, flush: true);
      try {
        if (file.existsSync()) {
          final String previous = file.readAsStringSync();
          if (_isValidJson(previous)) {
            await file.copy(_dataFile(key, '.bak').path);
          }
        }
      } catch (e) {
        logger.e("Could not back up $key: $e");
      }
      await tmp.rename(file.path);
    } catch (e) {
      logger.e("Atomic write of $key failed ($e), writing directly");
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      if (!file.existsSync()) file.createSync();
      await file.writeAsString(content, mode: FileMode.writeOnly, flush: true);
    }
  });
}

/// Deletes temporary files left behind by a write that was interrupted.
void cleanUpTemporaryFiles() {
  try {
    final dir = Directory(getAppDataDirectoryPathSync());
    final cutoff = DateTime.now().subtract(const Duration(minutes: 2));
    for (final entity in dir.listSync()) {
      if (entity is File &&
          entity.path.contains('.txt.tmp-') &&
          entity.lastModifiedSync().isBefore(cutoff)) {
        entity.deleteSync();
      }
    }
  } catch (e) {
    logger.e("Could not clean up temporary files: $e");
  }
}

void _keepDamagedCopy(String key) {
  try {
    final file = _dataFile(key);
    if (file.existsSync() && file.lengthSync() > 0) {
      file.copySync(_dataFile(key, '.damaged').path);
    }
  } catch (_) {}
}

/// Reads a JSON data file and always returns text that parses as JSON.
///
/// - A missing file gives [fallback].
/// - An empty file may be a write in progress from another isolate (files
///   written by older versions were truncated in place), so it is re-read a
///   few times first.
/// - If it is still empty or not valid JSON, the last good backup is used
///   (and restored); with no usable backup the damaged file is kept as
///   <key>.txt.damaged and [fallback] is returned, so the app starts with
///   defaults instead of crashing.
String loadJsonTextSync(String key, String fallback) {
  final File file = _dataFile(key);
  if (!file.existsSync()) return fallback;
  String text = '';
  for (int attempt = 0; attempt < 5; attempt++) {
    try {
      text = file.readAsStringSync();
    } catch (_) {
      text = '';
    }
    if (text.trim().isNotEmpty) break;
    sleep(const Duration(milliseconds: 40));
  }
  if (_isValidJson(text)) return text;

  logger.e("Data file $key is empty or damaged, trying its backup");
  _keepDamagedCopy(key);
  try {
    final File bak = _dataFile(key, '.bak');
    if (bak.existsSync()) {
      final String backup = bak.readAsStringSync();
      if (_isValidJson(backup)) {
        try {
          file.writeAsStringSync(backup, flush: true);
        } catch (_) {}
        return backup;
      }
    }
  } catch (e) {
    logger.e("Could not read the backup of $key: $e");
  }
  logger.e("No usable backup of $key, using defaults");
  return fallback;
}

Future<String> saveRingtone(String id, Uint8List data) async {
  String ringtonesDirectory = getRingtonesDirectoryPathSync();
  String newPath = path.join(ringtonesDirectory, id);

  File file = File(newPath);

  await queue.add(() async {
    if (!file.existsSync()) {
      file.createSync(recursive: true);
    }

    await file.writeAsBytes(data, mode: FileMode.writeOnly);
  });

  return newPath;
}

String loadTextFileSync<T extends JsonSerializable>(String key) {
  File file = File(path.join(getAppDataDirectoryPathSync(), '$key.txt'));
  try {
    return file.readAsStringSync();
  } catch (error) {
    throw Exception("Failed to load list from file '$key': $error");
  }
}

bool textFileExistsSync(String key) {
  File file = File(path.join(getAppDataDirectoryPathSync(), '$key.txt'));
  return file.existsSync();
}

Future<String> loadTextFile(String key) async {
  final String content = await queue.add(() async {
    String appDataDirectory = getAppDataDirectoryPathSync();
    File file = File(path.join(appDataDirectory, '$key.txt'));

    if (file.existsSync()) {
      return file.readAsString();
    } else {
      return '[]';
    }
  });
  return content;
}
