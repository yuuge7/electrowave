import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/local_log.dart';
import '../services/update_checker.dart';
import 'settings_provider.dart';

enum UpdatePhase { idle, checking, upToDate, available, failed }

@immutable
class UpdateState {
  const UpdateState(this.phase, {this.version});

  final UpdatePhase phase;

  /// The newer version, while [phase] is [UpdatePhase.available].
  final AppVersion? version;
}

final updateCheckerProvider = Provider<UpdateChecker>((_) => UpdateChecker());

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
    return const UpdateState(UpdatePhase.idle);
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
    if (state.phase == UpdatePhase.checking) return;
    final before = state;
    state = const UpdateState(UpdatePhase.checking);
    try {
      final installed = await ref.read(installedVersionProvider.future);
      if (installed == null) {
        throw const FormatException('Installed version is unknown');
      }
      final latest = await ref.read(updateCheckerProvider).latest();
      if (!ref.mounted) return;
      state = latest > installed
          ? UpdateState(UpdatePhase.available, version: latest)
          : const UpdateState(UpdatePhase.upToDate);
    } catch (e, st) {
      LocalLog.write(e, st);
      if (!ref.mounted) return;
      state = automatic ? before : const UpdateState(UpdatePhase.failed);
    }
  }
}
