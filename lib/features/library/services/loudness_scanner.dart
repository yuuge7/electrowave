import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import '../../../core/database/app_database.dart';

/// Full path of a program on PATH. Windows itself also looks in the current
/// folder, and before PATH: opening a song from a downloads folder could then
/// run whatever `ffmpeg.exe` lies next to it.
String? findOnPath(String name, {Map<String, String>? environment}) {
  final path = (environment ?? Platform.environment)['PATH'] ?? '';
  for (final entry in path.split(Platform.isWindows ? ';' : ':')) {
    final folder = entry.replaceAll('"', '').trim();
    if (!p.isAbsolute(folder)) continue;
    final file = p.join(folder, Platform.isWindows ? '$name.exe' : name);
    if (FileSystemEntity.isFileSync(file) ||
        FileSystemEntity.isLinkSync(file)) {
      return file;
    }
  }
  return null;
}

/// Uses the locally installed ffmpeg. Nothing is downloaded or uploaded.
class LoudnessScanner {
  LoudnessScanner(this.db, {this.executable});

  /// Null looks for ffmpeg on PATH.
  final String? executable;
  final AppDatabase db;
  bool cancelled = false;
  Process? _process;
  void cancel() {
    cancelled = true;
    _process?.kill();
  }

  static double? parseLoudness(String output) {
    final matches = RegExp(
      r'I:\s*(-?\d+(?:\.\d+)?) LUFS',
    ).allMatches(output).toList();
    if (matches.isEmpty) return null;
    final loudness = double.tryParse(matches.last.group(1)!);
    if (loudness == null || !loudness.isFinite || loudness <= -70) return null;
    return (-18 - loudness).clamp(-30, 30);
  }

  Future<int> scan(List<Track> tracks, void Function(int, int) progress) async {
    final program = executable ?? findOnPath('ffmpeg');
    if (program == null) {
      throw const ProcessException('ffmpeg', [], 'not found on PATH');
    }
    var saved = 0;
    for (var i = 0; i < tracks.length; i++) {
      if (cancelled) break;
      final track = tracks[i];
      final process = _process = await Process.start(program, [
        '-hide_banner',
        '-nostats',
        '-i',
        track.filePath,
        '-vn',
        '-af',
        'ebur128=peak=true',
        '-f',
        'null',
        '-',
      ]);
      // Cancelled while the process was starting, when there was none to kill.
      if (cancelled) process.kill();
      // File names in the output come in any encoding.
      final stderr = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final stdout = process.stdout.drain<void>();
      final exit = await process.exitCode;
      final output = await stderr;
      await stdout;
      _process = null;
      if (cancelled) break;
      final gain = parseLoudness(output);
      if (exit == 0 && gain != null) {
        await (db.update(db.tracks)..where((t) => t.id.equals(track.id))).write(
          TracksCompanion(replayGainDb: Value(gain)),
        );
        saved++;
      }
      progress(i + 1, tracks.length);
    }
    return saved;
  }
}
