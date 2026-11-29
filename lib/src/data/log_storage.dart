import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

Future<FileSystemEntityType> entryType(String path) =>
    FileSystemEntity.type(path, followLinks: false);

Future<void> requireType(
  String path,
  FileSystemEntityType expected, {
  bool optional = false,
}) async {
  final actual = await entryType(path);
  if (actual != expected &&
      !(optional && actual == FileSystemEntityType.notFound)) {
    throw FileSystemException('路径类型不符：$actual', path);
  }
}

Future<void> ensureDirectory(Directory dir) async {
  await requireType(dir.path, FileSystemEntityType.directory, optional: true);
  await dir.create(recursive: true);
}

final _version = RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\+\d+$');

class LogStorage {
  LogStorage(this.support) : root = Directory(p.join(support.path, 'logs'));

  final Directory support;
  final Directory root;
  File get stage => File(p.join(support.path, '.log-storage-stage'));
  File get prefs => File(p.join(support.path, 'log-retention-days'));

  Future<void> publish(File file, Stream<List<int>> data) async {
    await requireType(stage.path, FileSystemEntityType.file, optional: true);
    await requireType(file.path, FileSystemEntityType.file, optional: true);
    final handle = await stage.open(mode: FileMode.write);
    try {
      await for (final bytes in data) {
        await handle.writeFrom(bytes);
      }
      await handle.flush();
    } finally {
      await handle.close();
    }
    await stage.rename(file.path);
  }

  Future<String?> _readVersion(Directory dir) async {
    final marker = File(p.join(dir.path, 'log-version'));
    await requireType(marker.path, FileSystemEntityType.file, optional: true);
    if (!await marker.exists()) return null;
    try {
      final value = (await marker.readAsString()).trim();
      return _version.hasMatch(value) ? value : null;
    } on FormatException {
      return null;
    }
  }

  Future<void> migrate(String version, List<Directory> legacy) async {
    if (!_version.hasMatch(version)) throw FormatException('无法核实当前版本', version);
    await ensureDirectory(root);
    final previous = await _readVersion(root);
    if (previous != version) await _archive(root, previous);
    for (final dir in legacy) {
      if (await entryType(dir.path) == FileSystemEntityType.notFound) continue;
      await requireType(dir.path, FileSystemEntityType.directory);
      if (await FileSystemEntity.identical(root.path, dir.path)) continue;
      await _archive(dir, await _readVersion(dir));
    }
    if (previous != version) {
      await publish(
        File(p.join(root.path, 'log-version')),
        Stream.value('$version\n'.codeUnits),
      );
    }
  }

  Future<void> _archive(Directory from, String? previous) async {
    final dest = Directory(p.join(root.path, 'old.${previous ?? 'unknown'}'));
    await for (final item in from.list(followLinks: false)) {
      final name = p.basename(item.path);
      if (name == 'log-version' || name.startsWith('old.')) continue;
      await ensureDirectory(dest);
      await _move(item, p.join(dest.path, name));
    }
  }

  Future<void> _move(FileSystemEntity item, String requested) async {
    var target = requested;
    var suffix = 0;
    while (await entryType(target) != FileSystemEntityType.notFound) {
      target = '$requested.${++suffix}';
    }
    try {
      await item.rename(target);
      return;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != (Platform.isWindows ? 17 : 18)) {
        rethrow;
      }
      // Android external storage can be on another filesystem. Publish a
      // complete copy before unlinking the source; never follow source links.
      if (item is File) {
        await publish(File(target), item.openRead());
      } else if (item is Directory) {
        await ensureDirectory(Directory(target));
        await for (final child in item.list(followLinks: false)) {
          await _move(child, p.join(target, p.basename(child.path)));
        }
      } else {
        rethrow;
      }
      await item.delete();
    }
  }
}

Future<void> encodeLogZip((String, String) paths) async {
  final root = Directory(paths.$1);
  await requireType(root.path, FileSystemEntityType.directory);
  final zip = ZipFileEncoder()..create(paths.$2, level: ZipFileEncoder.store);
  try {
    await zip.addDirectory(root, includeDirName: false, followLinks: false);
  } finally {
    await zip.close();
  }
}
