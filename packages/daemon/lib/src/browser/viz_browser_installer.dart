/// Discovery and R2/speeddial.sh installer for SpeedDial's custom `viz`
/// Chromium + `speeddial-viz-sidecar` bundle (`~/.speeddial/browser/viz-chrome`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../paths.dart';

/// Default manifest URL served from Cloudflare R2 via `speeddial.sh`.
const String kDefaultVizReleaseManifestUrl =
    'https://speeddial.sh/releases/viz-browser/linux-x64/latest.json';

/// Resolved paths for an installed patched `viz` Chromium + sidecar pair.
class VizBrowserInstallation {
  const VizBrowserInstallation({
    required this.chromePath,
    required this.sidecarPath,
    required this.installDir,
    this.version,
  });

  final String chromePath;
  final String sidecarPath;
  final String installDir;
  final String? version;
}

/// Release manifest served at `latest.json` on `speeddial.sh`.
class VizReleaseManifest {
  const VizReleaseManifest({
    required this.version,
    required this.chromiumVersion,
    required this.platform,
    required this.url,
    required this.sha256,
    this.sizeBytes,
  });

  final String version;
  final String chromiumVersion;
  final String platform;
  final String url;
  final String sha256;
  final int? sizeBytes;

  factory VizReleaseManifest.fromJson(Map<String, Object?> json) =>
      VizReleaseManifest(
        version: json['version']! as String,
        chromiumVersion: (json['chromiumVersion'] as String?) ?? '',
        platform: (json['platform'] as String?) ?? 'linux-x64',
        url: json['url']! as String,
        sha256: (json['sha256']! as String).trim().toLowerCase(),
        sizeBytes: (json['sizeBytes'] as num?)?.toInt(),
      );
}

/// Default directory where the custom `viz` Chromium + sidecar bundle lives.
String defaultVizInstallDir({String? homeOverride, String? dataDirOverride}) {
  if (dataDirOverride != null && dataDirOverride.isNotEmpty) {
    return p.join(dataDirOverride, 'viz-chrome');
  }
  final String home = homeOverride ?? homeDir() ?? Directory.current.path;
  return p.join(home, '.speeddial', 'browser', 'viz-chrome');
}

/// Returns the installed `viz` Chromium + sidecar pair if both binaries exist
/// and `SPEEDDIAL_BROWSER_DISABLE_VIZ` is not set.
VizBrowserInstallation? resolveInstalledVizBrowser({
  String? homeOverride,
  String? dataDirOverride,
  Map<String, String>? extraEnvironment,
}) {
  final Map<String, String> env = <String, String>{
    ...Platform.environment,
    ...?extraEnvironment,
  };
  final String? disable = env['SPEEDDIAL_BROWSER_DISABLE_VIZ']?.trim();
  if (disable == '1' || disable?.toLowerCase() == 'true') {
    return null;
  }

  final String installDir = defaultVizInstallDir(
    homeOverride: homeOverride,
    dataDirOverride: dataDirOverride,
  );
  final String? envChrome = env['SPEEDDIAL_VIZ_CHROME']?.trim();
  final String? envSidecar = env['SPEEDDIAL_VIZ_SIDECAR']?.trim();

  final String chromePath = (envChrome != null && envChrome.isNotEmpty)
      ? expandTilde(envChrome, home: homeOverride)
      : p.join(installDir, 'chrome');
  if (!File(chromePath).existsSync()) {
    return null;
  }

  final List<String> sidecarCandidates = <String>[
    if (envSidecar != null && envSidecar.isNotEmpty)
      expandTilde(envSidecar, home: homeOverride),
    p.join(installDir, 'speeddial-viz-sidecar'),
    p.join(p.dirname(chromePath), 'speeddial-viz-sidecar'),
  ];
  String? sidecarPath;
  for (final String candidate in sidecarCandidates) {
    if (File(candidate).existsSync()) {
      sidecarPath = candidate;
      break;
    }
  }
  if (sidecarPath == null) {
    return null;
  }

  String? version;
  final File versionFile = File(p.join(installDir, 'version.json'));
  if (versionFile.existsSync()) {
    try {
      final Object? decoded = jsonDecode(versionFile.readAsStringSync());
      if (decoded is Map && decoded['version'] is String) {
        version = decoded['version']! as String;
      }
    } on Object {
      // Ignore malformed version file.
    }
  }

  return VizBrowserInstallation(
    chromePath: chromePath,
    sidecarPath: sidecarPath,
    installDir: installDir,
    version: version,
  );
}

