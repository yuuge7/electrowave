import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:electrowave/core/app_paths.dart';
import 'package:electrowave/core/database/app_database.dart';
import 'package:electrowave/core/file_paths.dart';
import 'package:electrowave/core/local_log.dart';
import 'package:electrowave/features/library/providers/scan_provider.dart';
import 'package:electrowave/features/library/services/container_tags.dart';
import 'package:electrowave/features/library/services/extra_tags.dart';
import 'package:electrowave/features/library/services/file_exchange.dart';
import 'package:electrowave/features/library/services/loudness_scanner.dart';
import 'package:electrowave/features/library/services/tag_writer.dart';
import 'package:electrowave/features/player/services/lyrics.dart';
import 'package:electrowave/features/player/services/metadata_scanner.dart';
import 'package:electrowave/features/settings/services/backup_service.dart';
import 'package:electrowave/features/settings/services/settings_persistence.dart';
import 'package:electrowave/main.dart';
import 'package:electrowave/shared/services/single_instance_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide Tags;
import 'package:path/path.dart' as p;

import 'support/audio_fixture.dart';

Uint8List box(String type, List<int> body) {
  final result = Uint8List(body.length + 8);
  ByteData.sublistView(result).setUint32(0, result.length);
  result.setRange(4, 8, latin1.encode(type));
  result.setRange(8, result.length, body);
  return result;
}

List<int> be32(int value) =>
    (ByteData(4)..setUint32(0, value)).buffer.asUint8List();
List<int> le32(int value) =>
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List();
List<int> mp4Text(String text) =>
    box('data', [0, 0, 0, 1, 0, 0, 0, 0, ...utf8.encode(text)]);

/// Finds [needle] in [bytes].
int find(List<int> bytes, List<int> needle) {
  for (var i = 0; i + needle.length <= bytes.length; i++) {
    var j = 0;
    while (j < needle.length && bytes[i + j] == needle[j]) {
      j++;
    }
    if (j == needle.length) return i;
  }
  return -1;
}

