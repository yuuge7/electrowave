import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// FLAC and MP4 tag writers that change the requested fields and nothing else.
/// The metadata package rebuilds the whole tag from the fields it models, which
/// drops ReplayGain, composers, lyrics, disc numbers and custom fields.

void _copyRest(RandomAccessFile from, RandomAccessFile to, int start, int end) {
  from.setPositionSync(start);
  var left = end - start;
  while (left > 0) {
    final bytes = from.readSync(left < 65536 ? left : 65536);
    if (bytes.isEmpty) throw const FormatException('Unexpected end of file');
    to.writeFromSync(bytes);
    left -= bytes.length;
  }
}

/// Runs [write] against a sibling file that replaces [path] once complete.
void _rewrite(
  String path,
  void Function(RandomAccessFile input, RandomAccessFile output) write,
) {
  final output = File('$path.new');
  RandomAccessFile? input, writer;
  try {
    input = File(path).openSync();
    writer = output.openSync(mode: FileMode.write);
    write(input, writer);
    writer.flushSync();
    writer.closeSync();
    writer = null;
    input.closeSync();
    input = null;
    output.renameSync(path);
  } finally {
    writer?.closeSync();
    input?.closeSync();
    if (output.existsSync()) output.deleteSync();
  }
}

// --- FLAC -------------------------------------------------------------------

/// [comments] maps an upper-case Vorbis field name to its new value; an empty
/// value removes the field. For TRACKNUMBER and DISCNUMBER an existing
/// "3/12" keeps its total.
void writeFlacTags(
  String path, {
  Map<String, String> comments = const {},
  List<int>? artwork,
  String mime = 'image/jpeg',
}) => _rewrite(path, (input, output) {
  if (latin1.decode(input.readSync(4)) != 'fLaC') {
    throw const FormatException('Not a FLAC file');
  }
  var blocks = <({int type, List<int> data})>[];
  for (var last = false; !last;) {
    final header = input.readSync(4);
    if (header.length < 4) throw const FormatException('Truncated FLAC file');
    last = header[0] & 0x80 != 0;
    final length = header[1] << 16 | header[2] << 8 | header[3];
    final data = input.readSync(length);
    if (data.length != length) {
      throw const FormatException('Truncated FLAC block');
    }
    blocks.add((type: header[0] & 0x7f, data: data));
  }
  final audioStart = input.positionSync();

  if (blocks.first.type != 0) {
    throw const FormatException('FLAC stream info is missing');
  }
  if (!blocks.any((b) => b.type == 4)) {
    blocks.insert(1, (type: 4, data: Uint8List(8)));
  }
  final comment = blocks.indexWhere((b) => b.type == 4);
  if (comments.isNotEmpty) {
    blocks[comment] = (
      type: 4,
      data: _editVorbisComment(
        Uint8List.fromList(blocks[comment].data),
        comments,
      ),
    );
  }
  if (artwork != null) {
    // Replace the front cover; back covers, booklets and icons stay.
    blocks = [
      for (final (index, block) in blocks.indexed) ...[
        if (block.type != 6 || !_isFrontCover(block.data)) block,
        if (index == comment) (type: 6, data: _flacPicture(artwork, mime)),
      ],
    ];
  }

  output.writeFromSync(ascii.encode('fLaC'));
  for (final (index, block) in blocks.indexed) {
    final length = block.data.length;
    if (length > 0xffffff) {
      throw const FormatException('FLAC metadata is limited to 16 MB');
    }
    output.writeFromSync([
      block.type | (index == blocks.length - 1 ? 0x80 : 0),
      length >> 16,
      length >> 8 & 255,
      length & 255,
    ]);
    output.writeFromSync(block.data);
  }
  _copyRest(input, output, audioStart, input.lengthSync());
});

bool _isFrontCover(List<int> picture) =>
    picture.length >= 4 && picture[3] == 3 && picture[2] == 0;

Uint8List _flacPicture(List<int> image, String mime) {
  final result = BytesBuilder();
  void uint32(int value) =>
      result.add((ByteData(4)..setUint32(0, value)).buffer.asUint8List());
  uint32(3);
  uint32(mime.length);
  result.add(ascii.encode(mime));
  for (var i = 0; i < 5; i++) {
    uint32(0); // Description, width, height, depth, palette size: unknown.
  }
  uint32(image.length);
  result.add(image);
  return result.takeBytes();
}

