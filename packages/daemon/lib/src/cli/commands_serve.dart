/// `serve` and `token` commands: run the daemon and inspect its auth token.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/buddy/buddy_engine.dart';
import 'package:speeddial_daemon/src/client.dart';
import 'package:speeddial_daemon/src/daemon_config.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/git/git_service.dart';
import 'package:speeddial_daemon/src/git/pr_service.dart';
import 'package:speeddial_daemon/src/notifications/ntfy_notifier.dart';
import 'package:speeddial_daemon/src/notifications/push_notifier.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/relay_connector.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'auto_update.dart';
import 'cli_runner.dart';
import 'qr_terminal.dart';

/// `speeddial serve` — runs the daemon until SIGINT/SIGTERM.
class ServeCommand extends Command<int> {
  ServeCommand() {
    argParser
      ..addOption(
        'port',
        defaultsTo: '7331',
        help: 'Port to listen on (default: 7331; 0 picks a free port).',
      )
      ..addOption(
        'host',
        defaultsTo: '127.0.0.1',
        help: 'Interface to bind (default: 127.0.0.1).',
      )
      ..addOption(
        'token',
        help:
            'Auth token; overrides \$SPEEDIAL_TOKEN. A crypto-random token '
            'is generated and printed when binding non-loopback without one.',
      )
      ..addOption(
        'db',
        help:
            'SQLite database path (default: ~/.speeddial/speeddial.db, '
            'overridable with \$SPEEDIAL_DB).',
      )
      ..addOption(
        'auto-archive-hours',
        help:
            'Archive unpinned inactive sessions after this many whole hours '
            '(default: config.json autoArchiveHours, or 72; 0 disables).',
      )
      ..addOption(
        'auto-archive-keep',
        help:
            'Keep at least this many unpinned sessions unarchived per project '
            '(default: config.json autoArchiveKeep, or 5; 0 removes the minimum).',
      )
      ..addOption(
        'auto-sleep-minutes',
        help:
            'Put idle resumable session agents to sleep after this many whole '
            'minutes (default: saved setting, config.json autoSleepMinutes, or '
            '30; 0 disables).',
      )
      ..addOption(
        'ntfy-topic',
        help:
            'Send session titles and final replies to this ntfy.sh topic '
            'when agent turns finish. Omit to disable notifications.',
      )
      ..addOption(
        'ntfy-app-url',
        help:
            'Hosted SpeedDial web app URL for notification links '
            '(requires --ntfy-topic). Defaults to opening the mobile app.',
      )
      ..addOption(
        'push-relay-url',
        help:
            'Override the mobile push notification relay URL '
            '(default: config.json pushRelayUrl, or https://speeddial.sh/api/push/send).',
      )
      ..addFlag(
        'relay',
        defaultsTo: false,
        negatable: false,
        help:
            'Opt into the anonymous Noise-encrypted relay (shows a QR code '
            'and copyable relay ID to connect the app without direct WS).',
      )
      ..addOption(
        'relay-url',
        help:
            'Override the anonymous relay WebSocket URL '
            '(default: config.json relayUrl, or $kDefaultRelayUrl).',
      )
      ..addFlag(
        'relay-rotate',
        defaultsTo: false,
        negatable: false,
        help:
            'Generate a new Noise static keypair for the anonymous relay on '
            'startup (invalidates previous QR codes and relay IDs).',
      );
  }

  @override
  final String name = 'serve';

  @override
  final String description = 'Run the SpeedDial daemon.';

  @override
  bool get takesArguments => false;

  @override
  Future<int> run() {
    final Completer<int> result = Completer<int>();
    runZonedGuarded(
      () {
        _runGuarded().then(
          (int code) {
            if (!result.isCompleted) result.complete(code);
          },
          onError: (Object error, StackTrace stack) {
            if (!result.isCompleted) {
              result.completeError(error, stack);
            } else {
              stderr.writeln(
                'speeddial: uncaught error (daemon kept alive): $error\n$stack',
              );
            }
          },
        );
      },
      (Object error, StackTrace stack) {
        stderr.writeln(
          'speeddial: uncaught background error (daemon kept alive): '
          '$error\n$stack',
        );
      },
    );
    return result.future;
  }