void main() {
  late Directory root;
  late AppDatabase db;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('electrowave-regression-');
    overrideAppDataDirectory(root);
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
    await LocalLog.flush();
    overrideAppDataDirectory(null);
    // Windows refuses while a folder watcher is still shutting down.
    for (var attempt = 0; ; attempt++) {
      try {
        await root.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  String at(String name) => p.join(root.path, name);
  Future<int> add(
    String title, {
    String? path,
    String album = 'Album',
    String artist = 'Artist',
    String? cover,
    int durationMs = 1000,
    int? fileSize,
  }) => db
      .into(db.tracks)
      .insert(
        TracksCompanion.insert(
          filePath: path ?? '/$title.mp3',
          title: title,
          artist: artist,
          album: album,
          durationMs: durationMs,
          coverArtPath: Value(cover),
          fileSize: Value(fileSize),
        ),
      );

  group('tag writing', () {
    Uint8List vorbis(List<String> comments) => Uint8List.fromList([
      ...le32(4), ...ascii.encode('test'), //
      ...le32(comments.length),
      for (final c in comments) ...[
        ...le32(utf8.encode(c).length),
        ...utf8.encode(c),
      ],
    ]);
    List<int> block(int type, List<int> data, {bool last = false}) => [
      type | (last ? 0x80 : 0), ...be32(data.length).sublist(1), ...data, //
    ];
    // 44.1 kHz, stereo, 16 bit, 44100 samples.
    final streamInfo = [
      0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, //
      0x0a, 0xc4, 0x42, 0xf0, 0, 0, 0xac, 0x44,
      ...List.filled(16, 0),
    ];
    final audio = List.generate(5000, (i) => i * 7 & 255);

    test('FLAC keeps unknown fields, totals and audio', () async {
      final file = File(at('a.flac'));
      await file.writeAsBytes([
        ...ascii.encode('fLaC'),
        ...block(0, streamInfo),
        ...block(
          4,
          vorbis([
            'TITLE=Old',
            'TRACKNUMBER=3/12',
            'COMPOSER=Bach',
            'REPLAYGAIN_TRACK_GAIN=-6.5 dB',
          ]),
        ),
        ...block(1, List.filled(100, 0), last: true),
        ...audio,
      ]);
      expect(
        writeTags(
          file.path,
          const TagEdit(title: 'Neu ü', trackNumber: 4, rating: 5),
        ),
        true,
      );
      final bytes = await file.readAsBytes();
      expect(bytes.sublist(bytes.length - audio.length), audio);
      for (final kept in [
        'TITLE=Neu ü',
        'TRACKNUMBER=4/12',
        'COMPOSER=Bach',
        'REPLAYGAIN_TRACK_GAIN=-6.5 dB',
      ]) {
        expect(find(bytes, utf8.encode(kept)), isNonNegative, reason: kept);
      }
      expect(find(bytes, utf8.encode('TITLE=Old')), -1);

      // Every block header has to lead to the next one, and the last to audio.
      var offset = 4;
      for (var last = false; !last;) {
        last = bytes[offset] & 0x80 != 0;
        offset +=
            4 +
            (bytes[offset + 1] << 16 |
                bytes[offset + 2] << 8 |
                bytes[offset + 3]);
      }
      expect(offset, bytes.length - audio.length);
      final parsed = parseTags(file.path, withImage: false);
      expect(parsed.title, 'Neu ü');
      expect(parsed.rating, 5);

      // An empty text removes the field.
      writeTags(file.path, const TagEdit(title: ''));
      expect(find(await file.readAsBytes(), utf8.encode('TITLE=')), -1);
    });

    test('MP4 offsets follow the audio when the tags grow', () async {
      List<int> build(int audioOffset) => [
        ...box('ftyp', [...ascii.encode('M4A '), 0, 0, 0, 0]),
        ...box('moov', [
          ...box(
            'trak',
            box(
              'mdia',
              box(
                'minf',
                box('stbl', [
                  ...box('stco', [
                    0, 0, 0, 0, ...be32(2), //
                    ...be32(audioOffset),
                    ...be32(audioOffset + 1000),
                  ]),
                ]),
              ),
            ),
          ),
          ...box(
            'udta',
            box('meta', [
              0, 0, 0, 0, //
              ...box('ilst', [
                ...box('©nam', mp4Text('Old')),
                ...box('©wrt', mp4Text('Bach')),
                ...box(
                  'trkn',
                  box('data', [
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    3,
                    0,
                    12,
                    0,
                    0,
                  ]),
                ),
                ...box('----', utf8.encode('custom')),
              ]),
            ]),
          ),
        ]),
        ...box('mdat', audio),
      ];
      final audioOffset = build(0).length - audio.length;
      final file = File(at('a.m4a'));
      await file.writeAsBytes(build(audioOffset));
      writeMp4Tags(
        file.path,
        text: {'©nam': 'A considerably longer title', 'aART': 'Band'},
        numbers: {'trkn': 7},
        artwork: List.filled(3000, 9),
      );
      final bytes = await file.readAsBytes();
      final data = ByteData.sublistView(bytes);
      final table = find(bytes, ascii.encode('stco')) + 12;
      final first = data.getUint32(table), second = data.getUint32(table + 4);
      expect(first, greaterThan(audioOffset + 3000));
      expect(bytes.sublist(first, first + 200), audio.sublist(0, 200));
      expect(second - first, 1000);
      expect(bytes.sublist(first), audio);
      expect(find(bytes, utf8.encode('custom')), isNonNegative);
      expect(find(bytes, utf8.encode('Bach')), isNonNegative);
      expect(find(bytes, utf8.encode('Old')), -1);
      final number = find(bytes, ascii.encode('trkn'));
      expect(bytes.sublist(number + 22, number + 26), [0, 7, 0, 12]);
      expect(readMp4Identity(file)['aART'], 'Band');
    });

    test('WAV without an INFO list gets one', () async {
      final file = await writeWav(at('a.wav'));
      final audio = (await file.readAsBytes()).sublist(44);
      expect(
        writeTags(file.path, const TagEdit(title: 'Title', artist: 'Singer')),
        true,
      );
      final bytes = await file.readAsBytes();
      expect(
        ByteData.sublistView(bytes).getUint32(4, Endian.little),
        bytes.length - 8,
      );
      expect(bytes.sublist(44, 44 + audio.length), audio);
      final parsed = parseTags(file.path, withImage: false);
      expect(parsed.title, 'Title');
      expect(parsed.artist, 'Singer');
      expect(
        writeTags(file.path, const TagEdit(albumArtist: 'Band')),
        false,
        reason: 'WAV has no album artist',
      );
    });

    List<int> id3(int version, List<(String, List<int>)> frames) {
      final body = [
        for (final (name, value) in frames) ...[
          ...ascii.encode(name),
          ...be32(value.length),
          0,
          0,
          ...value,
        ],
      ];
      return [
        73, 68, 51, version, 0, 0, 0, 0, body.length >> 7, body.length & 127, //
        ...body,
      ];
    }

    test('ID3v2.3 year uses TYER and other frames stay', () async {
      final file = File(at('a.mp3'));
      await file.writeAsBytes([
        ...id3(3, [
          ('TYER', [0, ...ascii.encode('1999')]),
          ('TCOM', [0, ...ascii.encode('Bach')]),
        ]),
        ...audio,
      ]);
      writeTags(file.path, const TagEdit(year: 2004));
      final bytes = await file.readAsBytes();
      expect(find(bytes, ascii.encode('TDRC')), -1);
      expect(find(bytes, ascii.encode('1999')), -1);
      expect(find(bytes, ascii.encode('TCOM')), isNonNegative);
      expect(
        (readAllMetadata(file, getImage: false) as Mp3Metadata).year,
        2004,
      );
      expect(bytes.sublist(bytes.length - audio.length), audio);
    });

    test('an unreadable ID3 frame aborts instead of dropping the rest', () {
      final file = File(at('b.mp3'));
      final original = [
        ...id3(3, [
          ('TIT2', [0, 65]),
          ('T\u0001T2', [0, 65]),
          ('TCOM', [0, 66]),
        ]),
        ...audio,
      ];
      file.writeAsBytesSync(original);
      expect(
        () => writeId3Tags(file.path, textFrames: {'TIT2': 'New'}),
        throwsFormatException,
      );
      expect(file.readAsBytesSync(), original);
    });
  });

  group('database', () {
    test('search takes wildcards literally and covers album artists', () async {
      await add('100% pure');
      await add('100 pure');
      final id = await add('Other');
      await (db.update(db.tracks)..where((t) => t.id.equals(id))).write(
        const TracksCompanion(albumArtist: Value('The Band')),
      );
      expect(
        (await db.watchLibrary(search: '100%').first).map((t) => t.title),
        ['100% pure'],
      );
      expect((await db.watchLibrary(search: '_').first), isEmpty);
      expect((await db.watchLibrary(search: 'the band').first).single.id, id);
    });

    test('album search still counts the whole album', () async {
      for (final artist in ['Guest', 'Host']) {
        final id = await add('By $artist', album: 'Hits', artist: artist);
        await (db.update(db.tracks)..where((t) => t.id.equals(id))).write(
          const TracksCompanion(albumArtist: Value('Various')),
        );
      }
      final albums = await db.watchAlbums(search: 'Guest').first;
      expect(albums.single.trackCount, 2);
    });

    test('undoing a playlist deletion brings hidden members back', () async {
      final ids = [await add('A'), await add('B'), await add('C')];
      final id = await db.createPlaylist('Mix');
      await db.addTracksToPlaylist(id, ids);
      await db.softDeleteMany([ids[1]]);
      final playlist = (await db.select(db.playlists).get()).single;
      final members = await db.deletePlaylist(id);
      expect(await db.select(db.playlists).get(), isEmpty);
      await db.restorePlaylist(playlist, members);
      expect((await db.watchPlaylistTracks(id).first).map((t) => t.title), [
        'A',
        'C',
      ]);
      await db.reorderPlaylist(id, [ids[2], ids[0]]);
      expect(await db.select(db.playlistTracks).get(), hasLength(3));
      expect((await db.watchPlaylistTracks(id).first).map((t) => t.title), [
        'C',
        'A',
      ]);
    });

    test('unavailable ids follow removal, undo and missing files', () async {
      final id = await add('A');
      expect(await db.watchUnavailableIds().first, isEmpty);
      await db.softDeleteMany([id]);
      expect(await db.watchUnavailableIds().first, {id});
    });
  });

  group('scanner', () {
    test('a damaged cover does not cost the track', () async {
      final music = Directory(at('music'))..createSync();
      await writeWav(p.join(music.path, 'a.wav'));
      File(p.join(music.path, 'cover.jpg')).writeAsBytesSync([1, 2, 3]);
      await MetadataScanner(db).scanPaths([music.path]);
      expect(await db.select(db.tracks).get(), hasLength(1));
    });

    test('another spelling of the same Windows path adds no copy', () async {
      final music = Directory(at('Music'))..createSync();
      await writeWav(p.join(music.path, 'Song.wav'));
      await MetadataScanner(db).scanPaths([music.path]);
      await MetadataScanner(db).scanPaths([music.path.toUpperCase()]);
      final track = (await db.select(db.tracks).get()).single;
      expect(track.isMissing, false);
    }, skip: !Platform.isWindows);

    test('an import before the settings are loaded keeps them', () async {
      final settings = File(at('settings.json'));
      settings.writeAsStringSync(
        jsonEncode(const AppSettings(textScale: 1.3, eqEnabled: true).toJson()),
      );
      final music = Directory(at('music'))..createSync();
      await writeWav(p.join(music.path, 'a.wav'));
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      await container.read(scanProvider.notifier).importPaths([music.path]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final saved = AppSettings.fromJson(
        jsonDecode(settings.readAsStringSync()) as Map<String, dynamic>,
      );
      container.dispose();
      expect(saved.textScale, 1.3);
      expect(saved.eqEnabled, true);
      expect(saved.libraryFolders, [music.path]);
    });
  });

  group('playlist files', () {
    test('awkward names survive a round trip', () async {
      final names = ['#1 hit.wav', 'Track.wav'];
      if (!Platform.isWindows) names.add('Re:Zero.wav');
      final ids = <int>[];
      for (final name in names) {
        final file = await writeWav(at(name));
        ids.add(await add(name, path: file.path));
      }
      final tracks = [for (final id in ids) (await db.trackById(id))!];
      final output = at('Mix.m3u8');
      await FileExchange(db).exportPlaylist(output, tracks);
      expect(
        FileExchange.parseM3u(File(output).readAsStringSync(), output),
        tracks.map((t) => t.filePath),
      );
    });

    test('names with a colon are files, URLs are not', () {
      final list = at('Mix.m3u8');
      expect(FileExchange.parseM3u('Re: Zero.mp3\nhttps://x.test/a', list), [
        at('Re: Zero.mp3'),
      ]);
      expect(
        () => FileExchange.parseM3u('file://%zz/a.mp3', list),
        returnsNormally,
      );
    });

    test('folders and foreign servers in a playlist are skipped', () async {
      final folder = Directory(at('folder'))..createSync();
      await writeWav(p.join(folder.path, 'inside.wav'));
      File(
        at('Mix.m3u8'),
      ).writeAsStringSync('folder\n${r'\\electrowave.invalid\share\a.mp3'}\n');
      final asked = <String>[];
      final result = await IOOverrides.runZoned(
        () => FileExchange(db).importPlaylist(at('Mix.m3u8')),
        fseGetType: (path, followLinks) {
          asked.add(path);
          return Zone.root.run(
            () => FileSystemEntity.type(path, followLinks: followLinks),
          );
        },
      );
      expect(result.imported, 0);
      expect(result.skipped, 2);
      expect(await db.select(db.tracks).get(), isEmpty);
      expect(asked, contains(at('folder')));
      if (Platform.isWindows) {
        // Asking alone would sign in to the server.
        expect(asked.where((path) => path.contains('invalid')), isEmpty);
      }
    });
  });

  group('backup', () {
    test(
      'a shared cover is stored once and restored for every track',
      () async {
        final cover = File(at('cover.png'))..writeAsBytesSync([1, 2, 3]);
        await db.close();
        db = AppDatabase.forTesting(NativeDatabase(File(at(databaseFileName))));
        await add('A', cover: cover.path);
        await add('B', cover: cover.path);
        final service = BackupService(database: db, directory: root);
        final path = at('a.ewbackup');
        await service.exportTo(path, version: 'test');
        final names = ZipDecoder()
            .decodeBytes(File(path).readAsBytesSync())
            .map((f) => f.name)
            .where((n) => n.startsWith('covers/'));
        expect(names, hasLength(1));
        expect(
          await service.stageImport(path),
          true,
          reason: service.lastError,
        );
        await db.close();
        expect(await BackupService(directory: root).applyPendingImport(), true);
        db = AppDatabase.forTesting(NativeDatabase(File(at(databaseFileName))));
        for (final track in await db.select(db.tracks).get()) {
          expect(File(track.coverArtPath!).readAsBytesSync(), [1, 2, 3]);
        }
      },
    );

    test('a backup can replace a damaged library, which is kept', () async {
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(File(at(databaseFileName))));
      await add('A');
      final path = at('a.ewbackup');
      final service = BackupService(database: db, directory: root);
      await service.exportTo(path, version: 'test');
      expect(await service.stageImport(path), true, reason: service.lastError);
      await db.close();
      File(at(databaseFileName)).writeAsStringSync('garbage ' * 1000);
      expect(await BackupService(directory: root).applyPendingImport(), true);
      db = AppDatabase.forTesting(NativeDatabase(File(at(databaseFileName))));
      expect((await db.select(db.tracks).get()).single.title, 'A');
      expect(
        root.listSync().where(
          (e) => p.basename(e.path).startsWith('before_import_'),
        ),
        isNotEmpty,
      );
    });

    test('relinking by file name alone needs a matching file', () async {
      final old = p.join(root.path, 'gone', 'Artist', 'Album', '01.wav');
      final other = await writeWav(
        at(p.join('new', 'Else', 'Where', '01.wav')),
      );
      final id = await add('A', path: old, durationMs: 90000, fileSize: 5);
      final service = BackupService(database: db, directory: root);
      expect(await service.relocateLibrary(at('new'), db), 0);
      await (db.update(db.tracks)..where((t) => t.id.equals(id))).write(
        TracksCompanion(fileSize: Value(other.lengthSync())),
      );
      expect(await service.relocateLibrary(at('new'), db), 1);
      expect((await db.trackById(id))!.filePath, other.path);
    });
  });

  test('an interrupted migration starts over', () async {
    final docs = Directory(at('Documents'))..createSync();
    final old = Directory(p.join(docs.path, 'Electrowave'))..createSync();
    File(p.join(old.path, 'local_player_db.sqlite')).writeAsStringSync('new');
    final target = Directory(at('support'))..createSync();
    File(
      p.join(target.path, '$databaseFileName.migrating'),
    ).writeAsStringSync('ne');
    await migrateLegacyData(docs, target);
    expect(
      File(p.join(target.path, databaseFileName)).readAsStringSync(),
      'new',
    );
    expect(
      target.listSync().where((e) => e.path.endsWith('.migrating')),
      isEmpty,
    );
  });

  test('unreadable settings are kept beside the new ones', () async {
    File(at('settings.json')).writeAsStringSync('{broken');
    final persistence = SettingsPersistence();
    expect((await persistence.load()).textScale, const AppSettings().textScale);
    await persistence.save(const AppSettings());
    expect(File(at('settings.json.unreadable')).readAsStringSync(), '{broken');
  });

  test('ffmpeg is only taken from absolute PATH entries', () {
    final name = Platform.isWindows ? 'tool.exe' : 'tool';
    final bin = Directory(at('bin'))..createSync();
    File(p.join(bin.path, name)).writeAsStringSync('');
    final relative = p.relative(
      bin.path,
      from: p.rootPrefix(bin.path) == p.rootPrefix(Directory.current.path)
          ? null
          : bin.path,
    );
    final separator = Platform.isWindows ? ';' : ':';
    expect(
      findOnPath('tool', environment: {'PATH': '.$separator$relative'}),
      isNull,
    );
    expect(
      findOnPath('tool', environment: {'PATH': '.$separator${bin.path}'}),
      p.join(bin.path, name),
    );
  });

  test('file names are made safe for save dialogs', () {
    expect(safeFileName('AC/DC: Live?'), 'AC_DC_ Live_');
    expect(safeFileName('con'), '_con');
    expect(safeFileName(' .. '), 'playlist');
    expect(withExtension('Mix', '.m3u8'), 'Mix.m3u8');
    expect(withExtension('Mix.M3U8', '.m3u8'), 'Mix.M3U8');
  });

  test('launch arguments become absolute paths', () {
    final file = File(at('ä b.mp3')).path;
    expect(argumentPaths(['--flag', '', Uri.file(file).toString(), 'x.mp3']), [
      file,
      p.join(Directory.current.path, 'x.mp3'),
    ]);
    expect(argumentPaths(['file:///a?query']), isEmpty);
  });

  test('another program on the port does not stop the app', () async {
    final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    taken.listen((client) {
      client.drain<void>().ignore();
      client.write('HTTP/1.1 400 Bad Request\r\n\r\n');
      client.flush().then((_) => client.destroy()).ignore();
    });
    final spare = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sparePort = spare.port;
    await spare.close();
    final before = SingleInstanceService.windowsPorts;
    SingleInstanceService.windowsPorts = [taken.port, sparePort];
    addTearDown(() async {
      SingleInstanceService.windowsPorts = before;
      await SingleInstanceService.dispose();
      await taken.close();
    });
    expect(await SingleInstanceService.ensurePrimary(), true);
    // A second launch finds the first behind the foreign program.
    expect(await SingleInstanceService.ensurePrimary(), false);
  }, skip: !Platform.isWindows);

  test('lyrics decode common encodings and drop LRC markup', () {
    expect(decodeLyrics(latin1.encode('Café')), 'Café');
    expect(decodeLyrics(utf8.encode('\uFEFFCafé')), 'Café');
    expect(
      decodeLyrics([
        0xFF,
        0xFE,
        for (final u in 'Hé'.codeUnits) ...[u, 0],
      ]),
      'Hé',
    );
    expect(
      cleanLyrics(
        '[ar:Someone]\n[offset:+100]\n[Chorus]\n'
        '[00:01.50][00:09.00]La <00:02.00>la\n\n[01:02]End',
      ),
      '[Chorus]\nLa la\n\nEnd',
    );
  });
}
