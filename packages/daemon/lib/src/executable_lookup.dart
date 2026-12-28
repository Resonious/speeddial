import 'dart:io';

import 'package:path/path.dart' as p;

/// Resolves [executable] against `PATH` and then the user's `~/.local/bin`
/// fallback directory (including Windows `PATHEXT` extensions), without a shell.
///
/// Returns the resolved file path, or null when [executable] cannot be found.
/// Platform and filesystem overrides allow Windows coverage on any test host.
String? resolveExecutable(
  String executable,
  Map<String, String> environment, {
  bool? isWindows,
  bool Function(String)? fileExists,
}) {
  if (executable.isEmpty) return null;
  final bool windows = isWindows ?? Platform.isWindows;
  final p.Context paths = p.Context(
    style: windows ? p.Style.windows : p.Style.posix,
  );
  final bool Function(String) exists =
      fileExists ?? (String path) => File(path).existsSync();
  if (paths.isAbsolute(executable)) {
    return exists(executable) ? executable : null;
  }
  final List<String> suffixes = windows
      ? <String>[
          '',
          ...(environment['PATHEXT'] ?? '.EXE;.CMD;.BAT;.COM')
              .split(';')
              .map((String value) => value.toLowerCase()),
        ]
      : const <String>[''];
  final List<String> searchDirs = <String>[
    ...?environment['PATH']?.split(windows ? ';' : ':'),
  ];
  final String? home = windows
      ? (_nonEmpty(environment['USERPROFILE']) ??
            _nonEmpty(environment['HOME']))
      : (_nonEmpty(environment['HOME']) ??
            _nonEmpty(environment['USERPROFILE']));
  if (home != null) {
    searchDirs.add(paths.join(home, '.local', 'bin'));
  }
  for (final String directory in searchDirs) {
    if (directory.isEmpty) continue;
    for (final String suffix in suffixes) {
      final String candidate = paths.join(directory, '$executable$suffix');
      if (exists(candidate)) return candidate;
    }
  }
  return null;
}

/// Checks whether [executable] resolves via [resolveExecutable].
bool isExecutableResolvable(
  String executable,
  Map<String, String> environment, {
  bool? isWindows,
  bool Function(String)? fileExists,
}) =>
    resolveExecutable(
      executable,
      environment,
      isWindows: isWindows,
      fileExists: fileExists,
    ) !=
    null;

String? _nonEmpty(String? value) =>
    (value == null || value.isEmpty) ? null : value;
