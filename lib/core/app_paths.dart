import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const databaseFileName = 'electrowave.sqlite';
Directory? _dataDirectory;

void overrideAppDataDirectory(Directory? directory) =>
    _dataDirectory = directory;

Future<Directory> appDataDirectory() async {
  if (_dataDirectory case final directory?) {
    await directory.create(recursive: true);
    return directory;
  }
  final executableFolder = File(Platform.resolvedExecutable).parent;
  final portable = await File(
    p.join(executableFolder.path, 'portable'),
  ).exists();
  final Directory directory;
  if (portable) {
    directory = Directory(p.join(executableFolder.path, 'ElectrowaveData'));
  } else if (Platform.isWindows && Platform.environment['APPDATA'] != null) {
    directory = Directory(
      p.join(Platform.environment['APPDATA']!, 'Electrowave'),
    );
  } else if (Platform.isLinux) {
    directory = Directory(p.join(linuxDataHome(), 'electrowave'));
  } else {
    directory = await getApplicationSupportDirectory();
  }
  await directory.create(recursive: true);
  if (!portable) {
    Directory? documents;
    try {
      documents = await getApplicationDocumentsDirectory();
    } catch (_) {
      // Linux without xdg-user-dirs has no documents folder, so there is no
      // legacy data to move either. That must not stop the app from starting.
    }
    if (documents != null) await migrateLegacyData(documents, directory);
  }
  _dataDirectory = directory;
  return directory;
}

/// `XDG_DATA_HOME`, which the spec says to ignore when empty or relative.
String linuxDataHome([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  final configured = env['XDG_DATA_HOME'];
  if (configured != null && p.isAbsolute(configured)) return configured;
  return p.join(env['HOME'] ?? '/', '.local', 'share');
}

/// Copies under a temporary name first, so a copy cut short by a crash is
/// never mistaken for a finished one.
Future<void> _copyOnce(File source, String destination) async {
  if (await File(destination).exists()) return;
  final temp = await source.copy('$destination.migrating');
  await temp.rename(destination);
}

/// Copy first and retain the original for recovery. Mark complete only after
/// all files have landed, allowing an interrupted migration to resume safely.
Future<void> migrateLegacyData(Directory documents, Directory target) async {
  final marker = File(p.join(target.path, '.migrated'));
  if (await marker.exists()) return;
  final legacy = Directory(p.join(documents.path, 'Electrowave'));
  // SQLite may already have run on a database that landed last time; adding
  // the old write-ahead log to it afterwards would corrupt it. The database
  // file therefore goes last, after its sidecars.
  int databaseLast(File a, File b) {
    int rank(File f) => f.path.endsWith('.sqlite') ? 1 : 0;
    return rank(a) - rank(b);
  }

  if (await legacy.exists()) {
    final files = [
      await for (final entry in legacy.list(followLinks: false))
        if (entry is File) entry,
    ]..sort(databaseLast);
    final hasDatabase = await File(
      p.join(target.path, databaseFileName),
    ).exists();
    for (final file in files) {
      final name = p
          .basename(file.path)
          .replaceFirst('local_player_db.sqlite', databaseFileName);
      if (hasDatabase && name.startsWith(databaseFileName)) continue;
      await _copyOnce(file, p.join(target.path, name));
    }
  }
  final oldDatabase = File(p.join(documents.path, 'local_player_db.sqlite'));
  final database = File(p.join(target.path, databaseFileName));
  if (!await database.exists() && await oldDatabase.exists()) {
    for (final suffix in ['-wal', '-shm', '']) {
      final file = File('${oldDatabase.path}$suffix');
      if (await file.exists()) {
        await _copyOnce(file, '${database.path}$suffix');
      }
    }
  }
  final oldCovers = Directory(p.join(documents.path, '.local_player_covers'));
  if (await oldCovers.exists()) {
    final covers = Directory(p.join(target.path, 'covers'));
    await covers.create(recursive: true);
    await for (final entry in oldCovers.list(followLinks: false)) {
      if (entry is File) {
        await _copyOnce(entry, p.join(covers.path, p.basename(entry.path)));
      }
    }
  }
  await marker.writeAsString('1', flush: true);
}
