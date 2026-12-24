import '../../library/services/extra_tags.dart';
import 'dart:io';
import 'dart:isolate';
import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:file_picker/file_picker.dart';
import 'dart:async';
import 'package:image/image.dart' as img;
import '../../../core/app_paths.dart';
import '../../../core/file_paths.dart';
import '../../../core/local_log.dart';
import 'package:path/path.dart' as p;
import 'package:drift/drift.dart';
import 'package:electrowave/core/database/app_database.dart';

/// Audio containers the scanner picks up.
const Set<String> kAudioExtensions = {
  '.mp3',
  '.flac',
  '.m4a',
  '.ogg',
  '.wav',
  '.opus',
  '.aac',
  '.aiff',
  '.aif',
  '.wma',
  '.ape',
  '.wv',
  '.mka',
  '.dsf',
};

/// Cover images to look for next to the audio file when a track carries no
/// embedded art — the common layout for CD rips and Bandcamp downloads.
const List<String> kFolderArtNames = [
  'cover',
  'folder',
  'front',
  'album',
  'albumart',
  'artwork',
  'thumb',
];

const List<String> kFolderArtExtensions = ['.jpg', '.jpeg', '.png', '.webp'];

/// Plain tag data extracted in a worker isolate: tag parsing is synchronous
/// and would jank the UI on a large scan otherwise.
class ParsedTags {
  const ParsedTags({
    this.rating,
    this.albumArtist,
    this.title,
    this.artist,
    this.album,
    this.genre,
    this.durationMs = 0,
    this.artBytes,
    this.artMime,
    this.trackNumber,
    this.discNumber,
    this.year,
  });

  final int? rating;
  final String? albumArtist;
  final String? title;
  final String? artist;
  final String? album;
  final String? genre;
  final int durationMs;
  final Uint8List? artBytes;
  final String? artMime;
  final int? trackNumber;
  final int? discNumber;
  final int? year;
}

/// Top-level so it can run inside [Isolate.run].
ParsedTags parseTags(String filePath, {bool withImage = true}) {
  try {
    final meta = readMetadata(File(filePath), getImage: withImage);
    final raw = readAllMetadata(File(filePath), getImage: false);
    final extras =
        {'.m4a', '.mp4'}.contains(p.extension(filePath).toLowerCase())
        ? readMp4Identity(File(filePath))
        : <String, String>{};
    final String? albumArtist = switch (raw) {
      Mp3Metadata m => m.bandOrOrchestra,
      VorbisMetadata m =>
        m.albumArtist.firstOrNull ??
            m.unknowns['ALBUM ARTIST'] ??
            (m.unknowns['COMPILATION'] == '1' ? 'Various artists' : null),
      ApeMetadata m => m.albumArtist,
      Mp4Metadata _ =>
        extras['aART'] ?? (extras['cpil'] == '1' ? 'Various artists' : null),
      _ => null,
    };
    final popm = raw is Mp3Metadata ? readId3Rating(File(filePath)) : null;
    final picture = meta.pictures.isNotEmpty ? meta.pictures.first : null;
    return ParsedTags(
      rating: switch (raw) {
        Mp3Metadata _ when popm != null => switch (popm) {
          0 => 0,
          1 => 1,
          final n when n < 96 => 2,
          final n when n < 160 => 3,
          final n when n < 224 => 4,
          _ => 5,
        },
        Mp3Metadata m =>
          int.tryParse(m.customMetadata['RATING'] ?? '') == null
              ? null
              : ((int.parse(m.customMetadata['RATING']!)) / 20).round().clamp(
                  0,
                  5,
                ),
        VorbisMetadata m =>
          int.tryParse(m.unknowns['RATING'] ?? '') == null
              ? null
              : ((int.parse(m.unknowns['RATING']!)) / 20).round().clamp(0, 5),
        _ => null,
      },
      albumArtist: albumArtist,
      title: meta.title,
      artist: extras['\u00a9ART'] ?? meta.artist,
      album: meta.album,
      genre: meta.genres.isNotEmpty ? meta.genres.first : null,
      durationMs: meta.duration?.inMilliseconds ?? 0,
      artBytes: picture?.bytes,
      artMime: picture?.mimetype,
      trackNumber: meta.trackNumber,
      discNumber: meta.discNumber,
      year: meta.year?.year,
    );
  } catch (_) {
    return const ParsedTags(); // Unreadable tags: fall back to the filename.
  }
}

