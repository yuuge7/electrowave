import 'dart:convert';
import 'dart:io';

import 'package:electrowave/features/settings/providers/settings_provider.dart';
import 'package:electrowave/features/settings/providers/update_provider.dart';
import 'package:electrowave/features/settings/services/settings_persistence.dart';
import 'package:electrowave/features/settings/services/update_checker.dart';
import 'package:electrowave/features/settings/views/update_settings.dart';
import 'package:electrowave/shared/theme/app_theme.dart';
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
  Future<AppVersion> latest() async {
    calls++;
    return answer ?? (throw const SocketException('offline'));
  }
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
    Future<AppVersion> latest() => HttpOverrides.runWithHttpOverrides(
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
      expect('${await latest()}', '1.0.16');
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

  ProviderContainer container(
    FakeChecker checker, {
    AppSettings settings = const AppSettings(),
    bool automatic = false,
  }) => ProviderContainer(
    overrides: [
      settingsPersistenceProvider.overrideWithValue(MemorySettings(settings)),
      settingsControllerProvider.overrideWith(QuietSettings.new),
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
    const off = AppSettings(checkForUpdates: false, announcedUpdate: '1.0.16');
    final restored = AppSettings.fromJson(off.toJson());
    expect(restored.checkForUpdates, false);
    expect(restored.announcedUpdate, '1.0.16');
    expect(AppSettings.fromJson({}).checkForUpdates, true);
  });
}

/// The widget test binding answers every request with a 400.
class RealHttp extends HttpOverrides {}

/// Settings without the audio player behind them.
class QuietSettings extends SettingsController {
  @override
  AppSettings build() => const AppSettings();
  @override
  Future<void> updatePreferences(
    AppSettings Function(AppSettings current) change, {
    bool audio = false,
  }) async => state = change(state);
}
