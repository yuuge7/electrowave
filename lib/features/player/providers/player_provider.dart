import '../services/listening_tail.dart';
import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'package:flutter/foundation.dart' show setEquals;
import '../../../core/local_log.dart';
import '../../../main.dart' show databaseProvider;
import '../../library/providers/library_provider.dart';
import '../../settings/providers/settings_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import '../../../core/database/app_database.dart' as db;
import '../services/audio_engine.dart';
import 'queue_provider.dart';
import 'sleep_timer_provider.dart';

// --- 1. REPEAT AND SHUFFLE STATES ---

// Renamed to avoid collision with Flutter's built-in RepeatMode
enum PlaybackRepeatMode { off, all, one }

class RepeatModeNotifier extends Notifier<PlaybackRepeatMode> {
  @override
  PlaybackRepeatMode build() => PlaybackRepeatMode.off;

  void cycle() {
    state = state == PlaybackRepeatMode.off
        ? PlaybackRepeatMode.all
        : state == PlaybackRepeatMode.all
        ? PlaybackRepeatMode.one
        : PlaybackRepeatMode.off;
  }

  void set(PlaybackRepeatMode mode) => state = mode;
}

final repeatModeProvider =
    NotifierProvider<RepeatModeNotifier, PlaybackRepeatMode>(
      RepeatModeNotifier.new,
    );

class ShuffleNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;

  void set(bool value) => state = value;
}

final shuffleProvider = NotifierProvider<ShuffleNotifier, bool>(
  ShuffleNotifier.new,
);

// --- 2. CURRENT TRACK NOTIFIER ---

class CurrentTrackNotifier extends Notifier<db.Track?> {
  @override
  db.Track? build() => null;

  void setTrack(db.Track? track) {
    state = track;
  }
}

final currentTrackProvider = NotifierProvider<CurrentTrackNotifier, db.Track?>(
  CurrentTrackNotifier.new,
);

/// The current track with later favourite, tag and cover edits applied.
/// [currentTrackProvider] keeps the row as it was when playback started.
final liveCurrentTrackProvider = Provider<db.Track?>((ref) {
  final snapshot = ref.watch(currentTrackProvider);
  if (snapshot == null) return null;
  return ref.watch(liveTrackProvider(snapshot.id)).value ?? snapshot;
});

/// The volume the user chose. Crossfade and the sleep timer scale what is
/// heard without touching it, so the slider, the saved session and the media
/// controls never pick up a half-faded value.
class PlayerVolume extends Notifier<double> {
  double _crossfade = 1, _sleep = 1, _beforeMute = 100;

  @override
  double build() => 100;

  /// What a track at full crossfade level sounds like right now.
  double get target => state * _sleep;

  Future<void> set(double volume) async {
    if (volume.isNaN) return;
    state = volume.clamp(0.0, 100.0);
    await _apply();
  }

  Future<void> toggleMute() async {
    if (state > 0) {
      _beforeMute = state;
      await set(0);
    } else {
      await set(_beforeMute);
    }
  }

  Future<void> setCrossfade(double factor) async {
    if (_crossfade == factor) return;
    _crossfade = factor;
    await _apply();
  }

  Future<void> setSleepFade(double factor) async {
    if (_sleep == factor) return;
    _sleep = factor;
    await _apply();
  }

  Future<void> _apply() =>
      ref.read(playerProvider).setVolume(target * _crossfade);
}

final playerVolumeProvider = NotifierProvider<PlayerVolume, double>(
  PlayerVolume.new,
);

// --- 3. PLAYBACK CONTROLLER ---
// This safely gives our functions access to all providers without WidgetRef/Ref type errors

class NextTrack {
  const NextTrack(this.track, this.queue);
  final db.Track track;
  final QueueState queue;
}