Uint8List _editVorbisComment(Uint8List block, Map<String, String> edits) {
  final data = ByteData.sublistView(block);
  var offset = 0;
  Uint8List field() {
    final length = data.getUint32(offset, Endian.little);
    final start = offset + 4;
    if (start + length > block.length) {
      throw const FormatException('Invalid Vorbis comment');
    }
    offset = start + length;
    return block.sublist(start, offset);
  }

  final vendor = field();
  final count = data.getUint32(offset, Endian.little);
  offset += 4;
  final kept = <List<int>>[];
  final totals = <String, String>{};
  for (var i = 0; i < count; i++) {
    final entry = field();
    final split = entry.indexOf(0x3d);
    final name = split < 0
        ? ''
        : latin1.decode(entry.sublist(0, split)).toUpperCase();
    if (!edits.containsKey(name)) {
      kept.add(entry);
      continue;
    }
    final value = utf8.decode(entry.sublist(split + 1), allowMalformed: true);
    final total = RegExp(r'^\s*\d+\s*(/\s*\d+)\s*$').firstMatch(value);
    if (total != null) totals[name] = total.group(1)!;
  }
  for (final edit in edits.entries) {
    if (edit.value.isEmpty) continue;
    final total = ['TRACKNUMBER', 'DISCNUMBER'].contains(edit.key)
        ? totals[edit.key] ?? ''
        : '';
    kept.add(utf8.encode('${edit.key}=${edit.value}$total'));
  }

  final result = BytesBuilder();
  void uint32(int value) => result.add(
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
  );
  uint32(vendor.length);
  result.add(vendor);
  uint32(kept.length);
  for (final entry in kept) {
    uint32(entry.length);
    result.add(entry);
  }
  return result.takeBytes();
}

// --- MP4 --------------------------------------------------------------------

typedef _Box = ({String type, Uint8List body});

Uint8List _box(String type, List<int> body) {
  final result = Uint8List(body.length + 8);
  ByteData.sublistView(result).setUint32(0, result.length);
  result.setRange(4, 8, latin1.encode(type));
  result.setRange(8, result.length, body);
  return result;
}

Uint8List _dataBox(int flags, List<int> value) =>
    _box('data', [0, 0, 0, flags, 0, 0, 0, 0, ...value]);

/// Child boxes of [body], plus the few bytes (QuickTime writes a zero word)
/// that may follow the last one.
(List<_Box>, Uint8List) _children(Uint8List body) {
  final data = ByteData.sublistView(body);
  final result = <_Box>[];
  var offset = 0;
  while (offset + 8 <= body.length) {
    var length = data.getUint32(offset);
    if (length == 0) length = body.length - offset;
    if (length < 8 || offset + length > body.length) {
      throw const FormatException('Invalid MP4 box');
    }
    result.add((
      type: latin1.decode(body.sublist(offset + 4, offset + 8)),
      body: body.sublist(offset + 8, offset + length),
    ));
    offset += length;
  }
  return (result, body.sublist(offset));
}

/// Rebuilds [body] with [edit] applied to the box at [path], creating the boxes
/// on the way there if the file has none.
Uint8List _editBox(
  Uint8List body,
  List<String> path,
  Uint8List Function(Uint8List body) edit,
) {
  if (path.isEmpty) return edit(body);
  final (boxes, rest) = _children(body);
  if (!boxes.any((b) => b.type == path.first)) {
    boxes.add((type: path.first, body: Uint8List(0)));
  }
  final target = boxes.indexWhere((b) => b.type == path.first);
  final result = BytesBuilder();
  for (final (index, box) in boxes.indexed) {
    if (index != target) {
      result.add(_box(box.type, box.body));
    } else if (box.type != 'meta') {
      result.add(_box(box.type, _editBox(box.body, path.sublist(1), edit)));
    } else {
      final inner = box.body.isEmpty
          ? Uint8List.fromList([
              0, 0, 0, 0, //
              ..._box('hdlr', [
                ...List.filled(8, 0),
                ...ascii.encode('mdirappl'),
                ...List.filled(9, 0),
              ]),
            ])
          : box.body;
      // `meta` has a version word before its children, except from QuickTime.
      final plain =
          inner.length >= 8 && latin1.decode(inner.sublist(4, 8)) == 'hdlr';
      final prefix = plain ? 0 : 4;
      result.add(
        _box('meta', [
          ...inner.sublist(0, prefix),
          ..._editBox(inner.sublist(prefix), path.sublist(1), edit),
        ]),
      );
    }
  }
  result.add(rest);
  return result.takeBytes();
}

/// Sample tables hold absolute file offsets. They have to follow the audio when
/// a growing `moov` in front of it pushes it back, or playback reads garbage.
Uint8List _shiftOffsets(Uint8List body, int from, int delta) {
  final (boxes, rest) = _children(body);
  final result = BytesBuilder();
  for (final box in boxes) {
    if (['trak', 'mdia', 'minf', 'stbl'].contains(box.type)) {
      result.add(_box(box.type, _shiftOffsets(box.body, from, delta)));
      continue;
    }
    if (box.type == 'stco' || box.type == 'co64') {
      final wide = box.type == 'co64';
      final copy = Uint8List.fromList(box.body);
      final data = ByteData.sublistView(copy);
      final count = data.getUint32(4);
      for (var i = 0; i < count; i++) {
        final at = 8 + i * (wide ? 8 : 4);
        final old = wide ? data.getUint64(at) : data.getUint32(at);
        if (old < from) continue;
        if (wide) {
          data.setUint64(at, old + delta);
        } else {
          if (old + delta > 0xffffffff) {
            throw const FormatException('MP4 file is too large to retag');
          }
          data.setUint32(at, old + delta);
        }
      }
      result.add(_box(box.type, copy));
      continue;
    }
    result.add(_box(box.type, box.body));
  }
  result.add(rest);
  return result.takeBytes();
}

