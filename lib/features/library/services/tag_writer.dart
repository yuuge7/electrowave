import '../../../core/app_paths.dart';
import '../../../core/local_log.dart';
import 'container_tags.dart';
import 'extra_tags.dart';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/database/app_database.dart' as db;
import '../../../main.dart';

/// Edited tag values. A null field means "leave this tag alone"; an empty text
/// or a zero number removes the tag.
class TagEdit {
  const TagEdit({
    this.albumArtist,
    this.rating,
    this.coverImagePath,
    this.title,
    this.artist,
    this.album,
    this.genre,
    this.trackNumber,
    this.discNumber,
    this.year,
  });

  final String? albumArtist;
  final int? rating;
  final String? coverImagePath;
  final String? title;
  final String? artist;
  final String? album;
  final String? genre;
  final int? trackNumber;
  final int? discNumber;
  final int? year;

  bool get isEmpty =>
      albumArtist == null &&
      rating == null &&
      coverImagePath == null &&
      title == null &&
      artist == null &&
      album == null &&
      genre == null &&
      trackNumber == null &&
      discNumber == null &&
      year == null;
}

/// Runs in a worker isolate: writing tags rewrites the file header and can
/// block for a noticeable moment on large files.
///
/// Returns false when the format has no place for some of the edited fields;
/// the others are written regardless.
bool writeTags(String path, TagEdit edit) {
  final file = File(path);
  final current = readAllMetadata(file, getImage: false);
  final image = edit.coverImagePath == null
      ? null
      : File(edit.coverImagePath!).readAsBytesSync();
  final mime = edit.coverImagePath?.toLowerCase().endsWith('.png') == true
      ? 'image/png'
      : 'image/jpeg';
  String number(int value, [int? total]) => value == 0
      ? ''
      : total == null
      ? '$value'
      : '$value/$total';

  if (current is Mp3Metadata) {
    final reader = file.openSync();
    final List<int> start;
    try {
      start = reader.readSync(3);
    } finally {
      reader.closeSync();
    }
    // A new ID3v2 tag hides an ID3v1 one, so take over what that one says.
    final v1Only = !(start.length == 3 && String.fromCharCodes(start) == 'ID3');
    writeId3Tags(
      path,
      textFrames: {
        if (v1Only) ...{
          'TIT2': current.songName ?? '',
          'TPE1': current.leadPerformer ?? '',
          'TALB': current.album ?? '',
          'TCON': current.genres.firstOrNull ?? '',
          'TRCK': number(current.trackNumber ?? 0),
          'TDRC': number(current.year ?? 0),
        },
        'TIT2': ?edit.title,
        'TPE1': ?edit.artist,
        'TALB': ?edit.album,
        'TPE2': ?edit.albumArtist,
        'TCON': ?edit.genre,
        if (edit.trackNumber case final n?)
          'TRCK': number(n, current.trackTotal),
        if (edit.discNumber case final n?) 'TPOS': number(n, current.totalDics),
        if (edit.year case final n?) 'TDRC': number(n),
      },
      rating: edit.rating,
      artwork: image,
      mime: mime,
    );
    return true;
  }
  if (current is Mp4Metadata) {
    writeMp4Tags(
      path,
      text: {
        '©nam': ?edit.title,
        '©ART': ?edit.artist,
        '©alb': ?edit.album,
        'aART': ?edit.albumArtist,
        '©gen': ?edit.genre,
        if (edit.year case final n?) '©day': number(n),
      },
      numbers: {'trkn': ?edit.trackNumber, 'disk': ?edit.discNumber},
      artwork: image,
      mime: mime,
    );
    return edit.rating == null;
  }
  if (current is VorbisMetadata) {
    // Other Vorbis containers (Ogg, Opus) never get here, see TagWriter.
    writeFlacTags(
      path,
      comments: {
        'TITLE': ?edit.title,
        'ARTIST': ?edit.artist,
        'ALBUM': ?edit.album,
        if (edit.albumArtist case final name?) ...{
          'ALBUMARTIST': name,
          'ALBUM ARTIST': '',
          'ALBUM_ARTIST': '',
        },
        'GENRE': ?edit.genre,
        if (edit.trackNumber case final n?) 'TRACKNUMBER': number(n),
        if (edit.discNumber case final n?) 'DISCNUMBER': number(n),
        if (edit.year case final n?) ...{'DATE': number(n), 'YEAR': ''},
        if (edit.rating case final n?) 'RATING': '${n * 20}',
      },
      artwork: image,
      mime: mime,
    );
    return true;
  }

  final isWav = current is RiffMetadata;
  if (isWav) ensureWavInfo(path);
  updateMetadata(file, (metadata) {
    if (metadata is ApeMetadata && edit.albumArtist != null) {
      metadata.albumArtist = _orNull(edit.albumArtist);
    }
    if (image != null && !isWav) {
      metadata.setPictures([Picture(image, mime, PictureType.coverFront)]);
    }
    if (edit.title != null) metadata.setTitle(_orNull(edit.title));
    if (edit.artist != null) metadata.setArtist(_orNull(edit.artist));
    if (edit.album != null) metadata.setAlbum(_orNull(edit.album));
    if (edit.genre != null) {
      metadata.setGenres([if (edit.genre!.isNotEmpty) edit.genre!]);
    }
    if (edit.trackNumber case final n?) {
      metadata.setTrackNumber(n == 0 ? null : n);
    }
    if (edit.discNumber case final n?) {
      metadata.setCD(
        n == 0 ? null : n,
        metadata is ApeMetadata ? metadata.discTotal : null,
      );
    }
    if (edit.year case final n?) metadata.setYear(n == 0 ? null : DateTime(n));
  });
  return edit.rating == null &&
      (!isWav ||
          (edit.albumArtist == null &&
              edit.discNumber == null &&
              image == null));
}