/// One decision shared by gapless preloading, manual next, and unit tests.
NextTrack? chooseNext(
  QueueState queue, {
  required bool shuffle,
  required PlaybackRepeatMode repeat,
  db.Track? current,
  bool completed = true,
  Random? random,
  Set<int> unavailable = const {},
}) {
  bool playable(db.Track track) =>
      !track.isMissing && !track.isDeleted && !unavailable.contains(track.id);
  if (repeat == PlaybackRepeatMode.one &&
      completed &&
      current != null &&
      playable(current)) {
    return NextTrack(current, queue);
  }
  final manual = [...queue.manualQueue];
  while (manual.isNotEmpty) {
    final track = manual.removeAt(0);
    if (playable(track)) {
      return NextTrack(
        track,
        queue.copyWith(manualQueue: manual, playingFromManualQueue: true),
      );
    }
  }
  final available = <int>[
    for (var i = 0; i < queue.context.length; i++)
      if (playable(queue.context[i])) i,
  ];
  if (available.isEmpty) return null;
  int? index;
  if (shuffle) {
    final alternatives = available
        .where((i) => i != queue.contextIndex)
        .toList();
    final choices = alternatives.isEmpty ? available : alternatives;
    index = choices[(random ?? Random()).nextInt(choices.length)];
  } else {
    for (final i in available) {
      if (i > queue.contextIndex) {
        index = i;
        break;
      }
    }
    if (index == null && repeat == PlaybackRepeatMode.all) {
      index = available.first;
    }
  }
  if (index == null) return null;
  return NextTrack(
    queue.context[index],
    queue.copyWith(
      contextIndex: index,
      manualQueue: manual,
      playingFromManualQueue: false,
    ),
  );
}

class PlaybackController {
  PlaybackController(this.ref) {
    final player = ref.read(playerProvider);
    _subscriptions.add(player.stream.playlist.listen(_onPlaylist));
    _subscriptions.add(player.stream.position.listen((_) => _maybeCrossfade()));
    _subscriptions.add(
      player.stream.completed.listen((done) {
        if (!done || _opening || _fading) return;
        _onCompleted();
      }),
    );
    _subscriptions.add(
      player.stream.playing.listen((playing) {
        final tail = _tail;
        if (tail != null) {
          unawaited(playing ? tail.play() : tail.pause());
        }
      }),
    );
    ref.listen(queueProvider, (_, _) => _scheduleSync());
    ref.listen(shuffleProvider, (_, _) => _scheduleSync());
    ref.listen(repeatModeProvider, (_, _) => _scheduleSync());
    ref.listen(sleepTimerProvider, (_, _) => _scheduleSync());
    // The queue holds snapshots: a track removed from the library (or found
    // missing) while it waits there must not play, and must be playable again
    // after an undo. Not through a provider: Riverpod pauses streams that only
    // providers without a listening widget use, and this is one of those.
    _subscriptions.add(
      ref.read(databaseProvider).watchUnavailableIds().listen((ids) {
        if (setEquals(ids, _unavailable)) return;
        _unavailable = ids;
        _scheduleSync();
      }, onError: LocalLog.write),
    );
    ref.onDispose(() {
      _disposed = true;
      unawaited(_seeks.close());
      for (final subscription in _subscriptions) {
        unawaited(subscription.cancel());
      }
      unawaited(_stopTail());
    });
  }
  final Ref ref;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  NextTrack? _prepared;
  String? _preparedUri;
  int _preparedIndex = -1;
  bool _opening = false,
      _syncing = false,
      _syncAgain = false,
      _disposed = false,
      _fading = false;
  int _generation = 0;
  Player? _tail;
  Future<void> _nativePending = Future.value();
  Set<int> _unavailable = const {};
  final _seeks = StreamController<Duration>.broadcast();

  /// Context positions already played, so "previous" retraces a shuffled
  /// order instead of jumping to the neighbour in the unshuffled list.
  final List<int> _history = [];

  /// Positions the user jumped to, for media controls that track progress.
  Stream<Duration> get seeks => _seeks.stream;

  PlayerVolume get _volume => ref.read(playerVolumeProvider.notifier);

  void _onCompleted() {
    final timer = ref.read(sleepTimerProvider);
    if (timer?.endOfTrack ?? false) {
      unawaited(ref.read(sleepTimerProvider.notifier).fireNow());
      return;
    }
    // Native playlist transitions handle all preloaded tracks. Completion
    // is only emitted at its end (e.g. no next playable file).
    if (_prepared == null) playNextTrack(fromCompletion: true);
  }

  /// Moves the queue on, remembering where it was.
  void _advance(QueueState next) {
    final index = ref.read(queueProvider).contextIndex;
    if (index >= 0 && next.contextIndex != index) _remember(index);
    ref.read(queueProvider.notifier).replace(next);
  }

  void _remember(int index) {
    _history.add(index);
    if (_history.length > 500) _history.removeAt(0);
  }

  /// The library's current row for [track], or null when it can't be played:
  /// removed from the library, or its file is gone. Files that were moved and
  /// relinked play from their new location.
  Future<db.Track?> _playable(db.Track track) async {
    db.Track? row = track;
    try {
      row = await ref.read(databaseProvider).trackById(track.id);
    } catch (e, st) {
      LocalLog.write(e, st);
    }
    if (row == null || row.isDeleted) return null;
    return await File(row.filePath).exists() ? row : null;
  }

