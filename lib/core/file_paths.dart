import 'dart:io';

import 'package:path/path.dart' as p;

/// Key for comparing paths: Windows treats `C:\Music` and `c:\music` as the
/// same file, so a byte-wise comparison there finds duplicates that are not.
String pathKey(String path) {
  final normalized = p.normalize(path);
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

/// Every file below [root]. A folder that can't be read is reported to
/// [onError] and skipped; a plain `await for` would abandon everything that
/// comes after it.
Stream<File> filesBelow(
  String root, {
  void Function(Object error, StackTrace stack)? onError,
}) => Directory(root)
    .list(recursive: true, followLinks: false)
    .handleError((Object e, StackTrace st) => onError?.call(e, st))
    .where((entry) => entry is File)
    .cast<File>();

/// Server of a `\\server\share` path, lower-cased; null for a local path.
String? networkHost(String path) =>
    RegExp(r'^[\\/]{2}([^\\/]+)').firstMatch(path)?.group(1)?.toLowerCase();

/// [name] with everything replaced that Windows refuses in a file name. A save
/// dialog given such a name doesn't open at all.
String safeFileName(String name, {String fallback = 'playlist'}) {
  final cleaned = name
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
      .replaceAll(RegExp(r'^[ .]+|[ .]+$'), '');
  if (cleaned.isEmpty) return fallback;
  final reserved = RegExp(
    r'^(con|prn|aux|nul|com\d|lpt\d)(\.|$)',
    caseSensitive: false,
  );
  return reserved.hasMatch(cleaned) ? '_$cleaned' : cleaned;
}

/// Save dialogs return what was typed, with or without the extension.
String withExtension(String path, String extension) =>
    p.extension(path).toLowerCase() == extension ? path : '$path$extension';
