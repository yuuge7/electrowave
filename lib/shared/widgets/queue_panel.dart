import '../../features/library/providers/library_provider.dart';
import '../../features/library/views/track_actions.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../features/player/providers/player_provider.dart';
import '../../features/player/providers/queue_provider.dart';
import '../../core/database/app_database.dart' as db;
import '../theme/app_theme.dart';

/// Spotify-style queue side panel: now playing, the manual "Next in queue"
/// section, then the upcoming tracks from the current playback context.
class QueuePanel extends ConsumerWidget {
  const QueuePanel({super.key});

  Widget _sectionHeader(
    String text,
    ElectrowaveColors colors, {
    Widget? trailing,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: colors.textPrimary,
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }

  Widget _trackTile(
    db.Track track,
    ElectrowaveColors colors, {
    bool highlighted = false,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    final placeholder = Icon(
      Icons.music_note,
      color: colors.textFaint,
      size: 18,
    );

    return ListTile(
      dense: true,
      onTap: onTap,
      leading: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: colors.surfaceAlt,
          borderRadius: BorderRadius.circular(6),
        ),
        clipBehavior: Clip.antiAlias,
        child: track.coverArtPath != null
            ? Image.file(
                File(track.coverArtPath!),
                fit: BoxFit.cover,
                cacheWidth: 96,
                errorBuilder: (context, error, stackTrace) => placeholder,
              )
            : placeholder,
      ),
      title: Text(
        track.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: highlighted ? colors.accent : colors.textSecondary,
          fontWeight: highlighted ? FontWeight.bold : FontWeight.normal,
          fontSize: 13,
        ),
      ),
      subtitle: Text(
        track.artist,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: colors.textFaint, fontSize: 11),
      ),
      trailing: trailing,
    );
  }

  Widget _header(String text, ElectrowaveColors colors, {Widget? trailing}) =>
      SliverToBoxAdapter(
        child: _sectionHeader(text, colors, trailing: trailing),
      );

  void _clearQueue(BuildContext context, WidgetRef ref) {
    final before = ref.read(queueProvider);
    // The panel can be closed before Undo is pressed.
    final notifier = ref.read(queueProvider.notifier);
    notifier.clearQueue();
    showUndo(context, 'Queue cleared.', () async {
      notifier.playAllNext(before.manualQueue);
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(queueProvider);
    final currentTrack = ref.watch(liveCurrentTrackProvider);
    final controller = ref.read(playbackControllerProvider);
    final unavailable = ref.watch(unavailableTracksProvider).value ?? const {};
    // Positions in the context; tracks that will be skipped are left out.
    final upcoming = [
      if (queue.contextIndex >= 0)
        for (var i = queue.contextIndex + 1; i < queue.context.length; i++)
          if (!queue.context[i].isMissing &&
              !unavailable.contains(queue.context[i].id))
            i,
    ];
    final colors = context.colors;

    return Container(
      width: 320,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(left: BorderSide(color: colors.border)),
      ),
      child: Material(
        color: colors.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Queue',
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontWeight: FontWeight.bold,
                        fontSize: 18,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: Icon(Icons.close, color: colors.textFaint, size: 20),
                    onPressed: () =>
                        ref.read(queuePanelVisibleProvider.notifier).close(),
                  ),
                ],
              ),
            ),
            Expanded(
              // A context can be the whole library, so rows are built lazily.
              child: CustomScrollView(
                slivers: [
                  if (currentTrack != null) ...[
                    _header('Now playing', colors),
                    SliverToBoxAdapter(
                      child: _trackTile(
                        currentTrack,
                        colors,
                        highlighted: true,
                      ),
                    ),
                  ],
                  if (queue.manualQueue.isNotEmpty) ...[
                    _header(
                      'Next in queue',
                      colors,
                      trailing: TextButton(
                        onPressed: () => _clearQueue(context, ref),
                        child: Text(
                          'Clear',
                          style: TextStyle(
                            color: colors.textFaint,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                    // Drag to reorder what plays next.
                    SliverReorderableList(
                      itemCount: queue.manualQueue.length,
                      // onReorderItem hands over the index already adjusted for
                      // the removed item, which is what reorderQueue expects.
                      onReorderItem: (oldIndex, newIndex) => ref
                          .read(queueProvider.notifier)
                          .reorderQueue(oldIndex, newIndex),
                      itemBuilder: (context, index) {
                        final track = queue.manualQueue[index];
                        return ReorderableDragStartListener(
                          key: ValueKey('queue-$index-${track.id}'),
                          index: index,
                          // A row being dragged leaves the panel's Material.
                          child: Material(
                            color: colors.surface,
                            child: _trackTile(
                              track,
                              colors,
                              onTap: () => controller.playQueuedAt(index),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.drag_handle,
                                    color: colors.textFaint,
                                    size: 16,
                                  ),
                                  IconButton(
                                    tooltip: 'Remove from queue',
                                    icon: Icon(
                                      Icons.close,
                                      color: colors.textFaint,
                                      size: 16,
                                    ),
                                    onPressed: () => ref
                                        .read(queueProvider.notifier)
                                        .removeFromQueue(index),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                  if (upcoming.isNotEmpty) ...[
                    _header('Next up', colors),
                    SliverList.builder(
                      itemCount: upcoming.length,
                      itemBuilder: (context, index) => _trackTile(
                        queue.context[upcoming[index]],
                        colors,
                        onTap: () => controller.playFromContext(
                          queue.context,
                          upcoming[index],
                        ),
                      ),
                    ),
                  ],
                  if (currentTrack == null &&
                      queue.manualQueue.isEmpty &&
                      upcoming.isEmpty)
                    SliverPadding(
                      padding: const EdgeInsets.all(24),
                      sliver: SliverToBoxAdapter(
                        child: Text(
                          'Nothing queued.\nPlay a track or right-click one to add it to the queue.',
                          style: TextStyle(
                            color: colors.textFaint,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