  Future<int> _runGuarded() async {
    final host = argResults!['host'] as String;
    final portRaw = argResults!['port'] as String;
    final port = int.tryParse(portRaw);
    if (port == null) {
      throw UsageException('Invalid --port value: "$portRaw".', '');
    }
    final Map<String, int> configOverrides = <String, int>{};
    for (final (String flag, String key) in <(String, String)>[
      ('auto-archive-hours', 'autoArchiveHours'),
      ('auto-archive-keep', 'autoArchiveKeep'),
      ('auto-sleep-minutes', 'autoSleepMinutes'),
    ]) {
      final String? raw = argResults![flag] as String?;
      if (raw == null) continue;
      final int? value = int.tryParse(raw);
      try {
        DaemonConfig.fromJson(<String, Object?>{key: value});
      } on FormatException catch (error) {
        throw UsageException('Invalid --$flag: ${error.message}', usage);
      }
      configOverrides[key] = value!;
    }
    final String? pushRelayUrlRaw = argResults!['push-relay-url'] as String?;
    if (pushRelayUrlRaw != null) {
      try {
        DaemonConfig.parsePushRelayUrl(pushRelayUrlRaw);
      } on FormatException catch (error) {
        throw UsageException('Invalid --push-relay-url: ${error.message}', usage);
      }
    }
    final bool relayFlag = argResults!['relay'] as bool;
    final bool relayRotate = argResults!['relay-rotate'] as bool;
    final String? relayUrlRaw = argResults!['relay-url'] as String?;
    if (relayUrlRaw != null) {
      try {
        DaemonConfig.parseRelayUrl(relayUrlRaw);
      } on FormatException catch (error) {
        throw UsageException('Invalid --relay-url: ${error.message}', usage);
      }
    }
    final DaemonConfig config;
    try {
      config = DaemonConfig.load(
        autoArchiveHours: configOverrides['autoArchiveHours'],
        autoArchiveKeep: configOverrides['autoArchiveKeep'],
        autoSleepMinutes: configOverrides['autoSleepMinutes'],
        pushRelayUrl: pushRelayUrlRaw,
        relayEnabled: relayFlag ? true : null,
        relayUrl: relayUrlRaw,
      );
    } on FormatException catch (error) {
      throw UsageException('Invalid config.json: ${error.message}', usage);
    }
    final bool useRelay = config.relayEnabled || relayUrlRaw != null;
    final String? ntfyTopic = argResults!['ntfy-topic'] as String?;
    final String? appUrlRaw = argResults!['ntfy-app-url'] as String?;
    if (ntfyTopic != null && !NtfyNotifier.isValidTopic(ntfyTopic)) {
      throw UsageException(
        '--ntfy-topic must contain 1–64 letters, numbers, underscores or dashes.',
        usage,
      );
    }
    final Uri? appUrl = appUrlRaw == null ? null : Uri.tryParse(appUrlRaw);
    if (appUrlRaw != null &&
        (ntfyTopic == null ||
            appUrl == null ||
            (appUrl.scheme != 'https' && appUrl.scheme != 'http') ||
            appUrl.host.isEmpty ||
            appUrl.userInfo.isNotEmpty)) {
      throw UsageException(
        '--ntfy-app-url requires --ntfy-topic and an absolute HTTP(S) URL '
        'without credentials.',
        usage,
      );
    }
    final NtfyNotifier? notifier = ntfyTopic == null
        ? null
        : NtfyNotifier(topic: ntfyTopic, appUrl: appUrl);
    final dbPath =
        argResults!['db'] as String? ??
        Platform.environment['SPEEDIAL_DB'] ??
        p.join(speeddialHomeDir(), 'speeddial.db');
    Directory(p.dirname(dbPath)).createSync(recursive: true);

    final cwd = Directory.current.path;
    late final SessionEngine engine;
    late final BuddyEngine buddies;
    late Future<void> Function() restart;
    final updater = DaemonAutoUpdate(
      git: (args) => runUpdateGit(cwd, args),
      isIdle: () => !engine.hasActiveSessions && !buddies.isBusy,
      restart: () => restart(),
      log: stderr.writeln,
      isSpeedDial: isSpeedDialRepository,
    );
    if (Platform.environment[daemonWorkerEnvironment] == '1') {
      await updater.initialize();
    }
    final store = DaemonStore.forDaemon(dbPath);
    final pushNotifier = PushNotifier(
      store: store,
      relayUrl: config.resolvedPushRelayUrl,
    );
    final providers = ProviderRegistry(
      environmentProvider: store.daemonEnvironment,
    );
    final git = GitService();
    final int effectiveAutoSleepMinutes =
        configOverrides['autoSleepMinutes'] ??
        store.getAutoSleepMinutes() ??
        config.autoSleepMinutes;
    engine = SessionEngine(
      store: store,
      providers: providers,
      git: git,
      onTurnComplete: (session, finalText) async {
        await Future.wait<void>(<Future<void>>[
          if (notifier != null)
            notifier.publish(session, finalText).catchError((Object err) {
              stderr.writeln('Turn ntfy notification failed: $err');
            }),
          pushNotifier.publishTurnComplete(session, finalText),
        ]);
      },
      onPermissionRequest: pushNotifier.publishPermissionRequest,
      onTurnError: pushNotifier.publishTurnError,
      autoArchiveAfter: config.autoArchiveAfter,
      autoArchiveKeep: config.autoArchiveKeep,
      autoSleepAfter: Duration(minutes: effectiveAutoSleepMinutes),
    );
    buddies = BuddyEngine(
      store: store,
      providers: providers,
      onProactiveReply: notifier == null
          ? null
          : (buddy, text) {
              unawaited(
                notifier.publishBuddy(buddy, text).catchError((Object err) {
                  stderr.writeln('Buddy ntfy notification failed: $err');
                }),
              );
            },
      onReply: (buddy, text) {
        unawaited(pushNotifier.publishBuddyReply(buddy, text));
      },
      onTurnError: (buddy, message) {
        unawaited(pushNotifier.publishBuddyError(buddy, message));
      },
    );
    final pr = PrService();

    final nonLoopback = !_isLoopbackHost(host);
    final token =
        argResults!['token'] as String? ??
        Platform.environment['SPEEDIAL_TOKEN'];
    final String? authToken;
    final bool generated;
    if (token == null && nonLoopback) {
      authToken = _generateToken();
      generated = true;
    } else {
      authToken = token;
      generated = false;
    }
    if (generated) {
      stdout.writeln('Auth token: $authToken');
    }

    final SpeedDialServer server;
    try {
      await engine.restore();
      await buddies.restore();
      server = await SpeedDialServer.bind(
        host: host,
        port: port,
        engine: engine,
        store: store,
        providers: providers,
        buddies: buddies,
        authToken: authToken,
        git: git,
        pr: pr,
        pushNotifier: pushNotifier,
        browserHeadless: config.browserHeadless,
        browserExecutable: config.browserExecutable,
      );
    } on Object {
      // Do not leak the engine/store when binding fails.
      await buddies.dispose();
      await engine.dispose();
      await pushNotifier.drain();
      store.dispose();
      rethrow;
    }

    RelayConnector? relayConnector;
    RelayAddress? relayAddress;
    Uri? relayPairingUri;
    if (useRelay) {
      final NoiseKeyPair relayKeyPair = store.getOrCreateRelayKeyPair(
        rotate: relayRotate,
      );
      relayConnector = RelayConnector(
        server: server,
        keyPair: relayKeyPair,
        relayUrl: config.resolvedRelayUrl,
        onLog: stderr.writeln,
      )..start();
      relayAddress = relayConnector.address;
      relayPairingUri = relayAddress.toPairingUri(
        name: Platform.localHostname,
        token: authToken,
      );
    }

    await _writeDiscoveryFile(
      host: host,
      port: server.port,
      token: authToken,
      pid: _currentPid(),
      relayId: relayAddress?.copyableId,
      relayUri: relayPairingUri?.toString(),
      relayUrl: relayAddress?.relayUrl.toString(),
    );
    stdout.writeln(
      'speeddial daemon listening on ws://$host:${server.port}$kWsPath',
    );
    if (relayAddress != null && relayPairingUri != null) {
      _printRelayPairingBanner(
        stdout,
        address: relayAddress,
        pairingUri: relayPairingUri,
        hasToken: authToken != null && authToken.isNotEmpty,
        ansi: stdout.supportsAnsiEscapes,
      );
    }

    final done = Completer<void>();
    var stopping = false;
    var restarting = false;
    Future<void> shutdown() async {
      if (stopping) return;
      stopping = true;
      updater.stop();
      await relayConnector?.close();
      await server.close();
      await buddies.dispose();
      await engine.dispose();
      await pushNotifier.drain();
      store.dispose();
      _deleteDiscoveryFile();
      stdout.writeln('speeddial daemon stopped');
      done.complete();
    }

    restart = () async {
      if (stopping || buddies.isBusy || !engine.prepareForRestart()) return;
      restarting = true;
      await shutdown();
    };
    var wasActive = engine.hasActiveSessions || buddies.isBusy;
    void sessionActivityChanged() {
      if (engine.hasActiveSessions || buddies.isBusy) wasActive = true;
      // Wait until the engine clears its turn future after terminal events.
      Timer.run(() {
        final active = engine.hasActiveSessions || buddies.isBusy;
        if (wasActive && !active) unawaited(updater.check());
        wasActive = active;
      });
    }
    buddies.onIdleChanged = sessionActivityChanged;

    final changes = engine.sessionChanges.listen(
      (_) => sessionActivityChanged(),
    );
    final removals = engine.sessionRemovals.listen(
      (_) => sessionActivityChanged(),
    );
    final timer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => unawaited(updater.check()),
    );
    unawaited(updater.check());
    final subscriptions = <StreamSubscription<ProcessSignal>>[
      for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm])
        signal.watch().listen((_) => shutdown()),
    ];
    await done.future;
    timer.cancel();
    await changes.cancel();
    await removals.cancel();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    return restarting ? daemonRestartExitCode : Exit.ok;
  }
}

