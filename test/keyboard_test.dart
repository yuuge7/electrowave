import 'package:electrowave/core/database/app_database.dart';
import 'package:electrowave/features/library/views/track_table.dart';
import 'package:electrowave/features/player/providers/player_provider.dart';
import 'package:electrowave/features/player/providers/queue_provider.dart';
import 'package:electrowave/shared/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Track track(int id, {bool missing = false}) => Track(
  id: id,
  filePath: '/$id.flac',
  title: 'Song $id',
  artist: 'Artist',
  album: 'Album',
  durationMs: 100000,
  isDeleted: false,
  isMissing: missing,
  rating: 0,
  totalPlayCount: 0,
  isFavorite: false,
);

class RecordingController implements PlaybackController {
  final played = <int>[];
  @override
  void playFromContext(List<Track> tracks, int index) =>
      played.add(tracks[index].id);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('range selection, key repeat and Enter follow the cursor', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = RecordingController();
    final tracks = ValueNotifier([for (var i = 0; i < 6; i++) track(i)]);
    addTearDown(tracks.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [playbackControllerProvider.overrideWithValue(controller)],
        child: MaterialApp(
          theme: buildAppTheme(Brightness.dark),
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: tracks,
              builder: (_, value, _) => TrackTable(tracks: value),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Song 1'));
    await tester.pump(const Duration(milliseconds: 350));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(find.text('4 selected'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.text('3 selected'), findsOneWidget);

    // Another order moves the highlighted row; Enter still plays it.
    await tester.tap(find.text('Song 4'));
    await tester.pump(const Duration(milliseconds: 350));
    tracks.value = tracks.value.reversed.toList();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(controller.played, [4]);
  });

  test('removed tracks are skipped wherever they wait', () {
    final queue = QueueState(
      context: [track(1), track(2), track(3)],
      contextIndex: 0,
      manualQueue: [track(9), track(8)],
    );
    NextTrack? next(QueueState queue, Set<int> unavailable) => chooseNext(
      queue,
      shuffle: false,
      repeat: PlaybackRepeatMode.off,
      unavailable: unavailable,
    );
    expect(next(queue, {9})!.track.id, 8);
    expect(next(queue, {9})!.queue.manualQueue, isEmpty);
    expect(next(queue.copyWith(manualQueue: []), {2})!.track.id, 3);
    expect(next(queue.copyWith(manualQueue: []), {2, 3}), isNull);
  });
}
