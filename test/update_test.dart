import 'dart:convert';
import 'dart:io';

import 'package:electrowave/features/settings/providers/settings_provider.dart';
import 'package:electrowave/features/settings/providers/update_provider.dart';
import 'package:electrowave/features/settings/services/settings_persistence.dart';
import 'package:electrowave/features/settings/services/update_checker.dart';
import 'package:electrowave/features/settings/services/update_installer.dart';
import 'package:electrowave/features/settings/views/update_settings.dart';
import 'package:electrowave/shared/theme/app_theme.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class MemorySettings extends SettingsPersistence {
  MemorySettings(this.saved);
  AppSettings saved;
  @override
  Future<AppSettings> load() async => saved;
  @override
  Future<void> save(AppSettings settings) async => saved = settings;
}

class FakeChecker extends UpdateChecker {
  FakeChecker(this.answer);
  AppVersion? answer;
  int calls = 0;
  @override
  Future<LatestRelease> latest() async {
    calls++;
    return LatestRelease(
      answer ?? (throw const SocketException('offline')),
      installer: (size: 3, sha256: 'a' * 64),
    );
  }
}

class FakeInstaller extends UpdateInstaller {
  FakeInstaller({this.supported = true});
  @override
  final bool supported;
  bool offline = false;
  final started = <String>[];
  @override
  Future<File> download(
    LatestRelease release, {
    void Function(double progress)? onProgress,
  }) async {
    if (offline) throw const SocketException('offline');
    onProgress?.call(0.5);
    return File('setup-${release.version}.msi');
  }

  @override
  Future<void> start(File installer) async => started.add(installer.path);
}