/// Downloads, SHA-256 verifies, and atomically installs the patched `viz`
/// Chromium + `speeddial-viz-sidecar` bundle from `speeddial.sh` R2.
Future<VizBrowserInstallation> installVizBrowser({
  Uri? manifestUri,
  String? dataDirOverride,
  String? homeOverride,
  bool force = false,
  void Function(String line)? onProgress,
}) async {
  if (!Platform.isLinux) {
    throw DaemonError(
      -32010,
      'Prebuilt SpeedDial viz-browser bundles are currently Linux x86_64 only.',
    );
  }
  final ProcessResult archRes = Process.runSync('uname', const <String>['-m']);
  final String arch = (archRes.stdout as String).trim();
  if (arch != 'x86_64' && arch != 'amd64') {
    throw DaemonError(
      -32010,
      'Unsupported architecture "$arch" (expected x86_64).',
    );
  }

  final String envUrl =
      Platform.environment['SPEEDDIAL_VIZ_RELEASE_URL']?.trim() ?? '';
  final Uri uri =
      manifestUri ??
      Uri.parse(envUrl.isNotEmpty ? envUrl : kDefaultVizReleaseManifestUrl);
  final String installDir = defaultVizInstallDir(
    homeOverride: homeOverride,
    dataDirOverride: dataDirOverride,
  );
  final String parentDir = p.dirname(installDir);
  Directory(parentDir).createSync(recursive: true);

  onProgress?.call('Fetching manifest: $uri');
  final HttpClient http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20);
  try {
    final VizReleaseManifest manifest = await _fetchManifest(http, uri);
    final VizBrowserInstallation? existing = resolveInstalledVizBrowser(
      homeOverride: homeOverride,
      dataDirOverride: dataDirOverride,
    );
    if (!force && existing != null && existing.version == manifest.version) {
      onProgress?.call(
        'Already installed: ${manifest.version} at ${existing.installDir}',
      );
      return existing;
    }

    final Uri archiveUri = uri.resolve(manifest.url);
    final File tmpArchive = File(p.join(parentDir, '.viz-browser-download.tmp'));
    final Directory stagingDir = Directory(
      p.join(parentDir, '.viz-chrome-staging'),
    );
    if (stagingDir.existsSync()) {
      stagingDir.deleteSync(recursive: true);
    }
    stagingDir.createSync(recursive: true);

    try {
      onProgress?.call('Downloading ${manifest.version} from $archiveUri...');
      final String actualSha = await _downloadAndHash(
        http,
        archiveUri,
        tmpArchive,
        expectedSize: manifest.sizeBytes,
        onProgress: onProgress,
      );
      if (manifest.sha256.isNotEmpty && actualSha != manifest.sha256) {
        throw DaemonError(
          -32010,
          'SHA-256 mismatch for $archiveUri: expected ${manifest.sha256}, '
          'got $actualSha',
        );
      }

      onProgress?.call('Extracting bundle into ${stagingDir.path}...');
      final bool isZst =
          archiveUri.path.endsWith('.zst') || archiveUri.path.endsWith('.tzst');
      final List<String> tarArgs = <String>[
        if (isZst) '--zstd',
        '-xf',
        tmpArchive.path,
        '-C',
        stagingDir.path,
      ];
      final ProcessResult extract = await Process.run('tar', tarArgs);
      if (extract.exitCode != 0) {
        throw DaemonError(
          -32010,
          'Failed to extract archive (exit ${extract.exitCode}): '
          '${(extract.stderr as String).trim()}',
        );
      }

      final File chromeFile = File(p.join(stagingDir.path, 'chrome'));
      final File sidecarFile = File(
        p.join(stagingDir.path, 'speeddial-viz-sidecar'),
      );
      if (!chromeFile.existsSync() || !sidecarFile.existsSync()) {
        throw DaemonError(
          -32010,
          'Extracted bundle missing chrome or speeddial-viz-sidecar binary.',
        );
      }
      await Process.run('chmod', <String>[
        '+x',
        chromeFile.path,
        sidecarFile.path,
      ]);
      File(p.join(stagingDir.path, 'version.json')).writeAsStringSync(
        '${jsonEncode(<String, Object?>{
          'version': manifest.version,
          'chromiumVersion': manifest.chromiumVersion,
          'platform': manifest.platform,
          'sha256': actualSha,
          'installedAt': DateTime.now().toUtc().toIso8601String(),
        })}\n',
      );

      final Directory destDir = Directory(installDir);
      final Directory backupDir = Directory('$installDir.old');
      if (backupDir.existsSync()) {
        backupDir.deleteSync(recursive: true);
      }
      if (destDir.existsSync()) {
        destDir.renameSync(backupDir.path);
      }
      stagingDir.renameSync(installDir);
      if (backupDir.existsSync()) {
        backupDir.deleteSync(recursive: true);
      }
      onProgress?.call('Installed ${manifest.version} into $installDir');
    } finally {
      if (tmpArchive.existsSync()) {
        try {
          tmpArchive.deleteSync();
        } on Object {
          // Best-effort cleanup.
        }
      }
      if (stagingDir.existsSync()) {
        try {
          stagingDir.deleteSync(recursive: true);
        } on Object {
          // Best-effort cleanup.
        }
      }
    }

    return VizBrowserInstallation(
      chromePath: p.join(installDir, 'chrome'),
      sidecarPath: p.join(installDir, 'speeddial-viz-sidecar'),
      installDir: installDir,
      version: manifest.version,
    );
  } finally {
    http.close(force: true);
  }
}