class ScanProgress {
  const ScanProgress({
    this.processed = 0,
    this.total = 0,
    this.running = false,
    this.errors = 0,
    this.cancelled = false,
  });
  final int processed, total, errors;
  final bool running, cancelled;
}

class MetadataScanner {
  MetadataScanner(this.db, {this.onProgress});
  final AppDatabase db;
  final void Function(ScanProgress)? onProgress;
  bool _cancelled = false;
  bool _running = false;
  void cancel() => _cancelled = true;

  Future<void> scanDirectory() async {
    final directory = await FilePicker.platform.getDirectoryPath();
    if (directory != null) await scanPaths([directory], reviveDeleted: true);
  }

  Future<void> scanSpecificFiles() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: kAudioExtensions.map((e) => e.substring(1)).toList(),
    );
    if (result != null) {
      await scanPaths(
        result.paths.whereType<String>().toList(),
        reviveDeleted: true,
      );
    }
  }

  Future<void> scanPaths(
    List<String> paths, {
    bool reviveDeleted = false,
  }) async {
    if (_running) return;
    _running = true;
    _cancelled = false;
    var done = 0, errors = 0;
    // By path key, so a file reached under two spellings is scanned once.
    final files = <String, String>{};
    final roots = <String>[];
    onProgress?.call(const ScanProgress(running: true));
    try {
      for (final path in paths) {
        if (_cancelled) break;
        if (await FileSystemEntity.isDirectory(path)) {
          roots.add(path);
          await for (final file in filesBelow(
            path,
            onError: (e, st) {
              errors++;
              LocalLog.write(e, st);
            },
          )) {
            if (_cancelled) break;
            if (kAudioExtensions.contains(
              p.extension(file.path).toLowerCase(),
            )) {
              final found = p.normalize(p.absolute(file.path));
              files[pathKey(found)] = found;
            }
          }
        } else if (kAudioExtensions.contains(p.extension(path).toLowerCase()) &&
            await File(path).exists()) {
          final found = p.normalize(p.absolute(path));
          files[pathKey(found)] = found;
        }
      }
      final dir = await appDataDirectory();
      final covers = await Directory(
        p.join(dir.path, 'covers'),
      ).create(recursive: true);
      final rows = await db.select(db.tracks).get();
      final existing = <String, Track>{};
      for (final track in rows) {
        final key = pathKey(track.filePath);
        // Older versions could store one file twice; prefer the visible row.
        if (existing[key]?.isDeleted ?? true) existing[key] = track;
      }
      final folderArt = <String, String?>{};
      for (final MapEntry(:key, value: path) in files.entries) {
        if (_cancelled) break;
        try {
          final stat = await File(path).stat();
          if (stat.type == FileSystemEntityType.notFound) continue;
          final old = existing[key];
          if (old != null &&
              old.modifiedMs == stat.modified.millisecondsSinceEpoch &&
              old.fileSize == stat.size &&
              !old.isMissing) {
            if (old.isDeleted && reviveDeleted) await db.restoreTrack(old.id);
          } else {
            final metadata = await Isolate.run(() => parseTags(path));
            final embedded = metadata.artBytes;
            final art =
                (embedded == null || embedded.isEmpty
                    ? null
                    : await _embeddedArt(embedded, covers)) ??
                await _folderArt(p.dirname(path), covers, folderArt);
            final values = TracksCompanion(
              // Paths differing only in case are one file on Windows.
              filePath: Value(old?.filePath ?? path),
              title: Value(
                _clean(metadata.title) ?? p.basenameWithoutExtension(path),
              ),
              artist: Value(_clean(metadata.artist) ?? 'Unknown Artist'),
              album: Value(_clean(metadata.album) ?? 'Unknown Album'),
              albumArtist: Value(_clean(metadata.albumArtist)),
              rating: metadata.rating == null
                  ? const Value.absent()
                  : Value(metadata.rating!),
              durationMs: Value(metadata.durationMs),
              genre: Value(_clean(metadata.genre)),
              coverArtPath: Value(art),
              trackNumber: Value(metadata.trackNumber),
              discNumber: Value(metadata.discNumber),
              year: Value(metadata.year),
              fileSize: Value(stat.size),
              modifiedMs: Value(stat.modified.millisecondsSinceEpoch),
              isMissing: const Value(false),
              isDeleted: Value(old?.isDeleted == true && !reviveDeleted),
              dateAdded: Value(old?.dateAdded ?? DateTime.now()),
            );
            if (old == null) {
              await db
                  .into(db.tracks)
                  .insert(values, mode: InsertMode.insertOrIgnore);
            } else {
              await (db.update(
                db.tracks,
              )..where((t) => t.id.equals(old.id))).write(values);
            }
          }
        } catch (e, st) {
          errors++;
          LocalLog.write(e, st);
        }
        done++;
        onProgress?.call(
          ScanProgress(
            processed: done,
            total: files.length,
            running: true,
            errors: errors,
          ),
        );
      }
      // Only inspect rows inside the requested roots. A cancelled scan must not
      // mark undiscovered files missing, and a soft delete stays a soft delete.
      if (!_cancelled) {
        final requested = {for (final path in paths) pathKey(p.absolute(path))};
        for (final track in rows) {
          final key = pathKey(track.filePath);
          if (files.containsKey(key)) continue;
          if (!requested.contains(key) &&
              !roots.any((root) => p.isWithin(root, track.filePath))) {
            continue;
          }
          final missing = !await File(track.filePath).exists();
          if (track.isMissing != missing) {
            await (db.update(db.tracks)..where((t) => t.id.equals(track.id)))
                .write(TracksCompanion(isMissing: Value(missing)));
          }
        }
      }
    } catch (e, st) {
      errors++;
      LocalLog.write(e, st);
    } finally {
      _running = false;
      onProgress?.call(
        ScanProgress(
          processed: done,
          total: files.length,
          errors: errors,
          cancelled: _cancelled,
        ),
      );
    }
  }

  String? _clean(String? value) =>
      value == null || value.trim().isEmpty ? null : value.trim();
  int _stableHash(String value) {
    var hash = 0;
    for (final code in value.codeUnits) {
      hash = (hash * 31 + code) & 0xffffffff;
    }
    return hash;
  }

  /// A 512 px JPEG of [bytes], the bytes themselves if the format is unknown, or
  /// null if the image is damaged. A bad cover must not cost the song its place
  /// in the library.
  static Future<Uint8List?> _thumbnail(Uint8List bytes) => Isolate.run(() {
    try {
      final decoded = img.decodeImage(bytes);
      return decoded == null
          ? bytes
          : img.encodeJpg(img.copyResize(decoded, width: 512), quality: 88);
    } catch (_) {
      return null;
    }
  });

  Future<String?> _embeddedArt(Uint8List bytes, Directory covers) async {
    // Hash based on bytes, independent of Dart's process hash seed.
    var hash = 2166136261;
    for (final byte in bytes) {
      hash = ((hash ^ byte) * 16777619) & 0xffffffff;
    }
    final image = File(p.join(covers.path, '${hash.toRadixString(16)}.jpg'));
    if (!await image.exists()) {
      final thumb = await _thumbnail(bytes);
      if (thumb == null) return null;
      await image.writeAsBytes(thumb);
    }
    return image.path;
  }

  Future<String?> _folderArt(
    String folder,
    Directory covers,
    Map<String, String?> cache,
  ) async {
    if (cache.containsKey(folder)) return cache[folder];
    String? result;
    try {
      final source = await _findFolderArt(folder);
      if (source != null) {
        final image = File(
          p.join(covers.path, 'folder_${_stableHash(source)}.jpg'),
        );
        if (!await image.exists() ||
            (await File(
              source,
            ).lastModified()).isAfter(await image.lastModified())) {
          final thumb = await _thumbnail(await File(source).readAsBytes());
          if (thumb != null) await image.writeAsBytes(thumb);
        }
        if (await image.exists()) result = image.path;
      }
    } catch (e, st) {
      LocalLog.write(e, st);
    }
    return cache[folder] = result;
  }

  Future<String?> _findFolderArt(String folder) async {
    final images = <String, String>{};
    await for (final entry in Directory(folder).list(followLinks: false)) {
      if (entry is File &&
          kFolderArtExtensions.contains(
            p.extension(entry.path).toLowerCase(),
          )) {
        images[p.basenameWithoutExtension(entry.path).toLowerCase()] =
            entry.path;
      }
    }
    for (final name in kFolderArtNames) {
      if (images.containsKey(name)) return images[name];
    }
    return null;
  }
}
