/// `speeddial browser` CLI subcommands (`status`, `install-viz`).
library;

import 'dart:io';

import 'package:args/command_runner.dart';

import '../browser/browser_service.dart';
import '../browser/viz_browser_installer.dart';
import 'cli_runner.dart';

class BrowserCommand extends Command<int> {
  BrowserCommand() {
    addSubcommand(_BrowserStatusCommand());
    addSubcommand(_BrowserInstallVizCommand());
  }

  @override
  String get name => 'browser';

  @override
  String get description =>
      'Manage SpeedDial shared browser and custom viz-compositor Chromium.';
}

class _BrowserStatusCommand extends Command<int> {
  @override
  String get name => 'status';

  @override
  String get description =>
      'Show detected Chromium binary and viz-compositor installation status.';

  @override
  Future<int> run() async {
    final VizBrowserInstallation? viz = resolveInstalledVizBrowser();
    final String? exe = BrowserService.resolveChromiumExecutable();
    stdout.writeln('Resolved browser: ${exe ?? '(none)'}');
    if (viz != null) {
      stdout.writeln('Viz compositor:   installed (${viz.version ?? 'local'})');
      stdout.writeln('  chrome:         ${viz.chromePath}');
      stdout.writeln('  sidecar:        ${viz.sidecarPath}');
    } else {
      stdout.writeln(
        'Viz compositor:   not installed '
        '(run "speeddial browser install-viz" to install from speeddial.sh)',
      );
    }
    return Exit.ok;
  }
}

class _BrowserInstallVizCommand extends Command<int> {
  _BrowserInstallVizCommand() {
    argParser
      ..addOption(
        'url',
        help: 'Override manifest URL (defaults to $kDefaultVizReleaseManifestUrl).',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Re-download and reinstall even if the same version is present.',
      );
  }

  @override
  String get name => 'install-viz';

  @override
  String get description =>
      'Download and install patched viz-compositor Chromium + sidecar from speeddial.sh.';

  @override
  Future<int> run() async {
    final String? rawUrl = argResults?['url'] as String?;
    final bool force = (argResults?['force'] as bool?) ?? false;
    final VizBrowserInstallation installed = await installVizBrowser(
      manifestUri: rawUrl != null && rawUrl.trim().isNotEmpty
          ? Uri.parse(rawUrl.trim())
          : null,
      force: force,
      onProgress: stdout.writeln,
    );
    stdout.writeln('Ready: ${installed.chromePath}');
    return Exit.ok;
  }
}
