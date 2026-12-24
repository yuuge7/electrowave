import 'dart:io';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import '../app_paths.dart';
import '../smart_rules.dart';
import 'package:path/path.dart' as p;

part 'app_database.g.dart';

// --- TABLE DEFINITIONS ---

class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get filePath => text()();
  TextColumn get title => text()();
  TextColumn get artist => text()();
  TextColumn get album => text()();
  TextColumn get albumArtist => text().nullable()();
  IntColumn get fileSize => integer().nullable()();
  IntColumn get modifiedMs => integer().nullable()();
  BoolColumn get isMissing => boolean().withDefault(const Constant(false))();
  IntColumn get rating => integer().withDefault(const Constant(0))();
  RealColumn get replayGainDb => real().nullable()();
  IntColumn get durationMs => integer()();
  TextColumn get coverArtPath => text().nullable()();
  TextColumn get genre => text().nullable()();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();

  // Tag numbering, used to play albums in their real running order.
  IntColumn get trackNumber => integer().nullable()();
  IntColumn get discNumber => integer().nullable()();
  IntColumn get year => integer().nullable()();

  /// Nullable rather than defaulted: SQLite refuses a non-constant default on
  /// ALTER TABLE ADD COLUMN, so rows that predate this column stay null and
  /// simply sort last in "Recently added".
  DateTimeColumn get dateAdded => dateTime().nullable()();

  IntColumn get totalPlayCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastPlayed => dateTime().nullable()();
  BoolColumn get isFavorite => boolean().withDefault(const Constant(false))();
}

class Playlists extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get folder => text().nullable()();
  TextColumn get rulesJson => text().nullable()();
}

class PlaylistTracks extends Table {
  IntColumn get playlistId => integer()();
  IntColumn get trackId => integer()();

  /// Manual running order inside the playlist.
  IntColumn get position => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {playlistId, trackId};
}

// NEW: Tracks every single time a song is played so we can build historical stats
class PlaybackHistory extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get trackId => integer()();
  DateTimeColumn get playedAt => dateTime()(); // Logs the exact date and time
}

/// Measured listening time: one row per stretch of a track actually played.
///
/// Deliberately separate from [PlaybackHistory], which records *that* a play
/// happened — every stat built on it multiplies those rows by the track's full
/// duration, so a track skipped after ten seconds counts the same as one heard
/// to the end. This table counts the audio that really came out.
@DataClassName('ListeningSessionEntry')
class ListeningSessions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get trackId => integer()();
  DateTimeColumn get startedAt => dateTime().withDefault(currentDateAndTime)();
  IntColumn get listenedMs => integer().withDefault(const Constant(0))();
}

// --- DATABASE CLASS ---

/// How the library list is ordered.
enum LibrarySort { title, artist, dateAdded, playCount }

/// Album grouping row, aggregated straight from the tracks table — there are
/// no album/artist tables, so identity is the name text.
class AlbumSummary {
  const AlbumSummary({
    required this.album,
    required this.artist,
    required this.trackCount,
    required this.totalMs,
    this.coverArtPath,
  });

  final String album;

  /// Single artist when the album has one, 'Various artists' otherwise.
  final String artist;
  final int trackCount;
  final int totalMs;
  final String? coverArtPath;
}

class ArtistSummary {
  const ArtistSummary({
    required this.artist,
    required this.trackCount,
    required this.albumCount,
    required this.totalMs,
    this.coverArtPath,
  });

  final String artist;
  final int trackCount;
  final int albumCount;
  final int totalMs;
  final String? coverArtPath;
}

/// One directory containing audio files, derived from track file paths.
class FolderSummary {
  const FolderSummary({
    required this.path,
    required this.name,
    required this.trackCount,
  });

  final String path;
  final String name;
  final int trackCount;
}

/// Measured listening time for one track, from [ListeningSessions].
class TrackListeningStat {
  const TrackListeningStat({required this.track, required this.listenedMs});

  final Track track;
  final int listenedMs;
}

/// Everything Stats → Songs shows for one track over a date range.
class SongStat {
  const SongStat({
    required this.track,
    required this.plays,
    required this.listenedMs,
    required this.starts,
    required this.skips,
    this.firstPlayed,
    this.lastPlayed,
  });

  final Track track;

  /// Plays booked by the scrobbler (a quarter of the track actually heard).
  final int plays;

  /// Audio that really came out, from [ListeningSessions].
  final int listenedMs;

  /// Times the track was started and played for at least a second.
  final int starts;

  /// Of those, the ones abandoned before a quarter was heard.
  final int skips;

  final DateTime? firstPlayed;
  final DateTime? lastPlayed;
}

