import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import '../../../core/database/app_database.dart';
import '../../../core/file_paths.dart';
import '../../player/services/metadata_scanner.dart';

class PlaylistImportResult {
  const PlaylistImportResult(this.playlistId, this.imported, this.skipped);
  final int playlistId, imported, skipped;
}

class FileExchange {
  FileExchange(this.db);
  final AppDatabase db;

  static List<String> parseM3u(String contents, String playlistPath) {
    final paths = <String>[];
    for (final line in const LineSplitter().convert(
      contents.replaceFirst('\uFEFF', ''),
    )) {
      final value = line.trim();
      if (value.isEmpty || value.startsWith('#')) continue;
      if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value)) {
        paths.add(p.normalize(value));
        continue;
      }
      // A scheme needs its slashes: "Re:Zero.mp3" is a file name.
      final scheme = RegExp(
        r'^([A-Za-z][A-Za-z0-9+.-]*):/',
      ).firstMatch(value)?.group(1)?.toLowerCase();
      if (scheme == 'file') {
        try {
          paths.add(
            p.normalize(
              Uri.parse(value).toFilePath(windows: Platform.isWindows),
            ),
          );
        } on Object {
          paths.add(value); // Not a usable path: reported as skipped.
        }
      } else if (scheme == null) {
        paths.add(
          p.normalize(
            p.isAbsolute(value)
                ? value
                : p.join(
                    p.dirname(playlistPath),
                    // Written on Windows. Next to a slash, a backslash is part
                    // of a Linux file name.
                    value.contains('/')
                        ? value
                        : value.replaceAll('\\', p.separator),
                  ),
          ),
        );
      }
    }
    return paths;
  }

  Future<PlaylistImportResult> importPlaylist(String path) async {
    final file = File(path);
    final contents = await file
        .readAsString(encoding: utf8)
        .catchError((_) => file.readAsString(encoding: latin1));
    final entries = parseM3u(contents, path);
    final before = await db.select(db.tracks).get();
    final trusted = {
      ?networkHost(p.absolute(path)),
      for (final track in before) ?networkHost(track.filePath),
    };
    final usable = <String>[];
    var skipped = 0;
    for (final entry in entries) {
      // Merely asking Windows whether \\server\share\x exists signs in to that
      // server, so a downloaded playlist must not get to pick the server.
      final host = Platform.isWindows ? networkHost(entry) : null;
      final allowed = host == null || trusted.contains(host);
      if (allowed && await FileSystemEntity.isFile(entry)) {
        usable.add(entry);
      } else {
        skipped++;
      }
    }
    await MetadataScanner(db).scanPaths(usable, reviveDeleted: true);
    final known = {
      for (final track in await db.select(db.tracks).get())
        if (!track.isDeleted) pathKey(track.filePath): track.id,
    };
    final ids = <int>[];
    for (final entry in usable) {
      final id = known[pathKey(p.absolute(entry))];
      if (id == null) {
        skipped++;
      } else {
        ids.add(id);
      }
    }
    final id = await db.createPlaylist(p.basenameWithoutExtension(path));
    final count = await db.addTracksToPlaylist(id, ids);
    return PlaylistImportResult(id, count, skipped);
  }

  Future<void> exportPlaylist(String path, List<Track> tracks) async {
    final lines = <String>['#EXTM3U'];
    for (final track in tracks) {
      var relative = p.relative(track.filePath, from: p.dirname(path));
      if (Platform.isWindows) relative = relative.replaceAll('\\', '/');
      // Names the reader would otherwise take for a comment, trim or convert.
      if (RegExp(
            r'^[#\s]|^[^/]*\\|^[A-Za-z][A-Za-z0-9+.-]*:/(?!/)',
          ).hasMatch(relative) &&
          !p.isAbsolute(relative)) {
        relative = './$relative';
      }
      final title = '${track.artist} - ${track.title}'.replaceAll(
        RegExp(r'[\r\n]'),
        ' ',
      );
      lines.add('#EXTINF:${track.durationMs ~/ 1000},$title');
      lines.add(relative);
    }
    await File(
      path,
    ).writeAsString('${lines.join('\n')}\n', encoding: utf8, flush: true);
  }

  static String csvCell(Object? value) {
    var text = '${value ?? ''}';
    // Spreadsheet applications interpret formula prefixes even inside quotes.
    if (RegExp(r'^\s*[=+@\-\t\r]').hasMatch(text)) text = "'$text";
    return '"${text.replaceAll('"', '""')}"';
  }

  Future<void> exportStats(String path) async {
    final stats = await db.watchSongStats().first;
    stats.sort((a, b) => b.plays.compareTo(a.plays));
    final rows = <List<Object?>>[
      [
        'Rank',
        'Title',
        'Artist',
        'Album',
        'Plays',
        'Listening seconds',
        'Starts',
        'Skips',
        'Rating',
        'Last played',
        'File',
      ],
      for (var i = 0; i < stats.length; i++)
        [
          i + 1,
          stats[i].track.title,
          stats[i].track.artist,
          stats[i].track.album,
          stats[i].plays,
          stats[i].listenedMs / 1000,
          stats[i].starts,
          stats[i].skips,
          stats[i].track.rating,
          stats[i].lastPlayed?.toIso8601String(),
          stats[i].track.filePath,
        ],
    ];
    await File(path).writeAsString(
      '\uFEFF${rows.map((r) => r.map(csvCell).join(',')).join('\r\n')}\r\n',
      flush: true,
    );
  }
}

List<List<Track>> findDuplicates(List<Track> tracks) {
  final groups = <String, List<Track>>{};
  String clean(String text) =>
      text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  for (final track in tracks.where((t) => !t.isDeleted)) {
    final key = '${clean(track.title)}\u0000${clean(track.artist)}';
    groups.putIfAbsent(key, () => []).add(track);
  }
  final result = <List<Track>>[];
  for (final group in groups.values) {
    group.sort((a, b) => a.durationMs.compareTo(b.durationMs));
    var cluster = <Track>[];
    for (final track in group) {
      if (cluster.isNotEmpty &&
          (track.durationMs - cluster.first.durationMs).abs() > 2000) {
        if (cluster.length > 1) result.add(cluster);
        cluster = [];
      }
      cluster.add(track);
    }
    if (cluster.length > 1) result.add(cluster);
  }
  return result;
}