/// [text] maps an item name ("©nam") to its new value and [numbers] "trkn" or
/// "disk" to theirs, keeping the stored total. An empty text or a zero removes
/// the item.
void writeMp4Tags(
  String path, {
  Map<String, String> text = const {},
  Map<String, int> numbers = const {},
  List<int>? artwork,
  String mime = 'image/jpeg',
}) => _rewrite(path, (input, output) {
  final length = input.lengthSync();
  int? moovStart, moovEnd;
  var moovHeader = 8;
  var audioAfter = false;
  for (var offset = 0; offset + 8 <= length;) {
    input.setPositionSync(offset);
    final header = ByteData.sublistView(input.readSync(16));
    var size = header.getUint32(0);
    var headerSize = 8;
    final type = latin1.decode(
      header.buffer.asUint8List(header.offsetInBytes + 4, 4),
    );
    if (size == 1 && header.lengthInBytes == 16) {
      size = header.getUint64(8);
      headerSize = 16;
    } else if (size == 0) {
      size = length - offset;
    }
    if (size < headerSize || offset + size > length) {
      throw const FormatException('Invalid MP4 box');
    }
    if (type == 'moof') {
      throw UnsupportedError('Fragmented MP4 files are read-only');
    }
    if (type == 'moov' && moovStart == null) {
      moovStart = offset;
      moovEnd = offset + size;
      moovHeader = headerSize;
    } else if (type == 'mdat' && moovStart != null) {
      audioAfter = true;
    }
    offset += size;
  }
  if (moovStart == null || moovEnd == null) {
    throw const FormatException('MP4 file has no moov box');
  }

  input.setPositionSync(moovStart + moovHeader);
  final original = input.readSync(moovEnd - moovStart - moovHeader);
  var moov = _editBox(original, ['udta', 'meta', 'ilst'], (list) {
    final (items, _) = _children(list);
    final replaced = {
      ...text.keys,
      ...numbers.keys,
      if (text.containsKey('©gen')) 'gnre',
      if (artwork != null) 'covr',
    };
    final result = BytesBuilder();
    for (final item in items) {
      if (!replaced.contains(item.type)) {
        result.add(_box(item.type, item.body));
      }
    }
    for (final entry in text.entries) {
      if (entry.value.isEmpty) continue;
      result.add(_box(entry.key, _dataBox(1, utf8.encode(entry.value))));
    }
    for (final entry in numbers.entries) {
      if (entry.value == 0) continue;
      final old = items.where((i) => i.type == entry.key).firstOrNull?.body;
      // Box header (8), type and locale (8), then 0, number, total.
      final total = old != null && old.length >= 22
          ? old.sublist(20, 22)
          : const [0, 0];
      result.add(
        _box(
          entry.key,
          _dataBox(0, [
            0, 0, entry.value >> 8 & 255, entry.value & 255, ...total, //
            if (entry.key == 'trkn') ...const [0, 0],
          ]),
        ),
      );
    }
    if (artwork != null) {
      result.add(
        _box('covr', _dataBox(mime == 'image/png' ? 14 : 13, artwork)),
      );
    }
    return result.takeBytes();
  });
  final delta = moov.length + 8 - (moovEnd - moovStart);
  if (audioAfter && delta != 0) moov = _shiftOffsets(moov, moovEnd, delta);

  _copyRest(input, output, 0, moovStart);
  output.writeFromSync(_box('moov', moov));
  _copyRest(input, output, moovEnd, length);
});

// --- WAV --------------------------------------------------------------------

/// Appends an empty INFO list to a WAV file without one. The metadata package
/// edits an existing list but silently writes nothing when there is none.
void ensureWavInfo(String path) {
  final file = File(path).openSync(mode: FileMode.append);
  try {
    final length = file.lengthSync();
    file.setPositionSync(0);
    final riff = file.readSync(12);
    if (riff.length < 12 || latin1.decode(riff.sublist(0, 4)) != 'RIFF') return;
    var offset = 12;
    while (offset + 8 <= length) {
      file.setPositionSync(offset);
      final header = file.readSync(12);
      final size = ByteData.sublistView(header).getUint32(4, Endian.little);
      if (header.length == 12 &&
          latin1.decode(header.sublist(0, 4)) == 'LIST' &&
          latin1.decode(header.sublist(8, 12)) == 'INFO') {
        return;
      }
      offset += 8 + size + (size & 1);
    }
    if (offset != length) {
      throw const FormatException('Invalid WAV chunk layout');
    }
    file.setPositionSync(length);
    file.writeFromSync([...ascii.encode('LIST'), 4, 0, 0, 0]);
    file.writeFromSync(ascii.encode('INFO'));
    file.setPositionSync(4);
    file.writeFromSync(
      (ByteData(
        4,
      )..setUint32(0, length + 12 - 8, Endian.little)).buffer.asUint8List(),
    );
  } finally {
    file.closeSync();
  }
}
