import 'package:file_picker/file_picker.dart';
import 'package:drift/drift.dart' as drift;
import '../../library/services/file_exchange.dart';
import '../../library/views/track_table.dart';
import '../../library/views/track_actions.dart';
import '../../../shared/widgets/retry_message.dart';
import 'playlist_details_dialog.dart';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../providers/playlists_provider.dart';
import 'track_picker_dialog.dart';
import '../../library/views/browse_views.dart';
import '../../library/views/tag_editor_dialog.dart';
import '../../player/providers/player_provider.dart';
import '../../player/providers/queue_provider.dart';
import '../../../core/file_paths.dart';
import '../../../core/local_log.dart';
import '../../../main.dart';
import '../../../shared/theme/app_theme.dart';
import '../../../core/database/app_database.dart' as db;

class _SelectionMode extends Notifier<bool> {
  @override
  bool build() => false;
  void toggle() => state = !state;
}

final _selectionModeProvider = NotifierProvider<_SelectionMode, bool>(
  _SelectionMode.new,
);

class PlaylistsView extends ConsumerWidget {
  const PlaylistsView({super.key});

  String _formatDurationMs(int milliseconds) {
    final duration = Duration(milliseconds: milliseconds);
    final minutes = duration.inMinutes.toString().padLeft(2, '0');
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _showTrackMenu(
    BuildContext context,
    WidgetRef ref,
    db.Track track,
    int playlistId,
    Offset position,
  ) {
    final colors = context.colors;
    showMenu<String>(
      context: context,
      color: colors.surfaceAlt,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        _menuItem('play_next', Icons.playlist_play, 'Play next', colors),
        _menuItem('queue', Icons.queue_music, 'Add to queue', colors),
        _menuItem(
          'favorite',
          track.isFavorite ? Icons.favorite : Icons.favorite_border,
          track.isFavorite ? 'Remove from favorites' : 'Add to favorites',
          colors,
        ),
        _menuItem('tags', Icons.edit_note, 'Edit tags…', colors),
        _menuItem(
          'remove',
          Icons.playlist_remove,
          'Remove from playlist',
          colors,
        ),
      ],
    ).then((value) {
      if (!context.mounted) return;
      switch (value) {
        case 'play_next':
          ref.read(queueProvider.notifier).playNext(track);
        case 'queue':
          ref.read(queueProvider.notifier).addToQueue(track);
        case 'favorite':
          ref.read(databaseProvider).setFavorite(track.id, !track.isFavorite);
        case 'tags':
          showDialog(
            context: context,
            builder: (context) => TagEditorDialog(track: track),
          );
        case 'remove':
          _removeWithUndo(context, ref, playlistId, [track]);
      }
    });
  }

  Future<void> _removeWithUndo(
    BuildContext context,
    WidgetRef ref,
    int playlistId,
    List<db.Track> tracks,
  ) async {
    final database = ref.read(databaseProvider);
    final before = await database.watchPlaylistTracks(playlistId).first;
    for (final track in tracks) {
      await database.removeTrackFromPlaylist(playlistId, track.id);
    }
    if (context.mounted) {
      showUndo(
        context,
        'Removed ${tracks.length} tracks from playlist.',
        () async {
          await database.addTracksToPlaylist(
            playlistId,
            tracks.map((t) => t.id).toList(),
          );
          final current = await database.watchPlaylistTracks(playlistId).first;
          await database.reorderPlaylist(playlistId, [
            ...before.map((t) => t.id),
            ...current
                .where((t) => !before.any((b) => b.id == t.id))
                .map((t) => t.id),
          ]);
        },
      );
    }
  }