  /// Marking the queue snapshot avoids retry loops before a rescan.
  void _markMissing(int id) {
    final q = ref.read(queueProvider);
    ref
        .read(queueProvider.notifier)
        .replace(
          q.copyWith(
            context: q.context
                .map((t) => t.id == id ? t.copyWith(isMissing: true) : t)
                .toList(),
            manualQueue: q.manualQueue.where((t) => t.id != id).toList(),
          ),
        );
  }

  // Opening and editing the native playlist must be one ordered operation.
  // media_kit serializes individual calls, but an older preload could still
  // append to a newer open between those calls and change the selected song.
  Future<void> _serialize(Future<void> Function() operation) {
    final result = _nativePending.then((_) async {
      if (!_disposed) await operation();
    });
    _nativePending = result.catchError(
      (Object e, StackTrace st) => LocalLog.write(e, st),
    );
    return result;
  }

  Future<void> _stopTail() async {
    final tail = _tail;
    _tail = null;
    if (tail != null) await tail.dispose();
    // Another crossfade may have started while the old player shut down.
    if (_tail != null) return;
    _fading = false;
    if (!_disposed) await _volume.setCrossfade(1);
  }

  Future<void> _open(
    db.Track track, {
    bool play = true,
    Duration start = Duration.zero,
  }) {
    final generation = ++_generation;
    _opening = true;
    _prepared = null;
    return _serialize(
      () => _openNow(track, generation, play: play, start: start),
    );
  }

  Future<void> _openNow(
    db.Track requested,
    int generation, {
    required bool play,
    required Duration start,
  }) async {
    if (generation != _generation || _disposed) return;
    await _stopTail();
    if (generation != _generation || _disposed) return;
    try {
      final track = await _playable(requested);
      if (generation != _generation || _disposed) return;
      if (track == null) {
        LocalLog.write('File missing: ${requested.filePath}');
        _markMissing(requested.id);
        _opening = false;
        // A restored session stays silent, whatever happened to its track.
        if (play) playNextTrack();
        return;
      }
      ref.read(currentTrackProvider.notifier).setTrack(track);
      final player = ref.read(playerProvider);
      await player.open(
        Playlist([Media(track.filePath, start: start)]),
        play: play,
      );
      if (generation != _generation || _disposed) return;
      await ref.read(audioEngineProvider).reapplyRate();
      await ref.read(audioEngineProvider).setTrackGain(track.replayGainDb);
    } catch (e, st) {
      LocalLog.write(e, st);
    } finally {
      if (generation == _generation) {
        _opening = false;
        _scheduleSync();
      }
    }
  }

  Future<void> seek(Duration position) async {
    await _stopTail();
    if (_disposed) return;
    await ref.read(playerProvider).seek(position);
    if (!_disposed) _seeks.add(position);
  }

  Future<void> setVolume(double volume) => _volume.set(volume);

  Future<void> play() async {
    final track = ref.read(currentTrackProvider);
    if (track == null) return;
    final player = ref.read(playerProvider);
    // media_kit restarts the first item of its native playlist at EOF. Our
    // playlist also contains earlier gapless tracks, so reopen the displayed
    // track instead of silently playing an older song under its metadata.
    if (player.state.completed || player.state.playlist.medias.isEmpty) {
      await _open(track);
    } else {
      await player.play();
    }
  }

  Future<void> togglePlayback() async {
    final player = ref.read(playerProvider);
    if (player.state.playing && !player.state.completed) {
      await player.pause();
    } else {
      await play();
    }
  }

  Future<void> restoreTrack(db.Track track, Duration start) =>
      _open(track, play: false, start: start);

  void playFromContext(List<db.Track> tracks, int index) {
    if (index < 0 || index >= tracks.length) return;
    final track = tracks[index];
    final q = ref.read(queueProvider);
    if (!identical(tracks, q.context)) {
      _history.clear();
    } else if (q.contextIndex >= 0 && q.contextIndex != index) {
      _remember(q.contextIndex);
    }
    ref.read(queueProvider.notifier).setContext(tracks, index);
    unawaited(_open(track));
  }

  /// Plays the queue entry at [index]. The same song may be queued more than
  /// once; only this entry is used up.
  void playQueuedAt(int index) {
    final q = ref.read(queueProvider);
    if (index < 0 || index >= q.manualQueue.length) return;
    final track = q.manualQueue[index];
    ref
        .read(queueProvider.notifier)
        .replace(
          q.copyWith(
            manualQueue: [...q.manualQueue]..removeAt(index),
            playingFromManualQueue: true,
          ),
        );
    unawaited(_open(track));
  }