/// `speeddial token` — prints the auth token of the running daemon (read from
/// the discovery file; does not connect).
class TokenCommand extends Command<int> {
  @override
  final String name = 'token';

  @override
  final String description = 'Print the auth token of the running daemon.';

  @override
  bool get takesArguments => false;

  @override
  Future<int> run() async {
    final discovery = readDiscoveryFile();
    if (discovery == null) {
      stderr.writeln(
        'speeddial: no discovery file at '
        '${p.join(speeddialHomeDir(), 'daemon.json')} — is the daemon running?',
      );
      return Exit.unreachable;
    }
    final token = discovery['token'];
    if (token is! String || token.isEmpty) {
      stderr.writeln(
        'speeddial: the running daemon has no auth token '
        '(loopback-only daemon).',
      );
      return Exit.unreachable;
    }
    stdout.writeln(token);
    return Exit.ok;
  }
}

/// `speeddial relay` — prints the running daemon's anonymous relay QR code and
/// copyable ID (read from `~/.speeddial/daemon.json`; does not connect).
class RelayCommand extends Command<int> {
  @override
  final String name = 'relay';

  @override
  final String description =
      'Print the anonymous relay QR code and copyable ID of the running daemon.';

  @override
  bool get takesArguments => false;

  @override
  Future<int> run() async {
    final discovery = readDiscoveryFile();
    if (discovery == null) {
      stderr.writeln(
        'speeddial: no discovery file at '
        '${p.join(speeddialHomeDir(), 'daemon.json')} — is the daemon running?',
      );
      return Exit.unreachable;
    }
    final Object? relayId = discovery['relayId'];
    final Object? relayUriRaw = discovery['relayUri'];
    if (relayId is! String ||
        relayId.isEmpty ||
        relayUriRaw is! String ||
        relayUriRaw.isEmpty) {
      stderr.writeln(
        'speeddial: the running daemon does not have the anonymous relay '
        'enabled (restart with "speeddial serve --relay").',
      );
      return Exit.unreachable;
    }
    final RelayPairingLink? parsed = RelayPairingLink.tryParse(relayUriRaw);
    if (parsed == null) {
      stderr.writeln('speeddial: discovery file has an invalid relay URI.');
      return Exit.unreachable;
    }
    final bool asJson = (globalResults?['json'] as bool?) ?? false;
    if (asJson) {
      stdout.writeln(
        jsonEncode(<String, Object?>{
          'relayId': relayId,
          'pairingUri': relayUriRaw,
          'relayUrl': parsed.address.relayUrl.toString(),
          'roomId': parsed.address.roomId,
        }),
      );
      return Exit.ok;
    }
    _printRelayPairingBanner(
      stdout,
      address: parsed.address,
      pairingUri: Uri.parse(relayUriRaw),
      hasToken: parsed.token != null && parsed.token!.isNotEmpty,
      ansi: stdout.supportsAnsiEscapes,
    );
    return Exit.ok;
  }
}