  Future<void> _importM3u(BuildContext context, WidgetRef ref) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['m3u', 'm3u8'],
    );
    if (result?.files.single.path == null) return;
    try {
      final imported = await FileExchange(
        ref.read(databaseProvider),
      ).importPlaylist(result!.files.single.path!);
      ref.read(selectedPlaylistIdProvider.notifier).select(imported.playlistId);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Imported ${imported.imported} tracks; ${imported.skipped} missing or unsupported.',
            ),
          ),
        );
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not import playlist. Check the file and try again.',
            ),
          ),
        );
      }
    }
  }

  Future<void> _exportM3u(
    BuildContext context,
    WidgetRef ref,
    String name,
    List<db.Track> tracks,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final exchange = FileExchange(ref.read(databaseProvider));
    try {
      final path = await FilePicker.platform.saveFile(
        fileName: '${safeFileName(name)}.m3u8',
        type: FileType.custom,
        allowedExtensions: ['m3u8'],
      );
      if (path == null) return;
      await exchange.exportPlaylist(withExtension(path, '.m3u8'), tracks);
      messenger.showSnackBar(
        const SnackBar(content: Text('Playlist exported.')),
      );
    } catch (e, st) {
      LocalLog.write(e, st);
      messenger.showSnackBar(
        const SnackBar(
          content: Text(
            'Could not export the playlist. Choose another folder and try again.',
          ),
        ),
      );
    }
  }

  PopupMenuItem<String> _menuItem(
    String value,
    IconData icon,
    String label,
    ElectrowaveColors colors,
  ) {
    return PopupMenuItem(
      value: value,
      child: Row(
        children: [
          Icon(icon, color: colors.textSecondary, size: 18),
          const SizedBox(width: 10),
          Text(label, style: TextStyle(color: colors.textSecondary)),
        ],
      ),
    );
  }

  /// Opens the library picker and appends whatever comes back.
  Future<void> _addSongs(
    BuildContext context,
    WidgetRef ref,
    int playlistId,
    String name,
  ) async {
    final trackIds = await TrackPickerDialog.show(
      context,
      title: 'Add songs to "$name"',
      playlistId: playlistId,
    );
    if (trackIds == null || trackIds.isEmpty) return;

    final added = await ref
        .read(databaseProvider)
        .addTracksToPlaylist(playlistId, trackIds);
    if (!context.mounted) return;

    final skipped = trackIds.length - added;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          skipped == 0
              ? 'Added $added ${added == 1 ? 'song' : 'songs'} to "$name".'
              : 'Added $added, skipped $skipped already in "$name".',
        ),
      ),
    );
  }

  db.Playlist? _findPlaylist(List<db.Playlist>? playlists, int? id) {
    if (playlists == null || id == null) return null;
    for (final playlist in playlists) {
      if (playlist.id == id) return playlist;
    }
    return null;
  }

  void _confirmDeletePlaylist(
    BuildContext context,
    WidgetRef ref,
    db.Playlist playlist,
  ) {
    final colors = context.colors;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(
          'Delete Playlist',
          style: TextStyle(color: colors.textPrimary),
        ),
        content: Text(
          'Are you sure you want to delete "${playlist.name}"?',
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: colors.textFaint)),
          ),
          TextButton(
            onPressed: () async {
              final database = ref.read(databaseProvider);

              final members = await database.deletePlaylist(playlist.id);

              if (ref.read(selectedPlaylistIdProvider) == playlist.id) {
                ref.read(selectedPlaylistIdProvider.notifier).select(null);
              }

              if (context.mounted) {
                Navigator.pop(context);
                showUndo(
                  context,
                  'Playlist deleted.',
                  () => database.restorePlaylist(playlist, members),
                );
              }
            },
            child: const Text(
              'Delete',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
  }

  void _renamePlaylist(
    BuildContext context,
    WidgetRef ref,
    db.Playlist playlist,
  ) {
    final colors = context.colors;
    final controller = TextEditingController(text: playlist.name);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(
          'Rename Playlist',
          style: TextStyle(color: colors.textPrimary),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: TextStyle(color: colors.textPrimary),
          decoration: InputDecoration(
            enabledBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: colors.border),
            ),
            focusedBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: colors.accent),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: colors.textFaint)),
          ),
          TextButton(
            onPressed: () async {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                await ref
                    .read(databaseProvider)
                    .renamePlaylist(playlist.id, name);
              }
              if (context.mounted) Navigator.pop(context);
            },
            child: Text(
              'Rename',
              style: TextStyle(
                color: colors.accent,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _playAll(WidgetRef ref, List<db.Track> tracks, {required bool shuffle}) {
    if (tracks.isEmpty) return;
    ref.read(shuffleProvider.notifier).set(shuffle);
    final index = shuffle ? Random().nextInt(tracks.length) : 0;
    ref.read(playbackControllerProvider).playFromContext(tracks, index);
  }

  /// Drag-to-reorder track list. A DataTable can't be reordered, so the
  /// playlist body is a list — the order *is* the point of a playlist.
  Widget _playlistTracks(
    BuildContext context,
    WidgetRef ref,
    int playlistId,
    String playlistName,
    List<db.Track> tracks,
  ) {
    final colors = context.colors;
    final smart = (ref.watch(playlistsProvider).value ?? []).any(
      (p) => p.id == playlistId && p.rulesJson != null,
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${tracks.length} tracks',
                  style: TextStyle(color: colors.textFaint, fontSize: 12),
                ),
                const SizedBox(width: 16),
                IconButton(
                  tooltip: 'Select multiple tracks',
                  onPressed: () =>
                      ref.read(_selectionModeProvider.notifier).toggle(),
                  icon: const Icon(Icons.checklist),
                ),
                IconButton(
                  tooltip: 'Export M3U8 playlist',
                  icon: const Icon(Icons.download),
                  onPressed: () =>
                      _exportM3u(context, ref, playlistName, tracks),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.accent,
                    foregroundColor: colors.onAccent,
                  ),
                  onPressed: () => _playAll(ref, tracks, shuffle: false),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Play'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colors.textSecondary,
                    side: BorderSide(color: colors.border),
                  ),
                  onPressed: () => _playAll(ref, tracks, shuffle: true),
                  icon: const Icon(Icons.shuffle),
                  label: const Text('Shuffle'),
                ),
                if (!smart) const SizedBox(width: 8),
                if (!smart)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: colors.textSecondary,
                      side: BorderSide(color: colors.border),
                    ),
                    onPressed: () =>
                        _addSongs(context, ref, playlistId, playlistName),
                    icon: const Icon(Icons.library_add),
                    label: const Text('Add songs'),
                  ),
              ],
            ),
          ),
        ),
        Expanded(
          child:
              ref.watch(_selectionModeProvider) ||
                  (ref.watch(playlistsProvider).value ?? []).any(
                    (p) => p.id == playlistId && p.rulesJson != null,
                  )
              ? TrackTable(
                  tracks: tracks,
                  onRemoveFromPlaylist: smart
                      ? null
                      : (selected) =>
                            _removeWithUndo(context, ref, playlistId, selected),
                )
              : ReorderableListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  buildDefaultDragHandles: false,
                  itemCount: tracks.length,
                  // onReorderItem hands over the target index already adjusted for
                  // the removed row, so the list can be rebuilt as-is.
                  onReorderItem: (oldIndex, newIndex) {
                    final reordered = [...tracks];
                    final moved = reordered.removeAt(oldIndex);
                    reordered.insert(
                      newIndex.clamp(0, reordered.length),
                      moved,
                    );
                    ref.read(databaseProvider).reorderPlaylist(playlistId, [
                      for (final track in reordered) track.id,
                    ]);
                  },
                  itemBuilder: (context, index) {
                    final track = tracks[index];
                    return GestureDetector(
                      key: ValueKey('playlist-track-${track.id}'),
                      behavior: HitTestBehavior.opaque,
                      onSecondaryTapDown: (details) => _showTrackMenu(
                        context,
                        ref,
                        track,
                        playlistId,
                        details.globalPosition,
                      ),
                      child: ListTile(
                        leading: ArtThumb(path: track.coverArtPath, size: 40),
                        title: Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: colors.textPrimary),
                        ),
                        subtitle: Text(
                          track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.textFaint,
                            fontSize: 12,
                          ),
                        ),
                        onTap: () => ref
                            .read(playbackControllerProvider)
                            .playFromContext(tracks, index),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _formatDurationMs(track.durationMs),
                              style: TextStyle(
                                color: colors.textFaint,
                                fontSize: 12,
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton(
                              tooltip: track.isFavorite
                                  ? 'Remove from favorites'
                                  : 'Add to favorites',
                              icon: Icon(
                                track.isFavorite
                                    ? Icons.favorite
                                    : Icons.favorite_border,
                                size: 18,
                              ),
                              color: track.isFavorite
                                  ? colors.accent
                                  : colors.textFaint,
                              onPressed: () => ref
                                  .read(databaseProvider)
                                  .setFavorite(track.id, !track.isFavorite),
                            ),
                            ReorderableDragStartListener(
                              index: index,
                              child: Icon(
                                Icons.drag_handle,
                                color: colors.textFaint,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.colors;
    final playlistsAsync = ref.watch(playlistsProvider);
    final selectedPlaylistId = ref.watch(selectedPlaylistIdProvider);
    final selectedPlaylist = _findPlaylist(
      playlistsAsync.value,
      selectedPlaylistId,
    );

    return Scaffold(
      backgroundColor: colors.background,
      floatingActionButton: FloatingActionButton(
        backgroundColor: colors.accent,
        onPressed: () {
          showDialog(
            context: context,
            builder: (context) => const CreatePlaylistDialog(),
          );
        },
        child: Icon(Icons.add, color: colors.onAccent),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 900;
          return Flex(
            direction: compact ? Axis.vertical : Axis.horizontal,
            children: [
              if (compact && selectedPlaylistId != null)
                SizedBox(
                  height: 48,
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'All playlists',
                        icon: const Icon(Icons.arrow_back),
                        onPressed: () => ref
                            .read(selectedPlaylistIdProvider.notifier)
                            .select(null),
                      ),
                      Expanded(
                        child: Text(
                          selectedPlaylist?.name ?? 'Playlist',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              if (!compact || selectedPlaylistId == null)
                Container(
                  width: compact ? double.infinity : 250,
                  height: compact ? constraints.maxHeight : null,
                  decoration: BoxDecoration(
                    border: Border(right: BorderSide(color: colors.border)),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Row(
                          children: [
                            TextButton.icon(
                              onPressed: () => _importM3u(context, ref),
                              icon: const Icon(Icons.upload),
                              label: const Text('Import M3U'),
                            ),
                            IconButton(
                              tooltip: 'New smart playlist',
                              icon: const Icon(Icons.auto_awesome_motion),
                              onPressed: () async {
                                final database = ref.read(databaseProvider);
                                final id = await database.createPlaylist(
                                  'Smart playlist',
                                );
                                await (database.update(
                                  database.playlists,
                                )..where((p) => p.id.equals(id))).write(
                                  const db.PlaylistsCompanion(
                                    rulesJson: drift.Value('{}'),
                                  ),
                                );
                                ref
                                    .read(selectedPlaylistIdProvider.notifier)
                                    .select(id);
                                final playlist = await (database.select(
                                  database.playlists,
                                )..where((p) => p.id.equals(id))).getSingle();
                                if (context.mounted) {
                                  await showDialog(
                                    context: context,
                                    builder: (_) => PlaylistDetailsDialog(
                                      playlist: playlist,
                                    ),
                                  );
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: playlistsAsync.when(
                          data: (allPlaylists) {
                            int compare(String a, String b) =>
                                a.toLowerCase().compareTo(b.toLowerCase());
                            final playlists = [...allPlaylists]
                              ..sort((a, b) {
                                final folder = compare(
                                  a.folder ?? '',
                                  b.folder ?? '',
                                );
                                return folder != 0
                                    ? folder
                                    : compare(a.name, b.name);
                              });
                            if (playlists.isEmpty) {
                              return Center(
                                child: Text(
                                  'No playlists yet.',
                                  style: TextStyle(color: colors.textFaint),
                                ),
                              );
                            }
                            return ListView.builder(
                              itemCount: playlists.length,
                              itemBuilder: (context, index) {
                                final playlist = playlists[index];
                                final isSelected =
                                    playlist.id == selectedPlaylistId;

                                return GestureDetector(
                                  onSecondaryTapDown: (d) async {
                                    final tracks = await ref.read(
                                      playlistTracksProvider(
                                        playlist.id,
                                      ).future,
                                    );
                                    if (context.mounted) {
                                      await showTrackActions(
                                        context,
                                        ref,
                                        tracks,
                                        d.globalPosition,
                                      );
                                    }
                                  },
                                  child: ListTile(
                                    selected: isSelected,
                                    selectedTileColor: colors.surface,
                                    leading: Icon(
                                      playlist.rulesJson == null
                                          ? Icons.queue_music
                                          : Icons.auto_awesome_motion,
                                      color: isSelected
                                          ? colors.accent
                                          : colors.textFaint,
                                    ),
                                    subtitle: playlist.folder == null
                                        ? null
                                        : Text(
                                            playlist.folder!,
                                            style: TextStyle(
                                              color: colors.textFaint,
                                            ),
                                          ),
                                    title: Text(
                                      playlist.name,
                                      style: TextStyle(
                                        color: isSelected
                                            ? colors.accent
                                            : colors.textSecondary,
                                        fontWeight: isSelected
                                            ? FontWeight.bold
                                            : FontWeight.normal,
                                      ),
                                    ),
                                    trailing: PopupMenuButton<String>(
                                      tooltip: 'Playlist actions',
                                      color: colors.surfaceAlt,
                                      icon: Icon(
                                        Icons.more_vert,
                                        color: colors.textFaint,
                                        size: 20,
                                      ),
                                      onSelected: (value) {
                                        if (value == 'organize') {
                                          showDialog(
                                            context: context,
                                            builder: (_) =>
                                                PlaylistDetailsDialog(
                                                  playlist: playlist,
                                                ),
                                          );
                                        } else if (value == 'add') {
                                          _addSongs(
                                            context,
                                            ref,
                                            playlist.id,
                                            playlist.name,
                                          );
                                        } else if (value == 'rename') {
                                          _renamePlaylist(
                                            context,
                                            ref,
                                            playlist,
                                          );
                                        } else if (value == 'delete') {
                                          _confirmDeletePlaylist(
                                            context,
                                            ref,
                                            playlist,
                                          );
                                        }
                                      },
                                      itemBuilder: (context) => [
                                        _menuItem(
                                          'organize',
                                          Icons.folder_copy_outlined,
                                          'Folder & smart rules...',
                                          colors,
                                        ),
                                        if (playlist.rulesJson == null)
                                          _menuItem(
                                            'add',
                                            Icons.library_add,
                                            'Add songs…',
                                            colors,
                                          ),
                                        _menuItem(
                                          'rename',
                                          Icons.drive_file_rename_outline,
                                          'Rename',
                                          colors,
                                        ),
                                        _menuItem(
                                          'delete',
                                          Icons.delete_outline,
                                          'Delete',
                                          colors,
                                        ),
                                      ],
                                    ),
                                    onTap: () {
                                      ref
                                          .read(
                                            selectedPlaylistIdProvider.notifier,
                                          )
                                          .select(playlist.id);
                                    },
                                  ),
                                );
                              },
                            );
                          },
                          loading: () => Center(
                            child: CircularProgressIndicator(
                              color: colors.accent,
                            ),
                          ),
                          error: (err, stack) => RetryMessage(
                            onRetry: () => ref.invalidate(playlistsProvider),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

              if (!compact || selectedPlaylistId != null)
                Expanded(
                  child: selectedPlaylistId == null
                      ? Center(
                          child: Text(
                            'Select a playlist to view its tracks.',
                            style: TextStyle(color: colors.textFaint),
                          ),
                        )
                      : Consumer(
                          builder: (context, ref, child) {
                            final tracksAsync = ref.watch(
                              playlistTracksProvider(selectedPlaylistId),
                            );

                            final name = selectedPlaylist?.name ?? 'playlist';

                            return tracksAsync.when(
                              data: (tracks) {
                                if (tracks.isEmpty) {
                                  final smart =
                                      selectedPlaylist?.rulesJson != null;
                                  return Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          smart
                                              ? 'No songs match this playlist\'s rules yet.'
                                              : 'This playlist is empty.',
                                          style: TextStyle(
                                            color: colors.textFaint,
                                          ),
                                        ),
                                        if (!smart) ...[
                                          const SizedBox(height: 12),
                                          FilledButton.icon(
                                            style: FilledButton.styleFrom(
                                              backgroundColor: colors.accent,
                                              foregroundColor: colors.onAccent,
                                            ),
                                            onPressed: () => _addSongs(
                                              context,
                                              ref,
                                              selectedPlaylistId,
                                              name,
                                            ),
                                            icon: const Icon(Icons.library_add),
                                            label: const Text('Add songs'),
                                          ),
                                        ],
                                      ],
                                    ),
                                  );
                                }
                                return _playlistTracks(
                                  context,
                                  ref,
                                  selectedPlaylistId,
                                  name,
                                  tracks,
                                );
                              },
                              loading: () => Center(
                                child: CircularProgressIndicator(
                                  color: colors.accent,
                                ),
                              ),
                              error: (err, stack) => RetryMessage(
                                onRetry: () => ref.invalidate(
                                  playlistTracksProvider(selectedPlaylistId),
                                ),
                              ),
                            );
                          },
                        ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class CreatePlaylistDialog extends ConsumerStatefulWidget {
  const CreatePlaylistDialog({super.key});

  @override
  ConsumerState<CreatePlaylistDialog> createState() =>
      _CreatePlaylistDialogState();
}

class _CreatePlaylistDialogState extends ConsumerState<CreatePlaylistDialog> {
  final TextEditingController _controller = TextEditingController();

  /// Songs picked before the playlist exists, in the order they will be
  /// appended once it does.
  List<int> _trackIds = const [];
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _pickTracks() async {
    final name = _controller.text.trim();
    final picked = await TrackPickerDialog.show(
      context,
      title: name.isEmpty ? 'Choose songs' : 'Choose songs for "$name"',
      confirmLabel: 'Add',
    );
    if (picked == null || !mounted) return;
    setState(() => _trackIds = picked);
  }

  Future<void> _create() async {
    final name = _controller.text.trim();
    if (name.isEmpty || _saving) return;

    setState(() => _saving = true);
    final database = ref.read(databaseProvider);
    final playlistId = await database.createPlaylist(name);
    if (_trackIds.isNotEmpty) {
      await database.addTracksToPlaylist(playlistId, _trackIds);
    }
    // Jump straight to what was just made — otherwise the new playlist lands
    // in the sidebar and the pane behind the dialog stays on the old one.
    ref.read(selectedPlaylistIdProvider.notifier).select(playlistId);

    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final count = _trackIds.length;

    return AlertDialog(
      backgroundColor: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text(
        'Create New Playlist',
        style: TextStyle(color: colors.textPrimary),
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _controller,
              autofocus: true,
              style: TextStyle(color: colors.textPrimary),
              onSubmitted: (_) => _create(),
              decoration: InputDecoration(
                hintText: 'e.g., Late Night Coding',
                hintStyle: TextStyle(color: colors.textFaint),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.border),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.accent),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: count == 0
                          ? colors.textSecondary
                          : colors.accent,
                      side: BorderSide(
                        color: count == 0 ? colors.border : colors.accent,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: _saving ? null : _pickTracks,
                    icon: const Icon(Icons.library_music, size: 18),
                    label: Text(
                      count == 0
                          ? 'Choose songs from library'
                          : '$count ${count == 1 ? 'song' : 'songs'} chosen — edit',
                    ),
                  ),
                ),
                if (count > 0)
                  IconButton(
                    tooltip: 'Clear chosen songs',
                    icon: Icon(Icons.close, color: colors.textFaint, size: 18),
                    onPressed: _saving
                        ? null
                        : () => setState(() => _trackIds = const []),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Optional — you can also add songs later.',
              style: TextStyle(color: colors.textFaint, fontSize: 11),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: colors.textFaint)),
        ),
        TextButton(
          onPressed: _saving ? null : _create,
          child: Text(
            'Create',
            style: TextStyle(color: colors.accent, fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}
