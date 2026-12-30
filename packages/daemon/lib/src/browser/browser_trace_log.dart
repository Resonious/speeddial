/// Disk-bounded structured trace log for SpeedDial's shared browser subsystem.
///
/// Writes single-line ISO-timestamped events to `<dataDir>/browser.log` with a
/// hard size cap (256 KiB active file + 1 rotated `.1` backup = 512 KiB max on
/// disk, ever) and optionally forwards each line to [onLine] (e.g. `stderr`).
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Hard maximum size for the active log file before rotating to `.1`.
const int kBrowserLogMaxBytes = 256 * 1024;

/// Single-line rotating trace logger for browser lifecycle, CDP, and viz events.
class BrowserTraceLog {
  BrowserTraceLog({
    required this.logPath,
    this.maxBytes = kBrowserLogMaxBytes,
    this.onLine,
  }) {
    _approxBytes = _existingSize();
  }

  final String logPath;
  final int maxBytes;
  final void Function(String line)? onLine;

  int _approxBytes = 0;
  bool _dirReady = false;
  bool _closed = false;

  String get backupPath => '$logPath.1';

  int _existingSize() {
    try {
      final File f = File(logPath);
      if (f.existsSync()) return f.lengthSync();
    } on Object {
      // Ignore stat failures.
    }
    return 0;
  }

  /// Appends one timestamped diagnostic line and rotates before exceeding
  /// [maxBytes]. Never throws.
  void log(String category, String message) {
    if (_closed) return;
    final String ts = DateTime.now().toUtc().toIso8601String();
    final String clean = message.replaceAll('\r', ' ').replaceAll('\n', ' ');
    final String formatted = '$ts [browser/$category] $clean';
    try {
      onLine?.call(formatted);
    } on Object {
      // Ignore sink errors.
    }
    _appendLine('$formatted\n');
  }

  void _appendLine(String line) {
    try {
      if (!_dirReady) {
        final Directory parent = Directory(p.dirname(logPath));
        if (!parent.existsSync()) {
          parent.createSync(recursive: true);
        }
        _dirReady = true;
      }
      final List<int> encoded = utf8.encode(line);
      if (_approxBytes + encoded.length > maxBytes) {
        _rotate();
      }
      final File f = File(logPath);
      final bool isNew = !f.existsSync();
      f.writeAsBytesSync(encoded, mode: FileMode.append, flush: false);
      if (isNew && !Platform.isWindows) {
        try {
          Process.runSync('chmod', <String>['0600', logPath]);
        } on Object {
          // Best-effort POSIX permission hardening.
        }
      }
      _approxBytes += encoded.length;
    } on Object {
      // Logging must never crash or stall browser operations.
    }
  }

  void _rotate() {
    try {
      final File active = File(logPath);
      final File backup = File(backupPath);
      if (backup.existsSync()) {
        backup.deleteSync();
      }
      if (active.existsSync()) {
        active.renameSync(backupPath);
      }
      _approxBytes = 0;
    } on Object {
      // If rename fails, truncate active file so disk usage stays bounded.
      try {
        File(logPath).writeAsBytesSync(const <int>[]);
        _approxBytes = 0;
      } on Object {
        // Ignore.
      }
    }
  }

  void close() {
    _closed = true;
  }
}
