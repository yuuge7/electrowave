import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/local_log.dart';
import '../../player/providers/player_provider.dart';
import '../../player/services/audio_engine.dart';
import '../services/settings_persistence.dart';

/// The version baked into the build, so About can never drift from the
/// released binary the way a hardcoded string does. Falls back to the build
/// number only when it adds information.
final appVersionProvider = FutureProvider<String>((ref) async {
  final info = await PackageInfo.fromPlatform();
  if (info.version.isEmpty) return 'unknown';
  return info.buildNumber.isEmpty
      ? info.version
      : '${info.version} (build ${info.buildNumber})';
});

final settingsPersistenceProvider = Provider<SettingsPersistence>(
  (ref) => SettingsPersistence(),
);

final settingsControllerProvider =
    NotifierProvider<SettingsController, AppSettings>(SettingsController.new);

/// Loads persisted settings on first build and pushes the audio-affecting ones
/// (speed, EQ, ReplayGain, auto-stop) into the player whenever they change.
class SettingsController extends Notifier<AppSettings> {
  SettingsPersistence get _persistence => ref.read(settingsPersistenceProvider);

  @override
  AppSettings build() {
    _restored = false;
    _restoring = Future.microtask(_restore);
    return const AppSettings();
  }

  Future<void>? _restoring;
  Future<void> _audioPending = Future.value();

  /// Completes once the saved settings are in [state]. Anything that saves
  /// settings has to wait for this: a save based on the defaults that are in
  /// place until then would wipe the user's file.
  Future<void> get ready => _restoring ?? Future.value();

  Future<void> _restore() async {
    final saved = await _persistence.load();
    if (!ref.mounted) return;
    _restored = true;
    state = saved;
    unawaited(_applyToPlayer(saved));
  }

  Future<void> _applyToPlayer(AppSettings settings) {
    // One rejected property must not poison every later settings change.
    _audioPending = _audioPending
        .then((_) => _applyAudio(settings))
        .catchError((Object e, StackTrace st) => LocalLog.write(e, st));
    return _audioPending;
  }

  Future<void> _applyAudio(AppSettings settings) async {
    if (!ref.mounted) return;
    final engine = ref.read(audioEngineProvider);
    await engine.setRate(settings.playbackRate);
    await engine.applyAudioSettings(settings);
    engine.setInactivityTimeout(settings.inactivityStopTimeout);
  }

  Future<void> _update(
    AppSettings Function(AppSettings current) change, {
    bool audio = false,
  }) async {
    if (!_restored) {
      await ready;
      if (!ref.mounted) return;
    }
    final next = change(state);
    state = next;
    unawaited(_persistence.save(next));
    if (audio) await _applyToPlayer(next);
  }

  bool _restored = false;

  /// [change] receives the settings as they are when it runs, never a snapshot
  /// a widget captured before a file dialog or a restore.
  Future<void> updatePreferences(
    AppSettings Function(AppSettings current) change, {
    bool audio = false,
  }) => _update(change, audio: audio);

  Future<void> setPreamp(double gain) =>
      _update((s) => s.copyWith(eqPreampDb: gain.clamp(-24, 0)), audio: true);
  Future<void> setCrossfade(double seconds) =>
      _update((s) => s.copyWith(crossfadeSeconds: seconds.clamp(0, 12)));
  Future<void> setAudioDevice(String name) =>
      _update((s) => s.copyWith(audioDevice: name), audio: true);
  Future<void> setExclusive(bool enabled) async {
    await _update(
      (s) => enabled
          ? s.copyWith(
              exclusiveMode: true,
              playbackRate: 1,
              eqEnabled: false,
              replayGain: ReplayGainMode.off,
              crossfadeSeconds: 0,
            )
          : s.copyWith(exclusiveMode: false),
      audio: true,
    );
    if (enabled && ref.mounted) {
      await ref.read(playerVolumeProvider.notifier).set(100);
    }
  }

  Future<void> setTextScale(double scale) =>
      _update((s) => s.copyWith(textScale: scale.clamp(0.85, 1.6)));
  Future<void> saveEqPreset(String name) => _update(
    (s) => s.copyWith(
      eqUserPresets: {...s.eqUserPresets, name: List<double>.from(s.eqGainsDb)},
    ),
  );
  Future<void> importEqPresets(Map<String, List<double>> presets) => _update(
    (s) => s.copyWith(eqUserPresets: {...s.eqUserPresets, ...presets}),
  );

  Future<void> setThemeMode(AppThemeMode mode) =>
      _update((s) => s.copyWith(themeMode: mode));

  Future<void> setPlaybackRate(double rate) => _update(
    (s) => s.copyWith(playbackRate: rate.clamp(0.5, 2.0)),
    audio: true,
  );

  Future<void> setEqEnabled(bool enabled) =>
      _update((s) => s.copyWith(eqEnabled: enabled), audio: true);

  Future<void> setEqBand(int index, double gainDb) {
    if (index < 0 || index >= kEqBandFrequencies.length) {
      return Future.value();
    }
    return _update((s) {
      final gains = List<double>.from(s.eqGainsDb);
      while (gains.length < kEqBandFrequencies.length) {
        gains.add(0);
      }
      gains[index] = gainDb.clamp(-kEqMaxGainDb, kEqMaxGainDb);
      return s.copyWith(eqGainsDb: gains);
    }, audio: true);
  }

  /// Applies one of [kEqPresets]. Unknown names are ignored.
  Future<void> applyEqPreset(String name) {
    final preset = state.eqUserPresets[name] ?? kEqPresets[name];
    if (preset == null) return Future.value();
    return _update(
      (s) => s.copyWith(eqGainsDb: List<double>.from(preset), eqEnabled: true),
      audio: true,
    );
  }

  Future<void> resetEq() => _update(
    (s) => s.copyWith(
      eqGainsDb: List<double>.filled(kEqBandFrequencies.length, 0),
    ),
    audio: true,
  );

  Future<void> setReplayGain(ReplayGainMode mode) =>
      _update((s) => s.copyWith(replayGain: mode), audio: true);

  /// 0 disables the no-interaction auto-stop.
  Future<void> setInactivityStopMinutes(int minutes) => _update(
    (s) => s.copyWith(inactivityStopMinutes: minutes < 0 ? 0 : minutes),
    audio: true,
  );
}
