import 'dart:convert';
import 'dart:io';

/// Three-part version number, from "1.0.16", "v1.0.16" or "1.0.16+16".
class AppVersion implements Comparable<AppVersion> {
  const AppVersion(this.major, this.minor, this.patch);

  final int major, minor, patch;

  static AppVersion? tryParse(String text) {
    final match = RegExp(
      r'^v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})(?:\+\S*)?$',
    ).firstMatch(text.trim());
    if (match == null) return null;
    return AppVersion(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  @override
  int compareTo(AppVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  bool operator >(AppVersion other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is AppVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch);

  @override
  String toString() => '$major.$minor.$patch';
}

/// Built from a parsed version, never taken from the response: whatever the
/// server answers, the browser only ever opens this project's release page.
String releasePage(AppVersion version) =>
    'https://github.com/yuuge7/electrowave/releases/tag/v$version';

/// The newest published release. [installer] is null when the release has no
/// Windows installer, or none whose content could be verified.
class LatestRelease {
  const LatestRelease(this.version, {this.installer});

  final AppVersion version;
  final ({int size, String sha256})? installer;

  static const _largestInstaller = 300 * 1024 * 1024;

  static LatestRelease parse(Object? json) {
    final tag = json is Map ? json['tag_name'] : null;
    final version = tag is String ? AppVersion.tryParse(tag) : null;
    if (version == null) {
      throw const FormatException('Release has no usable version');
    }
    final assets = (json as Map)['assets'];
    for (final asset in assets is List ? assets : const []) {
      if (asset case {
        'name': 'electrowave-setup.msi',
        'size': final int size,
        'digest': final String digest,
      } when size > 0 && size <= _largestInstaller) {
        final hash = RegExp(r'^sha256:([0-9a-f]{64})$').firstMatch(digest);
        if (hash == null) continue;
        return LatestRelease(
          version,
          installer: (size: size, sha256: hash[1]!),
        );
      }
    }
    return LatestRelease(version);
  }
}

/// Asks which release is the newest. The request says nothing about the user,
/// the library or the installed version, and downloads nothing.
class UpdateChecker {
  UpdateChecker({Uri? endpoint, this.timeout = const Duration(seconds: 15)})
    : endpoint =
          endpoint ??
          Uri.https(
            'api.github.com',
            '/repos/yuuge7/electrowave/releases/latest',
          );

  final Uri endpoint;
  final Duration timeout;

  /// Drafts and prereleases are left out by the endpoint itself.
  Future<LatestRelease> latest() async {
    final client = HttpClient()..userAgent = 'Electrowave';
    try {
      return await _latest(client).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<LatestRelease> _latest(HttpClient client) async {
    final request = await client.getUrl(endpoint);
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Update check failed with status ${response.statusCode}',
      );
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
      if (bytes.length > 1024 * 1024) {
        throw const HttpException('Update response is too large');
      }
    }
    return LatestRelease.parse(jsonDecode(utf8.decode(bytes)));
  }
}
