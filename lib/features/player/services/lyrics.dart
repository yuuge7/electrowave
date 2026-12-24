import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:path/path.dart' as p;

/// Lyrics for the track at [path]: a `.lrc` or `.txt` file beside it, or the
/// ones in its tags. Empty when there are none.
String readLyrics(String path) {
  for (final extension in ['.lrc', '.txt']) {
    final file = File(p.setExtension(path, extension));
    try {
      if (file.existsSync()) {
        return cleanLyrics(decodeLyrics(file.readAsBytesSync()));
      }
    } on FileSystemException {
      // Unreadable; the next source may still have them.
    }
  }
  try {
    return cleanLyrics(readMetadata(File(path), getImage: false).lyrics ?? '');
  } catch (_) {
    return '';
  }
}

/// Lyrics files come from many tools: UTF-8 and UTF-16 with a byte order mark,
/// plain UTF-8, and older single-byte ones.
String decodeLyrics(List<int> bytes) {
  if (bytes.length >= 2) {
    final little = bytes[0] == 0xFF && bytes[1] == 0xFE;
    final big = bytes[0] == 0xFE && bytes[1] == 0xFF;
    if (little || big) {
      final data = ByteData.sublistView(Uint8List.fromList(bytes));
      return String.fromCharCodes([
        for (var i = 2; i + 1 < bytes.length; i += 2)
          data.getUint16(i, little ? Endian.little : Endian.big),
      ]);
    }
  }
  try {
    final text = utf8.decode(bytes);
    return text.startsWith('\uFEFF') ? text.substring(1) : text;
  } on FormatException {
    return latin1.decode(bytes);
  }
}

final _timestamp = RegExp(r'[\[<]\d+:\d+(?:[.:]\d+)?[\]>]');
final _header = RegExp(
  r'^\s*\[(?:ar|ti|al|au|by|re|ve|la|length|offset|tool|id|#)\s*:.*\]\s*$',
  caseSensitive: false,
);

/// Drops the LRC timestamps and header lines (`[ar:…]`, `[offset:…]`), which
/// are for karaoke players, not for reading. Section names like `[Chorus]`
/// stay.
String cleanLyrics(String text) => LineSplitter.split(text)
    .where((line) => !_header.hasMatch(line))
    .map((line) => line.replaceAll(_timestamp, '').trim())
    .join('\n')
    .trim();
