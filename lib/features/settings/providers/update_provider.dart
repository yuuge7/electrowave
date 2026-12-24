import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/local_log.dart';
import '../services/update_checker.dart';
import '../services/update_installer.dart';
import 'settings_provider.dart';

enum UpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  failed,
  downloading,

  /// The app is about to close, so that its files can be replaced.
  installing,

  /// The download did not work out. The update is still on offer.
  downloadFailed,

  /// The app was closed for an update and came back as the old version.
  installFailed,
}

@immutable
class UpdateState {
  const UpdateState(this.phase, {this.release, this.progress = 0});

  final UpdatePhase phase;

  /// The newer release, from the moment it is known to be available.
  final LatestRelease? release;

  /// How much of the download is done, from 0 to 1.
  final double progress;

  AppVersion? get version => release?.version;
  bool get busy =>
      phase == UpdatePhase.checking ||
      phase == UpdatePhase.downloading ||
      phase == UpdatePhase.installing;
}

final updateCheckerProvider = Provider<UpdateChecker>((_) => UpdateChecker());
final updateInstallerProvider = Provider<UpdateInstaller>(
  (_) => UpdateInstaller(),
);

/// Closes the app the way its window does, so everything is saved first.
final closeAppProvider = Provider<Future<void> Function()>(
  (_) =>
      () => ServicesBinding.instance.exitApplication(AppExitType.cancelable),
);

final installedVersionProvider = FutureProvider<AppVersion?>((_) async {
  final info = await PackageInfo.fromPlatform();
  return AppVersion.tryParse(info.version);
});

/// Off in debug builds and tests, which must not depend on the network.
final automaticUpdateChecksProvider = Provider<bool>((_) => kReleaseMode);

final updateControllerProvider =
    NotifierProvider<UpdateController, UpdateState>(UpdateController.new);

class UpdateController extends Notifier<UpdateState> {
  /// Leaves startup alone; the tray keeps the app running for weeks.
  static const firstCheck = Duration(seconds: 10);
  static const interval = Duration(hours: 24);

  Timer? _timer;

  @override
  UpdateState build() {
    if (ref.watch(automaticUpdateChecksProvider)) {
      _timer = Timer(firstCheck, _automatic);
    }
    ref.onDispose(() => _timer?.cancel());
    unawaited(_reportFailedInstall());
    return const UpdateState(UpdatePhase.idle);
  }

  /// Installing happens while the app is closed and shows nothing, so a failure
  /// can only be told by the next start.
  Future<void> _reportFailedInstall() async {
    try {
      final settings = ref.read(settingsControllerProvider.notifier);
      await settings.ready;
      if (!ref.mounted) return;
      final wanted = AppVersion.tryParse(
        ref.read(settingsControllerProvider).updatingTo ?? '',
      );
      if (wanted == null) return;
      await settings.updatePreferences((s) => s.copyWith(updatingTo: ''));
      final installed = await ref.read(installedVersionProvider.future);
      if (!ref.mounted || installed == null || !(wanted > installed)) return;
      state = const UpdateState(UpdatePhase.installFailed);
    } catch (e, st) {
      LocalLog.write(e, st);
    }
  }

  /// Whether [install] can do it. If not, the release page has the files.
  bool get canInstall =>
      state.release?.installer != null &&
      ref.read(updateInstallerProvider).supported;

  /// Downloads the available release, closes the app, installs without any
  /// setup window and opens the app again.
  Future<void> install() async {
    final release = state.release;
    if (release == null || state.busy || !canInstall) return;
    final installer = ref.read(updateInstallerProvider);
    final settings = ref.read(settingsControllerProvider.notifier);
    state = UpdateState(UpdatePhase.downloading, release: release);
    try {
      var shown = 0;
      final file = await installer.download(
        release,
        onProgress: (progress) {
          final percent = (progress * 100).floor();
          if (percent == shown || !ref.mounted) return;
          shown = percent;
          state = UpdateState(
            UpdatePhase.downloading,
            release: release,
            progress: progress,
          );
        },
      );
      if (!ref.mounted) {
        await installer.discard(file);
        return;
      }
      state = UpdateState(UpdatePhase.installing, release: release);
      await settings.updatePreferences(
        (s) => s.copyWith(updatingTo: '${release.version}'),
      );
      await installer.start(file);
      await ref.read(closeAppProvider)();
    } catch (e, st) {
      LocalLog.write(e, st);
      if (!ref.mounted) return;
      state = UpdateState(UpdatePhase.downloadFailed, release: release);
      await settings.updatePreferences((s) => s.copyWith(updatingTo: ''));
    }
  }

  Future<void> _automatic() async {
    _timer = Timer(interval, _automatic);
    // Before the saved settings are in, "on" is only the default.
    await ref.read(settingsControllerProvider.notifier).ready;
    if (!ref.mounted) return;
    if (!ref.read(settingsControllerProvider).checkForUpdates) return;
    await check(automatic: true);
  }

  /// An [automatic] check that fails stays silent: being offline is normal.
  Future<void> check({bool automatic = false}) async {
    if (state.busy) return;
    final before = state;
    state = const UpdateState(UpdatePhase.checking);
    try {
      final installed = await ref.read(installedVersionProvider.future);
      if (installed == null) {
        throw const FormatException('Installed version is unknown');
      }
      final latest = await ref.read(updateCheckerProvider).latest();
      if (!ref.mounted) return;
      state = latest.version > installed
          ? UpdateState(UpdatePhase.available, release: latest)
          : const UpdateState(UpdatePhase.upToDate);
    } catch (e, st) {
      LocalLog.write(e, st);
      if (!ref.mounted) return;
      state = automatic ? before : const UpdateState(UpdatePhase.failed);
    }
  }
}