  NextTrack? _next({bool completed = true}) => chooseNext(
    ref.read(queueProvider),
    shuffle: ref.read(shuffleProvider),
    repeat: ref.read(repeatModeProvider),
    current: ref.read(currentTrackProvider),
    completed: completed,
    unavailable: _unavailable,
  );

  void playNextTrack({bool fromCompletion = false}) {
    final next = _next(completed: fromCompletion);
    if (next == null) return;
    _advance(next.queue);
    unawaited(_open(next.track));
  }

  void playPreviousTrack() {
    final player = ref.read(playerProvider);
    if (player.state.position > const Duration(seconds: 3)) {
      unawaited(seek(Duration.zero));
      return;
    }
    final q = ref.read(queueProvider);
    bool playable(int i) =>
        i >= 0 &&
        i < q.context.length &&
        !q.context[i].isMissing &&
        !_unavailable.contains(q.context[i].id);
    var index = q.playingFromManualQueue ? q.contextIndex : -1;
    if (!playable(index)) {
      if (ref.read(shuffleProvider)) {
        index = -1;
        while (_history.isNotEmpty && !playable(index)) {
          index = _history.removeLast();
        }
      } else {
        index = q.contextIndex - 1;
        while (index >= 0 && !playable(index)) {
          index--;
        }
        if (_history.isNotEmpty && _history.last == index) {
          _history.removeLast();
        }
      }
    }
    if (!playable(index)) {
      unawaited(seek(Duration.zero));
      return;
    }
    ref.read(queueProvider.notifier).moveToContextIndex(index);
    unawaited(_open(q.context[index]));
  }

  void _scheduleSync() {
    if (_disposed) return;
    _syncAgain = true;
    scheduleMicrotask(_syncUpcoming);
  }

  Future<void> _syncUpcoming() async {
    if (_syncing || _opening || _disposed || _fading) return;
    _syncing = true;
    final generation = _generation;
    try {
      await _serialize(() async {
        do {
          _syncAgain = false;
          if (generation != _generation || _opening || _disposed || _fading) {
            return;
          }
          final player = ref.read(playerProvider);
          if (ref.read(currentTrackProvider) == null ||
              player.state.playlist.medias.isEmpty) {
            break;
          }
          var next = (ref.read(sleepTimerProvider)?.endOfTrack ?? false)
              ? null
              : _next();
          // Stale flags can occur between a deletion and a watcher event.
          final attempted = <int>{};
          while (next != null) {
            final fresh = await _playable(next.track);
            if (generation != _generation || _opening || _disposed) return;
            if (fresh != null) {
              next = NextTrack(fresh, next.queue);
              break;
            }
            if (!attempted.add(next.track.id)) {
              next = null;
              break;
            }
            _markMissing(next.track.id);
            next = _next();
          }
          if (generation != _generation || _opening || _disposed) return;
          final index = player.state.playlist.index;
          // A queue edit can change the state captured for the next track even
          // when its file is unchanged. Keep that snapshot without rebuilding
          // the native playlist while it is about to advance.
          if (next != null &&
              _prepared?.track.id == next.track.id &&
              _preparedIndex == index + 1 &&
              player.state.playlist.medias.length > index + 1 &&
              player.state.playlist.medias[index + 1].uri ==
                  Media(next.track.filePath).uri) {
            _prepared = next;
            continue;
          }
          _prepared = null;
          for (
            var i = player.state.playlist.medias.length - 1;
            i > index;
            i--
          ) {
            await player.remove(i);
            if (generation != _generation || _opening || _disposed) return;
          }
          if (next != null) {
            _prepared = next;
            final media = Media(next.track.filePath);
            _preparedUri = media.uri;
            _preparedIndex = index + 1;
            await player.add(media);
          }
        } while (_syncAgain && !_opening && !_disposed);
      });
    } catch (e, st) {
      LocalLog.write(e, st);
    } finally {
      _syncing = false;
    }
  }

  void _onPlaylist(Playlist playlist) {
    if (_opening ||
        _disposed ||
        playlist.index < 0 ||
        playlist.index >= playlist.medias.length) {
      return;
    }
    final next = _prepared;
    if (next == null ||
        playlist.index != _preparedIndex ||
        playlist.medias[playlist.index].uri != _preparedUri) {
      return;
    }
    _prepared = null;
    ref.read(currentTrackProvider.notifier).setTrack(next.track);
    _advance(next.queue);
    unawaited(ref.read(audioEngineProvider).reapplyRate());
    unawaited(
      ref.read(audioEngineProvider).setTrackGain(next.track.replayGainDb),
    );
    _scheduleSync();
  }