@DriftDatabase(
  tables: [
    Tracks,
    Playlists,
    PlaylistTracks,
    PlaybackHistory,
    ListeningSessions,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : _production = true, super(_openConnection());

  AppDatabase.forTesting(super.e) : _production = false;
  final bool _production;

  @override
  int get schemaVersion => 8;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onCreate: (Migrator m) async {
        await transaction(() async {
          await m.createAll();
          await _createIndexes();
          await customStatement('PRAGMA user_version = $schemaVersion');
        });
      },
      beforeOpen: (_) async {
        if (!_production) return;
        final root = await appDataDirectory();
        final paths = await customSelect(
          "SELECT DISTINCT cover_art_path FROM tracks WHERE cover_art_path LIKE '%local_player_covers%'",
        ).get();
        await transaction(() async {
          for (final row in paths) {
            final old = row.read<String>('cover_art_path');
            final cover = File(
              p.join(root.path, 'covers', old.split(RegExp(r'[/\\]')).last),
            );
            if (await cover.exists()) {
              await (update(tracks)..where((t) => t.coverArtPath.equals(old)))
                  .write(TracksCompanion(coverArtPath: Value(cover.path)));
            }
          }
        });
      },
      onUpgrade: (Migrator m, int from, int to) async {
        await transaction(() async {
          if (from < 2) {
            await m.addColumn(tracks, tracks.coverArtPath);
          }
          if (from < 3) {
            await m.addColumn(tracks, tracks.genre);
          }
          if (from < 4) {
            await m.createTable(playlists);
            await m.createTable(playlistTracks);
          }
          if (from < 5) {
            await m.createTable(playbackHistory);
          }
          if (from < 6) {
            await m.addColumn(tracks, tracks.isDeleted);
          }
          if (from < 7) {
            await m.addColumn(tracks, tracks.trackNumber);
            await m.addColumn(tracks, tracks.discNumber);
            await m.addColumn(tracks, tracks.year);
            await m.addColumn(tracks, tracks.dateAdded);
            await m.addColumn(tracks, tracks.totalPlayCount);
            await m.addColumn(tracks, tracks.lastPlayed);
            await m.addColumn(tracks, tracks.isFavorite);
            if (from >= 4) {
              await m.addColumn(playlistTracks, playlistTracks.position);
            }
            await m.createTable(listeningSessions);

            // Play counts existed only as history rows until now; rebuild them
            // so "Most played" and "Recently played" work from day one.
            await customStatement('''
            UPDATE tracks SET
              total_play_count =
                (SELECT COUNT(*) FROM playback_history h WHERE h.track_id = tracks.id),
              last_played =
                (SELECT MAX(h.played_at) FROM playback_history h WHERE h.track_id = tracks.id)
          ''');

            // Every existing playlist row landed on position 0; give them the
            // order they were inserted in.
            await customStatement('''
            UPDATE playlist_tracks SET position = (
              SELECT COUNT(*) FROM playlist_tracks older
              WHERE older.playlist_id = playlist_tracks.playlist_id
                AND older.rowid < playlist_tracks.rowid
            )
          ''');
          }
          if (from < 8) {
            for (final column in [
              tracks.albumArtist,
              tracks.fileSize,
              tracks.modifiedMs,
              tracks.isMissing,
              tracks.rating,
              tracks.replayGainDb,
            ]) {
              await m.addColumn(tracks, column);
            }
            if (from >= 4) {
              await m.addColumn(playlists, playlists.folder);
              await m.addColumn(playlists, playlists.rulesJson);
            }
            await _mergeDuplicatePaths();
            await _createIndexes();
          }
          await customStatement('PRAGMA user_version = $to');
        });
      },
    );
  }

  Future<void> _createIndexes() async {
    for (final sql in [
      'CREATE UNIQUE INDEX IF NOT EXISTS tracks_path_unique ON tracks(file_path)',
      'CREATE INDEX IF NOT EXISTS history_track_date ON playback_history(track_id, played_at)',
      'CREATE INDEX IF NOT EXISTS history_date ON playback_history(played_at)',
      'CREATE INDEX IF NOT EXISTS sessions_track_date ON listening_sessions(track_id, started_at)',
      'CREATE INDEX IF NOT EXISTS tracks_album_artist ON tracks(album, album_artist)',
      'CREATE INDEX IF NOT EXISTS tracks_genre_year ON tracks(genre, year)',
    ]) {
      await customStatement(sql);
    }
  }

  /// Merge references before enforcing uniqueness; never discard listening data.
  Future<void> _mergeDuplicatePaths() async {
    final duplicates = await customSelect(
      'SELECT file_path FROM tracks GROUP BY file_path HAVING COUNT(*) > 1',
    ).get();
    for (final duplicate in duplicates) {
      final rows =
          await (select(tracks)
                ..where(
                  (t) => t.filePath.equals(duplicate.read<String>('file_path')),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();
      final keep = rows.first;
      for (final extra in rows.skip(1)) {
        await customStatement(
          'UPDATE playback_history SET track_id = ? WHERE track_id = ?',
          [keep.id, extra.id],
        );
        await customStatement(
          'UPDATE listening_sessions SET track_id = ? WHERE track_id = ?',
          [keep.id, extra.id],
        );
        await customStatement(
          'UPDATE OR IGNORE playlist_tracks SET track_id = ? WHERE track_id = ?',
          [keep.id, extra.id],
        );
        await customStatement(
          'DELETE FROM playlist_tracks WHERE track_id = ?',
          [extra.id],
        );
        await customStatement(
          'UPDATE tracks SET is_favorite = MAX(is_favorite, ?), rating = MAX(rating, ?), is_deleted = MIN(is_deleted, ?) WHERE id = ?',
          [
            extra.isFavorite ? 1 : 0,
            extra.rating,
            extra.isDeleted ? 1 : 0,
            keep.id,
          ],
        );
        await customStatement('DELETE FROM tracks WHERE id = ?', [extra.id]);
      }
      await customStatement(
        'UPDATE tracks SET total_play_count = (SELECT COUNT(*) FROM playback_history WHERE track_id = ?), last_played = (SELECT MAX(played_at) FROM playback_history WHERE track_id = ?) WHERE id = ?',
        [keep.id, keep.id, keep.id],
      );
    }
  }

  /// Substring match on what the user typed: "100%" is not a pattern.
  static Expression<bool> _contains(Expression<String> column, String text) {
    final literal = text.trim().replaceAllMapped(
      RegExp(r'[\\%_]'),
      (match) => '\\${match[0]}',
    );
    return coalesce([
      column.like('%$literal%', escapeChar: r'\'),
      const Constant(false),
    ]);
  }

  // -------------------------------------------------------------------------
  // Library
  // -------------------------------------------------------------------------

  /// Active library rows, filtered and ordered in SQL.
  Stream<List<Track>> watchLibrary({
    String search = '',
    LibrarySort sort = LibrarySort.title,
  }) {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));

    if (search.trim().isNotEmpty) {
      query.where(
        (t) =>
            _contains(t.title, search) |
            _contains(t.artist, search) |
            _contains(t.album, search) |
            _contains(t.albumArtist, search),
      );
    }

    switch (sort) {
      case LibrarySort.title:
        query.orderBy([
          (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
        ]);
      case LibrarySort.artist:
        query.orderBy([
          (t) => OrderingTerm.asc(t.artist.collate(Collate.noCase)),
          (t) => OrderingTerm.asc(t.album.collate(Collate.noCase)),
          (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
        ]);
      case LibrarySort.dateAdded:
        query.orderBy([
          (t) => OrderingTerm.desc(t.dateAdded),
          (t) => OrderingTerm.desc(t.id),
        ]);
      case LibrarySort.playCount:
        query.orderBy([
          (t) => OrderingTerm.desc(t.totalPlayCount),
          (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
        ]);
    }

    return query.watch();
  }

  Future<Track?> trackById(int id) =>
      (select(tracks)..where((t) => t.id.equals(id))).getSingleOrNull();

  Stream<Set<int>> watchUnavailableIds() {
    final query = selectOnly(tracks)
      ..addColumns([tracks.id])
      ..where(tracks.isDeleted.equals(true) | tracks.isMissing.equals(true));
    return query.watch().map(
      (rows) => {for (final row in rows) row.read(tracks.id)!},
    );
  }

  /// Live row for one track, so a screen holding a Track snapshot (the player
  /// bar, for instance) still reflects favourite and tag edits.
  Stream<Track?> watchTrackById(int id) =>
      (select(tracks)..where((t) => t.id.equals(id))).watchSingleOrNull();

  /// Edit tags in the library. Only non-absent fields are written, so a caller
  /// can update one field without clobbering the rest.
  Future<void> updateTrackTags(
    int trackId, {
    Value<String> title = const Value.absent(),
    Value<String> artist = const Value.absent(),
    Value<String> album = const Value.absent(),
    Value<String?> genre = const Value.absent(),
    Value<int?> trackNumber = const Value.absent(),
    Value<int?> discNumber = const Value.absent(),
    Value<int?> year = const Value.absent(),
  }) {
    return (update(tracks)..where((t) => t.id.equals(trackId))).write(
      TracksCompanion(
        title: title,
        artist: artist,
        album: album,
        genre: genre,
        trackNumber: trackNumber,
        discNumber: discNumber,
        year: year,
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Favorites and smart lists
  // -------------------------------------------------------------------------

  Future<void> setFavorite(int trackId, bool favorite) =>
      (update(tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion(isFavorite: Value(favorite)),
      );

  Stream<List<Track>> watchFavorites() {
    return (select(tracks)
          ..where((t) => t.isDeleted.equals(false) & t.isFavorite.equals(true))
          ..orderBy([
            (t) => OrderingTerm.asc(t.artist.collate(Collate.noCase)),
            (t) => OrderingTerm.asc(t.album.collate(Collate.noCase)),
            (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
          ]))
        .watch();
  }

  Stream<List<Track>> watchRecentlyAdded({int limit = 100}) {
    return (select(tracks)
          ..where((t) => t.isDeleted.equals(false) & t.dateAdded.isNotNull())
          ..orderBy([(t) => OrderingTerm.desc(t.dateAdded)])
          ..limit(limit))
        .watch();
  }

  Stream<List<Track>> watchRecentlyPlayed({int limit = 100}) {
    return (select(tracks)
          ..where((t) => t.isDeleted.equals(false) & t.lastPlayed.isNotNull())
          ..orderBy([(t) => OrderingTerm.desc(t.lastPlayed)])
          ..limit(limit))
        .watch();
  }

  Stream<List<Track>> watchMostPlayed({int limit = 100}) {
    return (select(tracks)
          ..where(
            (t) =>
                t.isDeleted.equals(false) &
                t.totalPlayCount.isBiggerThanValue(0),
          )
          ..orderBy([
            (t) => OrderingTerm.desc(t.totalPlayCount),
            (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
          ])
          ..limit(limit))
        .watch();
  }

  // -------------------------------------------------------------------------
  // Albums / artists / folders
  // -------------------------------------------------------------------------

  /// Albums are grouped by album name only. Grouping by (album, artist) would
  /// split compilations and albums with featured guests into one row per
  /// artist, so the artist shown is the single artist when the album has one
  /// and 'Various artists' otherwise.
  Stream<List<AlbumSummary>> watchAlbums({String search = ''}) {
    final count = tracks.id.count();
    final totalMs = tracks.durationMs.sum();
    final art = tracks.coverArtPath.max();
    final anyArtist = tracks.artist.min();
    final artistCount = tracks.artist.count(distinct: true);
    final identity = coalesce([tracks.albumArtist, tracks.artist]);

    final query = selectOnly(tracks)
      ..addColumns([
        tracks.album,
        identity,
        count,
        totalMs,
        art,
        anyArtist,
        artistCount,
      ])
      ..where(tracks.isDeleted.equals(false))
      ..groupBy(
        [tracks.album, identity],
        // Per album, not per track: a match on one guest artist must not make
        // the album look like it only has that one song.
        having: search.trim().isEmpty
            ? null
            : tracks.id
                  .count(
                    filter:
                        _contains(tracks.album, search) |
                        _contains(tracks.artist, search) |
                        _contains(tracks.albumArtist, search),
                  )
                  .isBiggerThanValue(0),
      )
      ..orderBy([OrderingTerm.asc(tracks.album.collate(Collate.noCase))]);

    return query.map((row) {
      final distinctArtists = row.read(artistCount) ?? 0;
      return AlbumSummary(
        album: row.read(tracks.album) ?? '',
        artist:
            row.read(identity) ??
            (distinctArtists > 1
                ? 'Various artists'
                : (row.read(anyArtist) ?? '')),
        trackCount: row.read(count) ?? 0,
        totalMs: row.read(totalMs) ?? 0,
        coverArtPath: row.read(art),
      );
    }).watch();
  }

  Stream<List<ArtistSummary>> watchArtists({String search = ''}) {
    final count = tracks.id.count();
    final albumCount = tracks.album.count(distinct: true);
    final totalMs = tracks.durationMs.sum();
    final art = tracks.coverArtPath.max();

    final query = selectOnly(tracks)
      ..addColumns([tracks.artist, count, albumCount, totalMs, art])
      ..where(tracks.isDeleted.equals(false))
      ..groupBy([tracks.artist])
      ..orderBy([OrderingTerm.asc(tracks.artist.collate(Collate.noCase))]);

    if (search.trim().isNotEmpty) {
      query.where(_contains(tracks.artist, search));
    }

    return query
        .map(
          (row) => ArtistSummary(
            artist: row.read(tracks.artist) ?? '',
            trackCount: row.read(count) ?? 0,
            albumCount: row.read(albumCount) ?? 0,
            totalMs: row.read(totalMs) ?? 0,
            coverArtPath: row.read(art),
          ),
        )
        .watch();
  }

  /// Album running order: disc, then track number, falling back to title for
  /// files whose tags carry no numbering.
  Stream<List<Track>> watchAlbumTracks(String album, {String? albumArtist}) {
    return (select(tracks)
          ..where(
            (t) =>
                t.isDeleted.equals(false) &
                t.album.equals(album) &
                (albumArtist == null
                    ? const Constant(true)
                    : coalesce([t.albumArtist, t.artist]).equals(albumArtist)),
          )
          ..orderBy([
            (t) => OrderingTerm.asc(t.discNumber),
            (t) => OrderingTerm.asc(t.trackNumber),
            (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
          ]))
        .watch();
  }

  Stream<List<Track>> watchArtistTracks(String artist) {
    return (select(tracks)
          ..where((t) => t.isDeleted.equals(false) & t.artist.equals(artist))
          ..orderBy([
            (t) => OrderingTerm.asc(t.album.collate(Collate.noCase)),
            (t) => OrderingTerm.asc(t.discNumber),
            (t) => OrderingTerm.asc(t.trackNumber),
            (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
          ]))
        .watch();
  }

  /// Grouped in Dart rather than SQL: SQLite has no dirname, and doing it here
  /// handles both path separators consistently.
  Stream<List<FolderSummary>> watchFolders() {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));
    return query.watch().map((rows) {
      final counts = <String, int>{};
      for (final row in rows) {
        final dir = p.dirname(row.filePath);
        counts[dir] = (counts[dir] ?? 0) + 1;
      }
      final folders = [
        for (final entry in counts.entries)
          FolderSummary(
            path: entry.key,
            name: p.basename(entry.key),
            trackCount: entry.value,
          ),
      ];
      folders.sort(
        (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
      );
      return folders;
    });
  }

  Stream<List<Track>> watchFolderTracks(String folderPath) {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));
    return query.watch().map((rows) {
      final inFolder = [
        for (final row in rows)
          if (p.dirname(row.filePath) == folderPath) row,
      ];
      inFolder.sort((a, b) {
        final disc = (a.discNumber ?? 0).compareTo(b.discNumber ?? 0);
        if (disc != 0) return disc;
        final track = (a.trackNumber ?? 0).compareTo(b.trackNumber ?? 0);
        if (track != 0) return track;
        return a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
      return inFolder;
    });
  }

  Stream<List<Track>> watchRules(SmartRules rules) => watchLibrary().map(
    (rows) => rows.where((track) => rules.matches(track)).toList(),
  );

  Stream<List<Track>> watchGenre(String genre) => (select(
    tracks,
  )..where((t) => t.isDeleted.equals(false) & t.genre.equals(genre))).watch();

  Stream<List<Track>> watchYear(int year) => (select(
    tracks,
  )..where((t) => t.isDeleted.equals(false) & t.year.equals(year))).watch();

  Future<void> softDeleteMany(List<int> ids, {bool deleted = true}) async {
    await transaction(() async {
      for (final id in ids) {
        await (update(tracks)..where((t) => t.id.equals(id))).write(
          TracksCompanion(isDeleted: Value(deleted)),
        );
      }
    });
  }

  Future<void> setRating(int id, int rating) =>
      (update(tracks)..where((t) => t.id.equals(id))).write(
        TracksCompanion(rating: Value(rating.clamp(0, 5))),
      );

  // -------------------------------------------------------------------------
  // Removed tracks (soft-deleted)
  // -------------------------------------------------------------------------

  Stream<List<Track>> watchDeletedTracks() {
    return (select(tracks)
          ..where((t) => t.isDeleted.equals(true))
          ..orderBy([(t) => OrderingTerm.asc(t.title.collate(Collate.noCase))]))
        .watch();
  }

  Future<void> restoreTrack(int trackId) =>
      (update(tracks)..where((t) => t.id.equals(trackId))).write(
        const TracksCompanion(isDeleted: Value(false)),
      );

  /// Permanently drop a library row and everything referencing it. Does not
  /// touch the audio file on disk.
  Future<void> purgeTrack(int trackId) async {
    await transaction(() async {
      await (delete(
        playlistTracks,
      )..where((pt) => pt.trackId.equals(trackId))).go();
      await (delete(
        playbackHistory,
      )..where((h) => h.trackId.equals(trackId))).go();
      await (delete(
        listeningSessions,
      )..where((s) => s.trackId.equals(trackId))).go();
      await (delete(tracks)..where((t) => t.id.equals(trackId))).go();
    });
  }

  Future<int> emptyTrash() => transaction(() async {
    final removed = await (select(
      tracks,
    )..where((t) => t.isDeleted.equals(true))).get();
    for (final track in removed) {
      await purgeTrack(track.id);
    }
    return removed.length;
  });

  /// Drops every track, playlist and statistic. All or nothing: a half-cleared
  /// library would keep playlists full of songs that no longer exist.
  Future<void> clearLibrary() => transaction(() async {
    await delete(listeningSessions).go();
    await delete(playbackHistory).go();
    await delete(playlistTracks).go();
    await delete(playlists).go();
    await delete(tracks).go();
  });

  // -------------------------------------------------------------------------
  // Play tracking
  // -------------------------------------------------------------------------

  /// Logs a play: a history row for the stats, plus the running count and
  /// last-played stamp the smart lists sort on.
  Future<void> recordPlay(int trackId) async {
    await transaction(() async {
      await into(playbackHistory).insert(
        PlaybackHistoryCompanion.insert(
          trackId: trackId,
          playedAt: DateTime.now(),
        ),
      );
      await (update(tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion.custom(
          totalPlayCount: tracks.totalPlayCount + const Constant(1),
          lastPlayed: Variable<DateTime>(DateTime.now()),
        ),
      );
    });
  }

  Future<void> clearPlayHistory() async {
    await transaction(() async {
      await delete(playbackHistory).go();
      await delete(listeningSessions).go();
      await update(tracks).write(
        const TracksCompanion(
          totalPlayCount: Value(0),
          lastPlayed: Value(null),
        ),
      );
    });
  }

  /// Opens a row for the stretch of [trackId] about to be played and returns
  /// its id; the caller tops up [saveListenedMs] as audio actually comes out.
  ///
  /// [startedAt] defaults to now. The caller passes it explicitly because the
  /// row is only opened on the first flush, which can be a good while after
  /// the audio started — and the date is what the monthly/yearly stats filter
  /// on.
  Future<int> startListeningSession(int trackId, {DateTime? startedAt}) =>
      into(listeningSessions).insert(
        ListeningSessionsCompanion(
          trackId: Value(trackId),
          startedAt: startedAt == null
              ? const Value.absent()
              : Value(startedAt),
        ),
      );

  /// Absolute value, not a delta — the caller owns the running total, so a
  /// dropped write costs precision rather than corrupting the count.
  Future<void> saveListenedMs(int sessionId, int listenedMs) =>
      (update(listeningSessions)..where((s) => s.id.equals(sessionId))).write(
        ListeningSessionsCompanion(listenedMs: Value(listenedMs)),
      );

  Expression<bool> _listenedInRange(DateTime? from, DateTime? to) {
    Expression<bool> expr = const Constant(true);
    if (from != null) {
      expr = expr & listeningSessions.startedAt.isBiggerOrEqualValue(from);
    }
    if (to != null) {
      expr = expr & listeningSessions.startedAt.isSmallerThanValue(to);
    }
    return expr;
  }

  /// Tracks by measured listening time. Unlike the play-count leaderboards
  /// this counts the audio that actually played, so a track left on repeat
  /// outranks one that was started and skipped many times.
  Stream<List<TrackListeningStat>> watchTracksByListeningTime({
    DateTime? from,
    DateTime? to,
    int limit = 10,
  }) {
    final listened = listeningSessions.listenedMs.sum();
    final query =
        select(tracks).join([
            innerJoin(
              listeningSessions,
              listeningSessions.trackId.equalsExp(tracks.id),
              useColumns: false,
            ),
          ])
          ..addColumns([listened])
          ..where(_listenedInRange(from, to))
          ..groupBy([tracks.id])
          ..orderBy([OrderingTerm.desc(listened)])
          ..limit(limit);
    return query
        .map(
          (row) => TrackListeningStat(
            track: row.readTable(tracks),
            listenedMs: row.read(listened) ?? 0,
          ),
        )
        .watch();
  }

  /// Measured counterpart to the play-count based total listening time.
  Stream<int> watchTotalListenedMs({DateTime? from, DateTime? to}) {
    final total = listeningSessions.listenedMs.sum();
    final query = selectOnly(listeningSessions)
      ..addColumns([total])
      ..where(_listenedInRange(from, to));
    return query.map((row) => row.read(total) ?? 0).watchSingle();
  }

  /// One row per library track with its numbers for `[from, to)`.
  ///
  /// Tracks with no activity in the range come back with zeros rather than
  /// being dropped, so the per-song table really lists every song.
  Stream<List<SongStat>> watchSongStats({DateTime? from, DateTime? to}) {
    final variables = <Variable<Object>>[];

    String rangeFilter(String column) {
      final parts = <String>[];
      if (from != null) {
        parts.add('$column >= ?');
        variables.add(Variable<DateTime>(from));
      }
      if (to != null) {
        parts.add('$column < ?');
        variables.add(Variable<DateTime>(to));
      }
      return parts.isEmpty ? '' : 'WHERE ${parts.join(' AND ')}';
    }

    // Built in placeholder order: history first, then sessions.
    final historyWhere = rangeFilter('played_at');
    final sessionWhere = rangeFilter('ls.started_at');

    return customSelect(
      '''
      SELECT t.*,
        COALESCE(h.plays, 0) AS stat_plays,
        h.first_played AS stat_first_played,
        h.last_played AS stat_last_played,
        COALESCE(s.listened, 0) AS stat_listened,
        COALESCE(s.starts, 0) AS stat_starts,
        COALESCE(s.skips, 0) AS stat_skips
      FROM tracks t
      LEFT JOIN (
        SELECT track_id, COUNT(*) AS plays,
          MIN(played_at) AS first_played, MAX(played_at) AS last_played
        FROM playback_history
        $historyWhere
        GROUP BY track_id
      ) h ON h.track_id = t.id
      LEFT JOIN (
        SELECT ls.track_id, SUM(ls.listened_ms) AS listened, COUNT(*) AS starts,
          SUM(CASE WHEN ls.listened_ms * 4 < st.duration_ms THEN 1 ELSE 0 END)
            AS skips
        FROM listening_sessions ls
        INNER JOIN tracks st ON st.id = ls.track_id
        $sessionWhere
        GROUP BY ls.track_id
      ) s ON s.track_id = t.id
      WHERE t.is_deleted = 0
      ''',
      variables: variables,
      readsFrom: {tracks, playbackHistory, listeningSessions},
    ).watch().map(
      (rows) => [
        for (final row in rows)
          SongStat(
            track: tracks.map(row.data),
            plays: row.read<int>('stat_plays'),
            listenedMs: row.read<int>('stat_listened'),
            starts: row.read<int>('stat_starts'),
            skips: row.read<int>('stat_skips'),
            firstPlayed: row.readNullable<DateTime>('stat_first_played'),
            lastPlayed: row.readNullable<DateTime>('stat_last_played'),
          ),
      ],
    );
  }

  /// Every booked play of one track, oldest first.
  Stream<List<DateTime>> watchPlayTimes(int trackId) {
    return (select(playbackHistory)
          ..where((h) => h.trackId.equals(trackId))
          ..orderBy([(h) => OrderingTerm.asc(h.playedAt)]))
        .map((row) => row.playedAt)
        .watch();
  }

  /// Every measured listening stretch of one track, oldest first.
  Stream<List<ListeningSessionEntry>> watchListeningSessionsFor(int trackId) {
    return (select(listeningSessions)
          ..where((s) => s.trackId.equals(trackId))
          ..orderBy([(s) => OrderingTerm.asc(s.startedAt)]))
        .watch();
  }

  // -------------------------------------------------------------------------
  // Playlists
  // -------------------------------------------------------------------------

  Future<int> createPlaylist(String name) =>
      into(playlists).insert(PlaylistsCompanion.insert(name: name));

  Future<void> renamePlaylist(int id, String name) =>
      (update(playlists)..where((pl) => pl.id.equals(id))).write(
        PlaylistsCompanion(name: Value(name)),
      );

  /// Returns the memberships, including those of tracks that are currently
  /// removed from the library, for [restorePlaylist].
  Future<List<PlaylistTrack>> deletePlaylist(int id) => transaction(() async {
    final members = await (select(
      playlistTracks,
    )..where((pt) => pt.playlistId.equals(id))).get();
    await (delete(
      playlistTracks,
    )..where((pt) => pt.playlistId.equals(id))).go();
    await (delete(playlists)..where((pl) => pl.id.equals(id))).go();
    return members;
  });

  /// Undoes [deletePlaylist].
  Future<void> restorePlaylist(
    Playlist playlist,
    List<PlaylistTrack> members,
  ) => transaction(() async {
    await into(playlists).insert(playlist, mode: InsertMode.insertOrIgnore);
    final existing = {for (final track in await select(tracks).get()) track.id};
    await batch(
      (b) => b.insertAll(playlistTracks, [
        for (final member in members)
          if (existing.contains(member.trackId)) member,
      ], mode: InsertMode.insertOrIgnore),
    );
  });

  /// Playlist contents in their manual order.
  Stream<List<Track>> watchPlaylistTracks(int playlistId) {
    final query =
        select(playlistTracks).join([
            innerJoin(tracks, tracks.id.equalsExp(playlistTracks.trackId)),
          ])
          ..where(
            playlistTracks.playlistId.equals(playlistId) &
                tracks.isDeleted.equals(false),
          )
          ..orderBy([OrderingTerm.asc(playlistTracks.position)]);
    return query.map((row) => row.readTable(tracks)).watch();
  }

  /// Appends to the end of the playlist. Existing members are left alone.
  Future<void> addTrackToPlaylist(int playlistId, int trackId) async {
    await transaction(() async {
      final maxPos = playlistTracks.position.max();
      final query = selectOnly(playlistTracks)
        ..addColumns([maxPos])
        ..where(playlistTracks.playlistId.equals(playlistId));
      final current = await query.map((row) => row.read(maxPos)).getSingle();
      await into(playlistTracks).insert(
        PlaylistTracksCompanion(
          playlistId: Value(playlistId),
          trackId: Value(trackId),
          position: Value((current ?? -1) + 1),
        ),
        mode: InsertMode.insertOrIgnore,
      );
    });
  }

  /// Appends many tracks in one transaction, keeping [trackIds] order and
  /// skipping anything the playlist already holds. Returns how many rows were
  /// really added, so the caller can report "added 12 of 20".
  Future<int> addTracksToPlaylist(int playlistId, List<int> trackIds) async {
    if (trackIds.isEmpty) return 0;
    return transaction(() async {
      final existing = await playlistTrackIds(playlistId);
      final maxPos = playlistTracks.position.max();
      final query = selectOnly(playlistTracks)
        ..addColumns([maxPos])
        ..where(playlistTracks.playlistId.equals(playlistId));
      final current = await query.map((row) => row.read(maxPos)).getSingle();
      var position = (current ?? -1) + 1;

      final rows = <PlaylistTracksCompanion>[];
      for (final trackId in trackIds) {
        // add() is false when the id is already a member, or repeated in the
        // incoming list — either way it must not get a second row.
        if (!existing.add(trackId)) continue;
        rows.add(
          PlaylistTracksCompanion(
            playlistId: Value(playlistId),
            trackId: Value(trackId),
            position: Value(position++),
          ),
        );
      }
      if (rows.isNotEmpty) {
        await batch((b) => b.insertAll(playlistTracks, rows));
      }
      return rows.length;
    });
  }

  Future<Set<int>> playlistTrackIds(int playlistId) async {
    final ids =
        await (selectOnly(playlistTracks)
              ..addColumns([playlistTracks.trackId])
              ..where(playlistTracks.playlistId.equals(playlistId)))
            .map((row) => row.read(playlistTracks.trackId)!)
            .get();
    return ids.toSet();
  }

  /// Membership only. The track picker needs to know what a playlist already
  /// holds without pulling every joined track row on each keystroke.
  Stream<Set<int>> watchPlaylistTrackIds(int playlistId) {
    final query = selectOnly(playlistTracks)
      ..addColumns([playlistTracks.trackId])
      ..where(playlistTracks.playlistId.equals(playlistId));
    return query
        .map((row) => row.read(playlistTracks.trackId)!)
        .watch()
        .map((ids) => ids.toSet());
  }

  Future<void> removeTrackFromPlaylist(int playlistId, int trackId) async {
    await (delete(playlistTracks)..where(
          (pt) => pt.playlistId.equals(playlistId) & pt.trackId.equals(trackId),
        ))
        .go();
    await _normalizePositions(playlistId);
  }

  /// Persist a full reorder: [orderedTrackIds] is the new order.
  Future<void> reorderPlaylist(int playlistId, List<int> orderedTrackIds) {
    return transaction(() async {
      final listed = orderedTrackIds.toSet();
      final members =
          await (select(playlistTracks)
                ..where((pt) => pt.playlistId.equals(playlistId))
                ..orderBy([(pt) => OrderingTerm.asc(pt.position)]))
              .get();
      // Tracks removed from the library are members the user can't see. Put
      // them last instead of on positions that are now taken.
      final order = [
        ...orderedTrackIds,
        for (final member in members)
          if (!listed.contains(member.trackId)) member.trackId,
      ];
      for (var i = 0; i < order.length; i++) {
        await (update(playlistTracks)..where(
              (pt) =>
                  pt.playlistId.equals(playlistId) &
                  pt.trackId.equals(order[i]),
            ))
            .write(PlaylistTracksCompanion(position: Value(i)));
      }
    });
  }

  Future<void> _normalizePositions(int playlistId) async {
    final rows =
        await (select(playlistTracks)
              ..where((pt) => pt.playlistId.equals(playlistId))
              ..orderBy([(pt) => OrderingTerm.asc(pt.position)]))
            .get();
    await transaction(() async {
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].position != i) {
          await (update(playlistTracks)..where(
                (pt) =>
                    pt.playlistId.equals(playlistId) &
                    pt.trackId.equals(rows[i].trackId),
              ))
              .write(PlaylistTracksCompanion(position: Value(i)));
        }
      }
    });
  }
}

// --- CONNECTION LOGIC ---

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final folder = await appDataDirectory();
    final file = File(p.join(folder.path, databaseFileName));
    return NativeDatabase.createInBackground(file);
  });
}
