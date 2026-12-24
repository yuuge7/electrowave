import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

/// Absolute paths of the files in a command line. A second launch hands them
/// to a process with a different working directory, so relative ones have to be
/// resolved before they are sent.
List<String> argumentPaths(List<String> arguments) => [
  for (final argument in arguments)
    if (argument.isNotEmpty && !argument.startsWith('-'))
      if (argument.startsWith('file://'))
        ?_uriPath(argument)
      else
        p.normalize(p.absolute(argument)),
];

String? _uriPath(String uri) {
  try {
    return Uri.parse(uri).toFilePath();
  } on Object {
    return null;
  }
}

/// Guarantees only one Electrowave instance runs at a time.
///
/// The first instance listens on a local socket (unix domain socket on
/// Linux/macOS, loopback TCP on Windows). A second launch connects to it and
/// sends its file arguments, which makes the running instance show and focus
/// its window, and then exits.
class SingleInstanceService {
  /// More than one, because any other program may own the first.
  @visibleForTesting
  static List<int> windowsPorts = const [47831, 47832, 47833];
  static const _greeting = 'electrowave';
  static ServerSocket? _server;
  static List<String> _arguments = [];

  static void Function(List<String>)? _onFiles;
  static final List<String> _unclaimed = [];

  /// Files that arrive before a handler is set are kept for it: selecting
  /// several files in the explorer starts one process for each of them, while
  /// the first is still loading.
  static set onFiles(void Function(List<String>)? handler) {
    _onFiles = handler;
    if (handler == null || _unclaimed.isEmpty) return;
    final files = List.of(_unclaimed);
    _unclaimed.clear();
    handler(files);
  }

  static void _receive(List<String> files) {
    final handler = _onFiles;
    if (handler == null) {
      _unclaimed.addAll(files);
    } else {
      handler(files);
    }
  }

  static bool get _supported =>
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  static String _socketPath() {
    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
    final base = (runtimeDir != null && runtimeDir.isNotEmpty)
        ? runtimeDir
        : Directory.systemTemp.path;
    return p.join(base, 'electrowave.sock');
  }

  static InternetAddress _address() {
    if (Platform.isWindows) return InternetAddress.loopbackIPv4;
    return InternetAddress(_socketPath(), type: InternetAddressType.unix);
  }

  static List<int> get _ports => Platform.isWindows ? windowsPorts : const [0];

  /// Returns true when this process is the primary instance. Returns false
  /// when another instance is already running — it has been told to show
  /// itself and the caller should exit immediately.
  static Future<bool> ensurePrimary([List<String> arguments = const []]) async {
    _arguments = argumentPaths(arguments);
    if (!_supported) return true;

    for (final port in _ports) {
      try {
        await _bind(port);
        return true;
      } on SocketException {
        // An instance is running, another program has the port, or a crash
        // left a stale unix socket file behind.
        if (await _notifyExisting(port)) return false;

        if (!Platform.isWindows) {
          try {
            File(_socketPath()).deleteSync();
            await _bind(port);
            return true;
          } catch (e) {
            debugPrint('Single-instance rebind failed: $e');
          }
        }
      }
    }
    // Never block the launch over lock plumbing.
    return true;
  }

  static Future<void> _bind(int port) async {
    _server = await ServerSocket.bind(_address(), port);
    _server!.listen((client) {
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) async {
            try {
              final raw = jsonDecode(line);
              if (raw is! List) throw const FormatException();
              client.write('$_greeting\n');
              await client.flush();
              _receive(argumentPaths(raw.whereType<String>().toList()));
              await windowManager.show();
              await windowManager.focus();
            } catch (_) {
              /* Ignore malformed local commands. */
            }
            client.destroy();
          }, onError: (_) => client.destroy());
    });
  }

  /// Tries to tell an already-running instance to show its window.
  static Future<bool> _notifyExisting(int port) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        _address(),
        port,
        timeout: const Duration(seconds: 2),
      );
      socket.add(utf8.encode('${jsonEncode(_arguments)}\n'));
      await socket.flush();
      // Whoever answers with something else, or not at all, isn't Electrowave,
      // and exiting for it would leave the user without a window. Versions up
      // to 1.0.6 take the message and hang up without a word.
      final reply = await socket
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .firstWhere((_) => true, orElse: () => _greeting)
          .timeout(const Duration(seconds: 3));
      return reply == _greeting;
    } on TimeoutException {
      return false;
    } on SocketException {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  /// Releases the lock socket (call on quit).
  static Future<void> dispose() async {
    await _server?.close();
    _server = null;
    if (!Platform.isWindows) {
      try {
        File(_socketPath()).deleteSync();
      } catch (_) {}
    }
  }
}