  Future<void> _maybeCrossfade() async {
    if (_fading || _opening || _prepared == null || _disposed) return;
    final settings = ref.read(settingsControllerProvider);
    final player = ref.read(playerProvider);
    final remaining = player.state.duration - player.state.position;
    if (settings.crossfadeSeconds <= 0 ||
        settings.exclusiveMode ||
        !player.state.playing ||
        remaining <= Duration.zero ||
        remaining.inMilliseconds > settings.crossfadeSeconds * 1000 ||
        player.state.duration.inSeconds < 5 ||
        (ref.read(sleepTimerProvider)?.endOfTrack ?? false)) {
      return;
    }
    _fading = true;
    final generation = _generation;
    final next = _prepared!;
    final outgoing = ref.read(currentTrackProvider);
    if (outgoing == null) {
      _fading = false;
      return;
    }
    final queue = ref.read(queueProvider);
    final tail = Player();
    _tail = tail;
    bool alive() => generation == _generation && !_disposed && _tail == tail;
    var started = false, completed = false;
    var tailMs = 0;
    Duration? lastTail;
    final tailSubscription = tail.stream.position.listen((position) {
      final previous = lastTail;
      lastTail = position;
      if (_disposed ||
          previous == null ||
          !tail.state.playing ||
          ref.read(currentTrackProvider)?.id == outgoing.id && !_fading) {
        return;
      }
      final delta = (position - previous).inMilliseconds;
      if (delta > 0 && delta <= 2000 * settings.playbackRate) tailMs += delta;
    });
    final engine = AudioEngine(tail);
    try {
      await engine.applyAudioSettings(settings);
      await engine.setTrackGain(outgoing.replayGainDb);
      await engine.setRate(settings.playbackRate);
      await tail.setVolume(0);
      await tail.open(Media(outgoing.filePath, start: player.state.position));
      if (!alive()) return;
      await _serialize(() async {
        // Loading the outgoing copy takes a moment, during which the queue can
        // change or the player can reach the next track by itself. Either way
        // [next] is stale; the following position tick starts over.
        bool current() =>
            alive() &&
            identical(_prepared, next) &&
            identical(ref.read(queueProvider), queue);
        if (!current()) return;
        await _volume.setCrossfade(0);
        if (!alive()) return;
        await tail.setVolume(_volume.target);
        if (!current()) return;
        started = true;
        _prepared = null;
        _opening = true;
        await player.open(Playlist([Media(next.track.filePath)]));
        if (generation != _generation || _disposed) return;
        ref.read(currentTrackProvider.notifier).setTrack(next.track);
        _advance(next.queue);
        _opening = false;
        await ref.read(audioEngineProvider).reapplyRate();
        await ref
            .read(audioEngineProvider)
            .setTrackGain(next.track.replayGainDb);
      });
      if (!started) return;
      // A track shorter than the fade has to be fully in before it ends.
      final half = next.track.durationMs > 0
          ? next.track.durationMs ~/ 2
          : 12000;
      final duration = min(remaining.inMilliseconds, half).clamp(100, 12000);
      while (alive()) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (!alive()) break;
        if (player.state.completed) {
          completed = true;
          break;
        }
        if (!player.state.playing) continue;
        final progress = (player.state.position.inMilliseconds / duration)
            .clamp(0.0, 1.0);
        await tail.setVolume(_volume.target * (1 - progress));
        if (!alive()) break;
        await _volume.setCrossfade(progress);
        if (progress >= 1) break;
      }
    } catch (e, st) {
      LocalLog.write(e, st);
    } finally {
      await tailSubscription.cancel();
      engine.dispose();
      if (tailMs > 0 && !_disposed) {
        ref.read(tailListeningProvider).add(TailListening(outgoing.id, tailMs));
      }
      if (generation == _generation) _opening = false;
      if (_tail == tail) await _stopTail();
      if (completed && generation == _generation && !_disposed) _onCompleted();
      _scheduleSync();
    }
  }
}

final playbackControllerProvider = Provider((ref) => PlaybackController(ref));

// --- 4. PLAYER PROVIDER ---

final playerProvider = Provider<Player>((ref) {
  final player = Player();

  player.setPlaylistMode(PlaylistMode.none);

  ref.onDispose(() {
    player.dispose();
  });

  return player;
});
