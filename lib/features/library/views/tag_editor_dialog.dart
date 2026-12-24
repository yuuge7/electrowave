import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart' as db;
import '../../../core/local_log.dart';
import '../../../shared/theme/app_theme.dart';
import '../services/tag_writer.dart';

/// Fix a track's tags in place. Writes the audio file *and* the library row,
/// so a later rescan won't undo the edit.
class TagEditorDialog extends ConsumerStatefulWidget {
  const TagEditorDialog({super.key, required this.track});

  final db.Track track;

  @override
  ConsumerState<TagEditorDialog> createState() => _TagEditorDialogState();
}

class _TagEditorDialogState extends ConsumerState<TagEditorDialog> {
  late final TextEditingController _title = TextEditingController(
    text: widget.track.title,
  );
  late final TextEditingController _artist = TextEditingController(
    text: widget.track.artist,
  );
  late final TextEditingController _album = TextEditingController(
    text: widget.track.album,
  );
  late final TextEditingController _genre = TextEditingController(
    text: widget.track.genre ?? '',
  );
  late final TextEditingController _trackNumber = TextEditingController(
    text: widget.track.trackNumber?.toString() ?? '',
  );
  late final TextEditingController _discNumber = TextEditingController(
    text: widget.track.discNumber?.toString() ?? '',
  );
  late final TextEditingController _year = TextEditingController(
    text: widget.track.year?.toString() ?? '',
  );

  final _albumArtist = TextEditingController();
  String? _cover;
  bool _saving = false;
  @override
  void initState() {
    super.initState();
    _albumArtist.text = widget.track.albumArtist ?? '';
  }

  @override
  void dispose() {
    _albumArtist.dispose();
    _title.dispose();
    _artist.dispose();
    _album.dispose();
    _genre.dispose();
    _trackNumber.dispose();
    _discNumber.dispose();
    _year.dispose();
    super.dispose();
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    bool numeric = false,
  }) {
    final colors = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        style: TextStyle(color: colors.textPrimary),
        keyboardType: numeric ? TextInputType.number : TextInputType.text,
        inputFormatters: numeric
            ? [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(4),
              ]
            : null,
        decoration: InputDecoration(
          labelText: label,
          labelStyle: TextStyle(color: colors.textFaint),
          enabledBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: colors.border),
          ),
          focusedBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: colors.accent),
          ),
        ),
      ),
    );
  }

  /// Only changed fields are written. The library shows placeholders such as
  /// "Unknown Artist" and only the first of several genres, and none of that
  /// belongs in the file. An emptied field clears the tag, except for the three
  /// the library can't be without.
  Future<void> _save() async {
    String? changed(TextEditingController controller, String? before) {
      final text = controller.text.trim();
      return text == (before ?? '') ? null : text;
    }

    String? required(TextEditingController controller, String before) {
      final text = changed(controller, before);
      return text == null || text.isEmpty ? null : text;
    }

    int? number(TextEditingController controller, int? before) {
      final text = controller.text.trim();
      final value = text.isEmpty ? 0 : int.tryParse(text);
      return value == (before ?? 0) ? null : value;
    }

    final track = widget.track;
    final edit = TagEdit(
      coverImagePath: _cover,
      title: required(_title, track.title),
      artist: required(_artist, track.artist),
      album: required(_album, track.album),
      albumArtist: changed(_albumArtist, track.albumArtist),
      genre: changed(_genre, track.genre),
      trackNumber: number(_trackNumber, track.trackNumber),
      discNumber: number(_discNumber, track.discNumber),
      year: number(_year, track.year),
    );
    if (edit.isEmpty) {
      Navigator.pop(context);
      return;
    }

    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    String? error;
    try {
      error = await ref.read(tagWriterProvider).apply(track, edit);
    } catch (e, st) {
      LocalLog.write(e, st);
      if (mounted) setState(() => _saving = false);
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Could not save the tags. Try again.'),
          backgroundColor: Colors.orangeAccent,
        ),
      );
      return;
    }

    if (mounted) Navigator.pop(context);
    if (error != null) {
      messenger.showSnackBar(
        SnackBar(content: Text(error), backgroundColor: Colors.orangeAccent),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;

    return AlertDialog(
      backgroundColor: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text('Edit tags', style: TextStyle(color: colors.textPrimary)),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _field('Title', _title),
              _field('Artist', _artist),
              _field('Album', _album),
              _field('Album artist', _albumArtist),
              OutlinedButton.icon(
                onPressed: _saving
                    ? null
                    : () async {
                        final result = await FilePicker.platform.pickFiles(
                          type: FileType.custom,
                          allowedExtensions: ['jpg', 'jpeg', 'png'],
                        );
                        if (result != null && mounted) {
                          setState(() => _cover = result.files.single.path);
                        }
                      },
                icon: const Icon(Icons.image),
                label: Text(
                  _cover == null ? 'Choose cover art' : 'Cover selected',
                ),
              ),
              _field('Genre', _genre),
              Row(
                children: [
                  Expanded(
                    child: _field('Track no.', _trackNumber, numeric: true),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _field('Disc no.', _discNumber, numeric: true),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: _field('Year', _year, numeric: true)),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: colors.textFaint)),
        ),
        TextButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colors.accent,
                  ),
                )
              : Text(
                  'Save',
                  style: TextStyle(
                    color: colors.accent,
                    fontWeight: FontWeight.bold,
                  ),
                ),
        ),
      ],
    );
  }
}