void _printRelayPairingBanner(
  StringSink sink, {
  required RelayAddress address,
  required Uri pairingUri,
  required bool hasToken,
  required bool ansi,
}) {
  sink.writeln(
    'Anonymous relay (Noise_NK): ${address.relayUrl}',
  );
  sink.writeln();
  sink.writeln(renderTerminalQrCode(pairingUri.toString(), ansi: ansi));
  sink.writeln();
  sink.writeln('Relay ID:    ${address.copyableId}');
  sink.writeln('Pairing URI: $pairingUri');
  if (hasToken) {
    sink.writeln(
      'Note: this daemon requires an auth token (embedded in the QR code and '
      'pairing URI).',
    );
  }
}

bool _isLoopbackHost(String host) =>
    host == '127.0.0.1' || host == '::1' || host == 'localhost';

/// A crypto-secure random token: 12 random bytes hex-encoded (24 chars).
String _generateToken() {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 12; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// The current process id, best-effort (reads `/proc/self/stat` on Linux);
/// null when unavailable.
int? _currentPid() {
  try {
    final stat = File('/proc/self/stat').readAsStringSync();
    final end = stat.indexOf(' ');
    if (end > 0) return int.tryParse(stat.substring(0, end));
  } on Object {
    // Non-Linux platform: omit pid from the discovery file.
  }
  return null;
}

/// Atomically writes `~/.speeddial/daemon.json` (temp file + rename),
/// restricted to the owner (0600) because it carries the auth token.
Future<void> _writeDiscoveryFile({
  required String host,
  required int port,
  required String? token,
  required int? pid,
  String? relayId,
  String? relayUri,
  String? relayUrl,
}) async {
  final dir = Directory(speeddialHomeDir());
  dir.createSync(recursive: true);
  final data = <String, Object?>{
    'port': port,
    'host': host,
    'token': ?token,
    'pid': ?pid,
    'relayId': ?relayId,
    'relayUri': ?relayUri,
    'relayUrl': ?relayUrl,
  };
  final target = p.join(dir.path, 'daemon.json');
  final tmp = File(p.join(dir.path, 'daemon.json.tmp'));
  tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data));
  tmp.renameSync(target);
  await _chmod0600(target);
}

/// Best-effort `chmod 0600` on [path]. `dart:io` has no chmod, so the
/// external `chmod` binary is used on POSIX platforms; elsewhere the file is
/// left as created.
Future<void> _chmod0600(String path) async {
  if (!Platform.isLinux && !Platform.isMacOS) return;
  try {
    await Process.run('chmod', ['0600', path]);
  } on ProcessException {
    // Best-effort: the discovery file was still written.
  }
}

/// Removes the discovery file on shutdown (best-effort).
void _deleteDiscoveryFile() {
  try {
    final file = File(p.join(speeddialHomeDir(), 'daemon.json'));
    if (file.existsSync()) file.deleteSync();
  } on FileSystemException {
    // Nothing useful to do if cleanup fails.
  }
}