String? _orNull(String? text) => text == null || text.isEmpty ? null : text;
int? _positive(int? number) => number == null || number <= 0 ? null : number;

/// Applies tag edits to the audio file and the library row.
///
/// The library is always updated, even when the file write fails (read-only
/// storage, an unsupported container, a format the writer can't round-trip) —
/// otherwise a failed write would leave the user with no way to fix bad tags.
class TagWriter {
  TagWriter(this.database);

  final db.AppDatabase database;

  /// Returns null on full success, or a message describing why the file itself
  /// could not be updated while the library was.
  Future<String?> apply(db.Track track, TagEdit edit) async {
    String? fileError;
    String? libraryCover;
    if (edit.coverImagePath != null) {
      final image = File(edit.coverImagePath!);
      final stat = await image.stat();
      final folder = await Directory(
        p.join((await appDataDirectory()).path, 'covers'),
      ).create(recursive: true);
      final name =
          'custom_${image.path.hashCode.abs()}_${stat.modified.millisecondsSinceEpoch}_${stat.size}${p.extension(image.path)}';
      final target = File(p.join(folder.path, name));
      if (!await target.exists()) await image.copy(target.path);
      libraryCover = target.path;
    }

    // There is a writer for these containers only. Say so up front: otherwise
    // the edit would look like it stuck and be undone by a later rescan.
    final extension = p.extension(track.filePath).toLowerCase();
    if (!{
      '.mp3',
      '.flac',
      '.m4a',
      '.mp4',
      '.wav',
      '.ape',
    }.contains(extension)) {
      fileError =
          'Library updated, but ${extension.replaceFirst('.', '').toUpperCase()} '
          'files cannot have their tags rewritten — if the file changes, a '
          'rescan will restore its own tags.';
    } else {
      try {
        final path = track.filePath;
        final complete = await Isolate.run(() {
          final temp = File('$path.ewtag');
          try {
            File(path).copySync(temp.path);
            final complete = writeTags(temp.path, edit);
            temp.renameSync(path);
            return complete;
          } finally {
            if (temp.existsSync()) temp.deleteSync();
          }
        });
        if (!complete) {
          fileError =
              'Tags saved. This file format has no place for some of the '
              'fields, so those were only saved in the library.';
        }
      } catch (e, st) {
        LocalLog.write(e, st);
        fileError =
            'Library updated, but the file tags could not be written '
            '(${e.runtimeType})';
      }
    }

    await database.updateTrackTags(
      track.id,
      title: edit.title == null ? const Value.absent() : Value(edit.title!),
      artist: edit.artist == null ? const Value.absent() : Value(edit.artist!),
      album: edit.album == null ? const Value.absent() : Value(edit.album!),
      genre: edit.genre == null
          ? const Value.absent()
          : Value(_orNull(edit.genre)),
      trackNumber: edit.trackNumber == null
          ? const Value.absent()
          : Value(_positive(edit.trackNumber)),
      discNumber: edit.discNumber == null
          ? const Value.absent()
          : Value(_positive(edit.discNumber)),
      year: edit.year == null
          ? const Value.absent()
          : Value(_positive(edit.year)),
    );

    final stat = await File(track.filePath).stat();
    final exists = stat.type != FileSystemEntityType.notFound;
    await (database.update(
      database.tracks,
    )..where((t) => t.id.equals(track.id))).write(
      db.TracksCompanion(
        albumArtist: edit.albumArtist == null
            ? const Value.absent()
            : Value(_orNull(edit.albumArtist)),
        rating: edit.rating == null
            ? const Value.absent()
            : Value(edit.rating!.clamp(0, 5)),
        coverArtPath: edit.coverImagePath == null
            ? const Value.absent()
            : Value(libraryCover),
        // Avoid a watcher immediately overwriting a deliberate library-only edit.
        modifiedMs: Value(
          exists ? stat.modified.millisecondsSinceEpoch : track.modifiedMs,
        ),
        fileSize: Value(exists ? stat.size : track.fileSize),
      ),
    );

    return fileError;
  }
}

final tagWriterProvider = Provider<TagWriter>(
  (ref) => TagWriter(ref.watch(databaseProvider)),
);
