import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'update_checker.dart';

/// Updates a copy that the Windows installer put in place, without showing any
/// setup window. Running the installer by hand still shows its screens.
class UpdateInstaller {
  UpdateInstaller({
    String? executable,
    Map<String, String>? environment,
    Uri Function(AppVersion version)? address,
    this.idleTimeout = const Duration(seconds: 30),
  }) : executable = executable ?? Platform.resolvedExecutable,
       environment = environment ?? Platform.environment,
       address = address ?? installerAddress;

  final String executable;
  final Map<String, String> environment;
  final Uri Function(AppVersion version) address;
  final Duration idleTimeout;

  /// Built from the parsed version, like [releasePage]: the response of the
  /// update check cannot point the download at another place.
  static Uri installerAddress(AppVersion version) => Uri.https(
    'github.com',
    '/yuuge7/electrowave/releases/download/v$version/electrowave-setup.msi',
  );

  /// Copies from the ZIP, portable ones and Linux packages are not the
  /// installer's to replace.
  bool get supported {
    final local = environment['LOCALAPPDATA'];
    if (!Platform.isWindows || local == null) return false;
    final folder = p.dirname(executable);
    return p.equals(folder, p.join(local, 'Programs', 'Electrowave')) &&
        !File(p.join(folder, 'portable')).existsSync();
  }

  /// Downloads the installer and returns it only if it is, byte for byte, the
  /// file that [release] describes.
  Future<File> download(
    LatestRelease release, {
    void Function(double progress)? onProgress,
  }) async {
    final expected = release.installer!;
    final folder = await Directory.systemTemp.createTemp('electrowave-update-');
    final file = File(p.join(folder.path, 'electrowave-setup.msi'));
    final client = HttpClient()
      ..userAgent = 'Electrowave'
      ..connectionTimeout = idleTimeout;
    try {
      final request = await client.getUrl(address(release.version));
      final response = await request.close().timeout(idleTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('Download failed: status ${response.statusCode}');
      }
      final output = await file.open(mode: FileMode.write);
      var received = 0;
      try {
        await for (final chunk in response.timeout(idleTimeout)) {
          received += chunk.length;
          if (received > expected.size) {
            throw const HttpException('Download is larger than published');
          }
          await output.writeFrom(chunk);
          onProgress?.call(received / expected.size);
        }
      } finally {
        await output.close();
      }
      final digest = await sha256.bind(file.openRead()).first;
      if (received != expected.size || '$digest' != expected.sha256) {
        throw const HttpException('Download does not match the release');
      }
      return file;
    } catch (_) {
      await discard(file);
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> discard(File installer) async {
    try {
      if (await installer.exists()) await installer.delete();
      await installer.parent.delete();
    } on FileSystemException {
      // A leftover in the temporary folder is harmless.
    }
  }

  /// Starts a hidden helper that waits for this process to end, installs and
  /// opens the app again. The app opens after a failure too: the installer
  /// leaves the old version in place then.
  ///
  /// The caller has to close the app next. If it stays open, nothing happens.
  Future<void> start(File installer) async {
    final system = p.join(
      environment['SystemRoot'] ?? r'C:\Windows',
      'System32',
    );
    await Process.start(
      p.join(system, 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
      ['-NoProfile', '-NonInteractive', '-Command', _helper],
      // Paths travel as variables, so none can be read as part of the script.
      environment: {
        'ELECTROWAVE_UPDATE_PROCESS': '$pid',
        'ELECTROWAVE_UPDATE_MSIEXEC': p.join(system, 'msiexec.exe'),
        'ELECTROWAVE_UPDATE_FILE': installer.path,
        'ELECTROWAVE_UPDATE_APP': executable,
      },
      // The app's own folder must not be in use while it is replaced.
      workingDirectory: system,
      // Not detached: PowerShell ends at once without a console. This mode
      // gives it a hidden one, and it keeps running after the app has closed.
    );
  }

  static const _helper = r'''
$file = $env:ELECTROWAVE_UPDATE_FILE
$app = Get-Process -Id $env:ELECTROWAVE_UPDATE_PROCESS -ErrorAction SilentlyContinue
if ($app -and -not $app.WaitForExit(60000)) { exit }
Start-Process $env:ELECTROWAVE_UPDATE_MSIEXEC -ArgumentList ('/i "' + $file + '" /qn /norestart') -Wait
Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Split-Path -LiteralPath $file) -ErrorAction SilentlyContinue
Start-Process $env:ELECTROWAVE_UPDATE_APP
''';
}