void main() {
  test('versions compare by number and reject anything else', () {
    AppVersion v(String text) => AppVersion.tryParse(text)!;
    expect(v('v1.0.16') > v('1.0.9'), true);
    expect(v('1.1.0') > v('1.0.99'), true);
    expect(v('v1.0.15') > v('1.0.15+15'), false);
    for (final text in ['', '1.0', 'v1.0.x', '1.0.1/../x', '1.0.1-beta']) {
      expect(AppVersion.tryParse(text), isNull, reason: text);
    }
    expect(
      releasePage(v('v1.0.16')),
      'https://github.com/yuuge7/electrowave/releases/tag/v1.0.16',
    );
  });

  group('response', () {
    late HttpServer server;
    late Future<void> Function(HttpRequest) answer;
    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) => answer(request).ignore());
    });
    tearDown(() => server.close(force: true));
    Future<LatestRelease> latest() => HttpOverrides.runWithHttpOverrides(
      () => UpdateChecker(
        endpoint: Uri.parse('http://127.0.0.1:${server.port}/latest'),
        timeout: const Duration(seconds: 1),
      ).latest(),
      RealHttp(),
    );

    test('takes the tag and sends no version or extra headers', () async {
      final headers = <String, String>{};
      answer = (request) async {
        request.headers.forEach((name, value) => headers[name] = value.join());
        request.response.write(
          jsonEncode({'tag_name': 'v1.0.16', 'html_url': 'https://evil.test'}),
        );
        await request.response.close();
      };
      expect('${(await latest()).version}', '1.0.16');
      expect(headers['user-agent'], 'Electrowave');
      expect(headers.keys, isNot(contains('cookie')));
    });

    test('errors, nonsense and silence all end as a failure', () async {
      answer = (request) async {
        request.response.statusCode = 403;
        await request.response.close();
      };
      await expectLater(latest(), throwsA(isA<HttpException>()));
      for (final body in ['', '[]', '{"tag_name":5}', '{"tag_name":"new"}']) {
        answer = (request) async {
          request.response.write(body);
          await request.response.close();
        };
        await expectLater(latest(), throwsFormatException, reason: body);
      }
      answer = (_) async {};
      await expectLater(latest(), throwsA(isA<Exception>()));
    });
  });

  test('only a verifiable Windows installer is offered for download', () {
    LatestRelease release(Object? assets) =>
        LatestRelease.parse({'tag_name': 'v1.0.18', 'assets': assets});
    final good = {
      'name': 'electrowave-setup.msi',
      'size': 5,
      'digest': 'sha256:${'0f' * 32}',
      'browser_download_url': 'https://evil.test/x.msi',
    };
    expect(release([{}, 3, good]).installer, (size: 5, sha256: '0f' * 32));
    for (final assets in [
      null,
      'x',
      <Object>[],
      [
        {...good, 'digest': null},
      ],
      [
        {...good, 'digest': 'md5:1234'},
      ],
      [
        {...good, 'size': 1 << 40},
      ],
      [
        {...good, 'name': 'other.msi'},
      ],
    ]) {
      expect(release(assets).installer, isNull, reason: '$assets');
    }
    expect(
      '${UpdateInstaller.installerAddress(const AppVersion(1, 0, 18))}',
      'https://github.com/yuuge7/electrowave/releases/download/v1.0.18/'
          'electrowave-setup.msi',
    );
  });

  test('a download is kept only if it is the published file', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var status = 200;
    server.listen((request) async {
      request.response
        ..statusCode = status
        ..add([1, 2, 3, 4]);
      await request.response.close();
    });
    final installer = UpdateInstaller(
      address: (_) => Uri.parse('http://127.0.0.1:${server.port}/'),
    );
    final hash = '${sha256.convert([1, 2, 3, 4])}';
    final seen = <double>[];
    Future<File> download(int size, String hash) =>
        HttpOverrides.runWithHttpOverrides(
          () => installer.download(
            LatestRelease(
              const AppVersion(1, 0, 18),
              installer: (size: size, sha256: hash),
            ),
            onProgress: seen.add,
          ),
          RealHttp(),
        );
    final file = await download(4, hash);
    expect(await file.readAsBytes(), [1, 2, 3, 4]);
    expect(seen.last, 1);
    await installer.discard(file);
    expect(file.parent.existsSync(), false);

    await expectLater(download(4, 'a' * 64), throwsA(isA<HttpException>()));
    await expectLater(download(3, hash), throwsA(isA<HttpException>()));
    await expectLater(download(5, hash), throwsA(isA<HttpException>()));
    status = 404;
    await expectLater(download(4, hash), throwsA(isA<HttpException>()));
  });

  test('only the installed Windows copy updates itself', () async {
    final local = await Directory.systemTemp.createTemp('ew-local-');
    addTearDown(() => local.delete(recursive: true));
    bool supported(List<String> folder) => UpdateInstaller(
      executable: [local.path, ...folder, 'electrowave.exe'].join('/'),
      environment: {'LOCALAPPDATA': local.path},
    ).supported;
    const installed = ['Programs', 'Electrowave'];
    expect(supported(installed), Platform.isWindows);
    expect(supported(['Downloads', 'electrowave']), false);
    final marker = File([local.path, ...installed, 'portable'].join('/'));
    await marker.create(recursive: true);
    expect(supported(installed), false);
  });

  ProviderContainer container(
    FakeChecker checker, {
    AppSettings settings = const AppSettings(),
    bool automatic = false,
    UpdateInstaller? installer,
    Future<void> Function()? close,
  }) => ProviderContainer(
    overrides: [
      settingsPersistenceProvider.overrideWithValue(MemorySettings(settings)),
      settingsControllerProvider.overrideWith(() => QuietSettings(settings)),
      updateInstallerProvider.overrideWithValue(
        installer ?? FakeInstaller(supported: false),
      ),
      closeAppProvider.overrideWithValue(close ?? () async {}),
      installedVersionProvider.overrideWith(
        (_) async => const AppVersion(1, 0, 15),
      ),
      updateCheckerProvider.overrideWithValue(checker),
      automaticUpdateChecksProvider.overrideWithValue(automatic),
    ],
  );

  testWidgets('settings row checks, reports and offers the release', (
    tester,
  ) async {
    final checker = FakeChecker(null);
    final scope = container(checker);
    addTearDown(scope.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.dark),
          home: const Scaffold(body: UpdateSettings()),
        ),
      ),
    );
    Future<void> check() async {
      await tester.tap(find.text('Check now'));
      await tester.pumpAndSettle();
    }

    await check();
    expect(find.textContaining('Could not check'), findsOneWidget);
    checker.answer = const AppVersion(1, 0, 15);
    await check();
    expect(find.text('You have the latest version'), findsOneWidget);
    checker.answer = const AppVersion(1, 0, 16);
    await check();
    expect(find.text('Version 1.0.16 is available'), findsOneWidget);
    expect(find.text('View release'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(scope.read(settingsControllerProvider).checkForUpdates, false);
  });

  testWidgets('an installed copy downloads, installs and closes', (
    tester,
  ) async {
    final installer = FakeInstaller()..offline = true;
    var closed = 0;
    final scope = container(
      FakeChecker(const AppVersion(1, 0, 16)),
      installer: installer,
      close: () async => closed++,
    );
    addTearDown(scope.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.dark),
          home: const Scaffold(body: UpdateSettings()),
        ),
      ),
    );
    await tester.tap(find.text('Check now'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not download'), findsOneWidget);
    expect(closed, 0);

    installer.offline = false;
    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    expect(installer.started, ['setup-1.0.16.msi']);
    expect(closed, 1);
    expect(scope.read(settingsControllerProvider).updatingTo, '1.0.16');
  });

  test('the next start tells whether an update was installed', () async {
    for (final (wanted, phase) in [
      ('1.0.16', UpdatePhase.installFailed),
      ('1.0.15', UpdatePhase.idle),
      (null, UpdatePhase.idle),
    ]) {
      final scope = container(
        FakeChecker(null),
        settings: AppSettings(updatingTo: wanted),
      );
      scope.read(updateControllerProvider);
      await pumpEventQueue();
      expect(scope.read(updateControllerProvider).phase, phase);
      expect(scope.read(settingsControllerProvider).updatingTo ?? '', isEmpty);
      scope.dispose();
    }
  });

  testWidgets(
    'automatic checks repeat daily, honour the switch, fail quietly',
    (tester) async {
      final checker = FakeChecker(null);
      final scope = container(checker, automatic: true);
      scope.listen(updateControllerProvider, (_, _) {});
      await tester.pump(const Duration(seconds: 9));
      expect(checker.calls, 0);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(checker.calls, 1);
      expect(scope.read(updateControllerProvider).phase, UpdatePhase.idle);

      checker.answer = const AppVersion(1, 0, 16);
      await tester.pump(const Duration(hours: 24));
      await tester.pump();
      expect('${scope.read(updateControllerProvider).version}', '1.0.16');

      await scope
          .read(settingsControllerProvider.notifier)
          .updatePreferences((s) => s.copyWith(checkForUpdates: false));
      await tester.pump(const Duration(hours: 24));
      await tester.pump();
      expect(checker.calls, 2);
      scope.dispose();
    },
  );

  test('the choice survives a restart and defaults to on', () {
    const off = AppSettings(
      checkForUpdates: false,
      announcedUpdate: '1.0.16',
      updatingTo: '1.0.17',
    );
    final restored = AppSettings.fromJson(off.toJson());
    expect(restored.checkForUpdates, false);
    expect(restored.announcedUpdate, '1.0.16');
    expect(restored.updatingTo, '1.0.17');
    expect(AppSettings.fromJson({}).checkForUpdates, true);
  });
}

/// The widget test binding answers every request with a 400.
class RealHttp extends HttpOverrides {}

/// Settings without the audio player behind them.
class QuietSettings extends SettingsController {
  QuietSettings(this.initial);
  final AppSettings initial;
  @override
  AppSettings build() => initial;
  @override
  Future<void> updatePreferences(
    AppSettings Function(AppSettings current) change, {
    bool audio = false,
  }) async => state = change(state);
}
