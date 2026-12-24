import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_log.dart';
import '../../../shared/theme/app_theme.dart';
import '../providers/settings_provider.dart';
import '../providers/update_provider.dart';
import '../services/update_checker.dart';
import 'desktop_settings.dart' show openExternally;

Future<void> openReleasePage(BuildContext context, AppVersion version) async {
  final messenger = ScaffoldMessenger.of(context);
  final page = releasePage(version);
  try {
    await openExternally(page);
  } catch (e, st) {
    LocalLog.write(e, st);
    messenger.showSnackBar(
      SnackBar(content: Text('Could not open a browser. Visit $page')),
    );
  }
}

const updateNotInstalled =
    'The update was not installed. You still have the version from before.';

/// The update rows of Settings → About.
class UpdateSettings extends ConsumerWidget {
  const UpdateSettings({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.colors;
    final update = ref.watch(updateControllerProvider);
    final version = update.version;
    final controller = ref.read(updateControllerProvider.notifier);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(8),
    );
    return Column(
      children: [
        ListTile(
          shape: shape,
          tileColor: colors.surface,
          leading: Icon(
            version == null ? Icons.update : Icons.new_releases_outlined,
            color: version == null ? colors.textPrimary : colors.accent,
          ),
          title: Text('Updates', style: TextStyle(color: colors.textPrimary)),
          subtitle: Text(switch (update.phase) {
            UpdatePhase.idle => 'Not checked yet',
            UpdatePhase.checking => 'Checking…',
            UpdatePhase.upToDate => 'You have the latest version',
            UpdatePhase.available => 'Version $version is available',
            UpdatePhase.failed =>
              'Could not check. Try again when you are online.',
            UpdatePhase.downloading =>
              'Downloading version $version, '
                  '${(update.progress * 100).floor()}%',
            UpdatePhase.installing =>
              'Installing version $version. Electrowave reopens by itself.',
            UpdatePhase.downloadFailed =>
              'Could not download version $version. Try again.',
            UpdatePhase.installFailed => updateNotInstalled,
          }, style: TextStyle(color: colors.textFaint)),
          trailing: version == null
              ? TextButton(
                  onPressed: update.busy ? null : controller.check,
                  child: const Text('Check now'),
                )
              : controller.canInstall
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => openReleasePage(context, version),
                      child: const Text('View release'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: update.busy ? null : controller.install,
                      child: const Text('Update'),
                    ),
                  ],
                )
              : FilledButton(
                  onPressed: () => openReleasePage(context, version),
                  child: const Text('View release'),
                ),
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          shape: shape,
          tileColor: colors.surface,
          title: Text(
            'Check for updates automatically',
            style: TextStyle(color: colors.textPrimary),
          ),
          subtitle: Text(
            'Asks GitHub for the latest version at startup and once a day. '
            'Nothing about you or your library is sent.',
            style: TextStyle(color: colors.textFaint),
          ),
          value: ref.watch(
            settingsControllerProvider.select((s) => s.checkForUpdates),
          ),
          onChanged: (value) => ref
              .read(settingsControllerProvider.notifier)
              .updatePreferences((s) => s.copyWith(checkForUpdates: value)),
        ),
      ],
    );
  }
}