Future<VizReleaseManifest> _fetchManifest(HttpClient http, Uri uri) async {
  final HttpClientRequest req = await http.getUrl(uri);
  final HttpClientResponse res = await req.close();
  final String body = await utf8.decodeStream(res);
  if (res.statusCode != HttpStatus.ok) {
    throw DaemonError(
      -32010,
      'Failed to fetch viz-browser manifest ($uri): HTTP ${res.statusCode}',
    );
  }
  final Object? decoded = jsonDecode(body);
  if (decoded is! Map) {
    throw DaemonError(-32010, 'Invalid viz-browser manifest JSON at $uri');
  }
  return VizReleaseManifest.fromJson(Map<String, Object?>.from(decoded));
}

Future<String> _downloadAndHash(
  HttpClient http,
  Uri uri,
  File dest, {
  int? expectedSize,
  void Function(String line)? onProgress,
}) async {
  final HttpClientRequest req = await http.getUrl(uri);
  final HttpClientResponse res = await req.close();
  if (res.statusCode != HttpStatus.ok) {
    await res.drain<void>();
    throw DaemonError(
      -32010,
      'Failed to download viz-browser archive ($uri): HTTP ${res.statusCode}',
    );
  }

  final int totalBytes = res.contentLength > 0
      ? res.contentLength
      : (expectedSize ?? 0);
  final IOSink sink = dest.openWrite();
  final _DigestSink digestSink = _DigestSink();
  final ByteConversionSink hashInput = sha256.startChunkedConversion(
    digestSink,
  );

  int downloaded = 0;
  int lastReportedPct = -1;
  try {
    await for (final List<int> chunk in res) {
      sink.add(chunk);
      hashInput.add(chunk);
      downloaded += chunk.length;
      if (totalBytes > 0 && onProgress != null) {
        final int pct = ((downloaded * 100) / totalBytes).floor();
        if (pct >= lastReportedPct + 10) {
          lastReportedPct = pct;
          final String mb = (downloaded / (1024 * 1024)).toStringAsFixed(1);
          final String totalMb = (totalBytes / (1024 * 1024)).toStringAsFixed(
            1,
          );
          onProgress('  $pct% ($mb / $totalMb MB)');
        }
      }
    }
    await sink.flush();
  } finally {
    await sink.close();
    hashInput.close();
  }
  return digestSink.digest.toString().toLowerCase();
}

class _DigestSink implements Sink<Digest> {
  late Digest digest;

  @override
  void add(Digest data) {
    digest = data;
  }

  @override
  void close() {}
}
