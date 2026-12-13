/// Safe execution, hashing, and trigger evaluation for Buddy watcher scripts.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

/// Maximum stdout/stderr bytes retained per watcher execution.
const int kMaxWatcherOutputBytes = 16 * 1024;

/// Maximum active watchers polled per Buddy.
const int kMaxActiveWatchersPerBuddy = 25;

/// Consecutive script errors/timeouts before a watcher is auto-disabled.
const int kMaxWatcherConsecutiveErrors = 5;

/// Result of running one watcher script.
class WatcherRunOutput {
  const WatcherRunOutput({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.timedOut,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
}

/// Injectable script runner signature so tests never shell out unnecessarily.
typedef WatcherScriptExecutor = Future<WatcherRunOutput> Function({
  required String script,
  required String cwd,
  required Duration timeout,
  Map<String, String>? environment,
});

/// Computes the daemon-trusted SHA-256 fingerprint for a watcher script and
/// working directory. Any modification to either invalidates prior approval.
String computeWatcherScriptHash(String script, String? cwd) {
  final String payload = '$script\u0000${cwd ?? ''}';
  return sha256.convert(utf8.encode(payload)).toString();
}

/// Evaluates whether [exitCode] and [stdout] satisfy [watcher]'s trigger rule.
bool evaluateWatcherMatch({
  required BuddyWatcher watcher,
  required int exitCode,
  required String stdout,
}) {
  final String trimmed = stdout.trim();
  return switch (watcher.matchKind) {
    BuddyWatcherMatchKind.exitZero => exitCode == 0,
    BuddyWatcherMatchKind.exitCode =>
      exitCode == int.tryParse((watcher.matchValue ?? '').trim()),
    BuddyWatcherMatchKind.nonEmpty => trimmed.isNotEmpty,
    BuddyWatcherMatchKind.stdoutEquals =>
      trimmed == (watcher.matchValue ?? '').trim(),
    BuddyWatcherMatchKind.stdoutContains =>
      (watcher.matchValue ?? '').isNotEmpty &&
          stdout.contains(watcher.matchValue!),
    BuddyWatcherMatchKind.stdoutRegex => _matchesRegex(
      watcher.matchValue,
      stdout,
    ),
    BuddyWatcherMatchKind.onChange =>
      watcher.lastCheckedAt != null && stdout != (watcher.lastOutput ?? ''),
  };
}

bool _matchesRegex(String? pattern, String text) {
  if (pattern == null || pattern.isEmpty) return false;
  try {
    return RegExp(pattern).hasMatch(text);
  } on FormatException {
    return false;
  }
}

/// Determines whether a match should fire a Buddy activation, enforcing edge
/// triggering and cooldown windows so watchers don't flap endlessly.
bool shouldFireWatcher({
  required BuddyWatcher watcher,
  required bool matched,
  required DateTime now,
}) {
  if (!matched) return false;
  if (watcher.matchKind != BuddyWatcherMatchKind.onChange &&
      watcher.edgeTriggered &&
      watcher.lastMatched) {
    return false;
  }
  final DateTime? lastTriggered = watcher.lastTriggeredAt;
  if (lastTriggered != null && watcher.cooldownSeconds > 0) {
    final Duration elapsed = now.difference(lastTriggered);
    if (elapsed.inSeconds < watcher.cooldownSeconds) {
      return false;
    }
  }
  return true;
}

/// Executes [script] in [cwd] with a hard [timeout] and bounded output capture.
Future<WatcherRunOutput> runWatcherScript({
  required String script,
  required String cwd,
  required Duration timeout,
  Map<String, String>? environment,
}) async {
  final String executable = Platform.isWindows ? 'cmd' : '/bin/sh';
  final List<String> args = Platform.isWindows
      ? <String>['/c', script]
      : <String>['-c', script];
  final Process process = await Process.start(
    executable,
    args,
    workingDirectory: cwd,
    environment: environment,
  );

  final Future<String> stdoutFuture = _readBounded(
    process.stdout,
    kMaxWatcherOutputBytes,
  );
  final Future<String> stderrFuture = _readBounded(
    process.stderr,
    kMaxWatcherOutputBytes,
  );

  bool timedOut = false;
  final Timer timer = Timer(timeout, () {
    timedOut = true;
    process.kill(ProcessSignal.sigkill);
  });

  try {
    final int exitCode = await process.exitCode;
    final List<String> streams = await Future.wait<String>(<Future<String>>[
      stdoutFuture,
      stderrFuture,
    ]);
    return WatcherRunOutput(
      exitCode: timedOut ? -1 : exitCode,
      stdout: streams[0],
      stderr: streams[1],
      timedOut: timedOut,
    );
  } finally {
    timer.cancel();
  }
}

Future<String> _readBounded(Stream<List<int>> stream, int maxBytes) async {
  final BytesBuilder builder = BytesBuilder(copy: false);
  bool truncated = false;
  await for (final List<int> chunk in stream) {
    if (builder.length >= maxBytes) {
      truncated = true;
      continue;
    }
    final int remaining = maxBytes - builder.length;
    if (chunk.length <= remaining) {
      builder.add(chunk);
    } else {
      builder.add(chunk.sublist(0, remaining));
      truncated = true;
    }
  }
  final String text = utf8.decode(builder.takeBytes(), allowMalformed: true);
  return truncated ? '$text\n…[truncated]' : text;
}
