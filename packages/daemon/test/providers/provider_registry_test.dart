@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

/// Probe stub: no provider has models. Keeps tests off real agent CLIs.
Future<List<String>> noModels(List<String> command) async => const <String>[];

ProviderRegistry registryWith(Map<String, Object?> overrides) =>
    ProviderRegistry(
      configOverrides: overrides,
      modelsProbe: noModels,
      freehandCatalogProbe: noModels,
    );

Map<String, Object?> fakeProvider(String name, List<String> command) =>
    <String, Object?>{
      'providers': <String, Object?>{
        'fake': <String, Object?>{'name': name, 'command': command},
      },
    };

/// Config that overrides the built-in `omp` entry with a spawnable command
/// (the current Dart VM) so availability gates pass without a real `omp`.
Map<String, Object?> spawnableOmp({Map<String, Object?>? extra}) =>
    <String, Object?>{
      'providers': <String, Object?>{
        'omp': <String, Object?>{
          'name': 'OMP',
          'command': <String>[Platform.resolvedExecutable, 'acp'],
          ...?extra,
        },
      },
    };

/// Path of the fake Ante fixture (its `catalog` mode emits the real
/// `ante catalog` JSON shape).
String resolveAnteFixture() => <String>[
  p.join(Directory.current.path, 'test', 'fixtures', 'fake_ante_agent.dart'),
  p.join(
    Directory.current.path,
    'packages',
    'daemon',
    'test',
    'fixtures',
    'fake_ante_agent.dart',
  ),
].firstWhere((String path) => File(path).existsSync());

/// Config that overrides the built-in `ante` entry with a spawnable command
/// and a fixture-backed catalog command, so probes run without a real ante.
Map<String, Object?> spawnableAnte({Map<String, Object?>? extra}) =>
    <String, Object?>{
      'providers': <String, Object?>{
        'ante': <String, Object?>{
          'name': 'Ante',
          'command': <String>[Platform.resolvedExecutable, 'serve'],
          'protocol': 'ante',
          'catalogCommand': <String>[
            Platform.resolvedExecutable,
            resolveAnteFixture(),
            'catalog',
          ],
          ...?extra,
        },
      },
    };

void main() {
  test('built-in providers are present and listed first', () async {
    final registry = ProviderRegistry(
      modelsProbe: noModels,
      freehandCatalogProbe: noModels,
    );
    final providers = await registry.list();

    expect(providers.map((info) => info.id), <String>[
      'omp',
      'claude',
      'codex',
      'ante',
      'goose',
      'antigravity',
      'freehand',
    ]);
    final omp = registry.byId('omp')!;
    expect(omp.name, 'OMP');
    expect(omp.command, <String>['omp', 'acp']);
    expect(omp.commandFor(yolo: false), <String>['omp', 'acp']);
    expect(omp.commandFor(yolo: true), <String>[
      'omp',
      '--approval-mode=yolo',
      'acp',
    ]);
    expect(omp.modelsCommand, <String>['omp', 'models', '--json']);
    final claude = registry.byId('claude')!;
    expect(claude.command, <String>[
      'npx',
      '-y',
      '@agentclientprotocol/claude-agent-acp',
    ]);
    final codex = registry.byId('codex')!;
    expect(codex.command, <String>['codex', 'app-server', '--stdio']);
    expect(codex.protocol, ProviderProtocol.codex);
    final ante = registry.byId('ante')!;
    expect(ante.command, <String>['ante', 'serve', '--stdio']);
    expect(
      ante.commandFor(yolo: true),
      <String>['ante', 'serve', '--stdio'],
      reason:
          'Ante serve rejects default-run permission flags; yolo is sent in '
          'StartSession',
    );
    expect(ante.protocol, ProviderProtocol.ante);
    expect(ante.catalogCommand, <String>['ante', 'catalog']);
    final goose = registry.byId('goose')!;
    expect(goose.name, 'Goose');
    expect(goose.command, <String>['goose', 'acp']);
    expect(goose.commandFor(yolo: true), <String>['goose', 'acp']);
    expect(goose.protocol, ProviderProtocol.acp);
    final antigravity = registry.byId('antigravity')!;
    expect(antigravity.name, 'Google Antigravity');
    expect(antigravity.commandFor(yolo: false), <String>['agy', 'acp']);
    expect(antigravity.commandFor(yolo: true), <String>['agy', 'acp']);
    expect(antigravity.protocol, ProviderProtocol.acp);
    final antigravityInfo = providers.firstWhere(
      (info) => info.id == 'antigravity',
    );
    expect(antigravityInfo.command, 'agy acp');
    expect(antigravityInfo.protocol, 'acp');
    expect(antigravityInfo.models, isEmpty);
    expect(antigravityInfo.sandboxModes, isEmpty);
    final freehand = registry.byId('freehand')!;
    expect(freehand.name, 'Freehand');
    expect(freehand.commandFor(yolo: false), <String>['freehand', 'acp']);
    expect(freehand.commandFor(yolo: true), <String>['freehand', 'acp']);
    expect(freehand.protocol, ProviderProtocol.acp);
    final freehandInfo = providers.firstWhere((info) => info.id == 'freehand');
    expect(freehandInfo.command, 'freehand acp');
    expect(freehandInfo.protocol, 'acp');
    expect(freehandInfo.models, isEmpty);
    expect(freehandInfo.sandboxModes, isEmpty);

    // ProviderInfo carries the joined command and the (stubbed) model list.
    expect(providers.first.command, 'omp acp');
    expect(providers.first.models, isEmpty);
    expect(providers.first.name, isNotEmpty);
    expect(providers.first.sandboxModes, isEmpty);
    expect(
      providers.firstWhere((info) => info.id == 'codex').sandboxModes,
      <SessionSandboxMode>[
        SessionSandboxMode.workspaceWrite,
        SessionSandboxMode.unrestricted,
      ],
    );
  });

  test('Antigravity command overrides control availability', () async {
    for (final String command in <String>[
      Platform.resolvedExecutable,
      'definitely-not-a-real-binary-xyz-9876',
    ]) {
      final ProviderRegistry registry = registryWith(<String, Object?>{
        'providers': <String, Object?>{
          'antigravity': <String, Object?>{
            'name': 'Google Antigravity',
            'command': <String>[command, 'acp'],
          },
        },
      });
      final ProviderInfo info = (await registry.list()).firstWhere(
        (info) => info.id == 'antigravity',
      );
      expect(info.available, command == Platform.resolvedExecutable);
      expect(info.command, '$command acp');
      expect(info.protocol, 'acp');
    }
  });

  test('Freehand command overrides control availability', () async {
    for (final String command in <String>[
      Platform.resolvedExecutable,
      'definitely-not-a-real-binary-xyz-9876',
    ]) {
      final ProviderRegistry registry = registryWith(<String, Object?>{
        'providers': <String, Object?>{
          'freehand': <String, Object?>{
            'name': 'Freehand',
            'command': <String>[command, 'acp'],
          },
        },
      });
      final ProviderInfo info = (await registry.list()).firstWhere(
        (info) => info.id == 'freehand',
      );
      expect(info.available, command == Platform.resolvedExecutable);
      expect(info.command, '$command acp');
      expect(info.protocol, 'acp');
    }
  });

  test('byId returns null for unknown providers', () {
    expect(ProviderRegistry(modelsProbe: noModels).byId('nope'), isNull);
    expect(ProviderRegistry(modelsProbe: noModels).byId(''), isNull);
  });

  test('availability is false for commands that do not resolve', () async {
    final registry = registryWith(<String, Object?>{
      'providers': <String, Object?>{
        'bogus': <String, Object?>{
          'name': 'Bogus',
          'command': <String>['definitely-not-a-real-binary-xyz-9876'],
        },
        'absMissing': <String, Object?>{
          'name': 'AbsMissing',
          'command': <String>[p.join(Directory.systemTemp.path, 'nope-xyz')],
        },
      },
    });

    expect(registry.isAvailable('bogus'), isFalse);
    expect(registry.isAvailable('absMissing'), isFalse);
    final providers = await registry.list();
    final info = providers.firstWhere((p) => p.id == 'absMissing');
    expect(info.available, isFalse);
    expect(registry.byId('bogus'), isNotNull);
  });

  test('availability is true for an absolute existing executable', () async {
    final registry = registryWith(
      fakeProvider('Fake', <String>[Platform.resolvedExecutable, '--help']),
    );
    expect(registry.isAvailable('fake'), isTrue);
    final info = (await registry.list()).firstWhere((p) => p.id == 'fake');
    expect(info.available, isTrue);
  });

  test('availability resolves bare commands via PATH', () async {
    final pathEnv = Platform.environment['PATH'];
    expect(pathEnv, isNotNull, reason: 'PATH is set on the test host');
    String? knownExe;
    for (final dir in pathEnv!.split(Platform.isWindows ? ';' : ':')) {
      if (dir.isEmpty) continue;
      for (final candidate in <String>['sh', 'echo', 'dart']) {
        if (File(p.join(dir, candidate)).existsSync()) {
          knownExe = candidate;
          break;
        }
      }
      if (knownExe != null) break;
    }
    expect(knownExe, isNotNull, reason: 'expected a common executable on PATH');

    final registry = registryWith(
      fakeProvider('PathFinder', <String>[knownExe!]),
    );
    expect(registry.isAvailable('fake'), isTrue);
    expect(
      (await registry.list()).firstWhere((info) => info.id == 'fake').available,
      isTrue,
    );
  });

  test(
    'antigravity resolves ~/.local/bin/agy even when not on PATH',
    () async {
      final Directory tempHome = await Directory.systemTemp.createTemp(
        'agy_local_bin_test',
      );
      addTearDown(() => tempHome.delete(recursive: true));
      final File agy = File(
        p.join(
          tempHome.path,
          '.local',
          'bin',
          Platform.isWindows ? 'agy.exe' : 'agy',
        ),
      )..createSync(recursive: true);

      final ProviderRegistry registry = ProviderRegistry(
        modelsProbe: noModels,
        environment: <String, String>{
          'PATH': '',
          'HOME': tempHome.path,
          'USERPROFILE': tempHome.path,
        },
      );

      expect(registry.isAvailable('antigravity'), isTrue);
      final ProviderInfo info = (await registry.list()).firstWhere(
        (ProviderInfo value) => value.id == 'antigravity',
      );
      expect(info.available, isTrue);
      expect(info.command, 'agy acp');
      expect(
        registry.resolveCommand(
          registry.byId('antigravity')!.commandFor(yolo: false),
        ),
        <String>[agy.path, 'acp'],
      );
    },
  );

  test('availability respects daemon-managed PATH overrides', () async {
    final Directory binDir = await Directory.systemTemp.createTemp(
      'managed_path_test',
    );
    addTearDown(() => binDir.delete(recursive: true));
    final String exeName = Platform.isWindows
        ? 'custom-managed-bin.exe'
        : 'custom-managed-bin';
    final File binary = File(p.join(binDir.path, exeName))..createSync();
    String managedPath = '';

    final ProviderRegistry registry = ProviderRegistry(
      configOverrides: fakeProvider('Managed', <String>['custom-managed-bin']),
      modelsProbe: noModels,
      environmentProvider: () => <String, String>{'PATH': managedPath},
    );

    expect(registry.isAvailable('fake'), isFalse);
    managedPath = binDir.path;
    expect(registry.isAvailable('fake'), isTrue);
    expect(
      registry.resolveCommand(const <String>['custom-managed-bin', 'acp']),
      <String>[binary.path, 'acp'],
    );
  });

  test('config overrides a built-in and adds a custom provider', () async {
    final registry = registryWith(<String, Object?>{
      'providers': <String, Object?>{
        'omp': <String, Object?>{
          'name': 'My OMP',
          'command': <String>[Platform.resolvedExecutable, 'acp'],
        },
        'custom': <String, Object?>{
          'name': 'Custom Agent',
          'command': <String>['custom-agent', '--flag'],
        },
      },
    });

    final omp = registry.byId('omp')!;
    expect(omp.name, 'My OMP');
    expect(omp.command, <String>[Platform.resolvedExecutable, 'acp']);
    expect(omp.commandFor(yolo: true), <String>[
      Platform.resolvedExecutable,
      'acp',
    ], reason: 'custom overrides must not inherit OMP-specific CLI flags');
    // An override that omits modelsCommand inherits the previous entry's.
    expect(omp.modelsCommand, <String>['omp', 'models', '--json']);
    final providers = await registry.list();
    expect(providers.map((info) => info.id), <String>[
      'omp',
      'claude',
      'codex',
      'ante',
      'goose',
      'antigravity',
      'freehand',
      'custom',
    ]);
    final customInfo = providers.firstWhere((info) => info.id == 'custom');
    expect(customInfo.name, 'Custom Agent');
    expect(customInfo.command, 'custom-agent --flag');
    expect(customInfo.models, isEmpty);
  });

  test('custom providers can select direct wire protocols', () {
    final ProviderRegistry registry = registryWith(<String, Object?>{
      'providers': <String, Object?>{
        'customAnte': <String, Object?>{
          'name': 'Custom Ante',
          'command': <String>['custom-ante', 'serve'],
          'protocol': 'ante',
          'catalogCommand': <String>['custom-ante', 'catalog'],
        },
        'customCodex': <String, Object?>{
          'name': 'Custom Codex',
          'command': <String>['custom-codex', 'app-server'],
          'protocol': 'codex',
        },
      },
    });

    final ProviderSpec customAnte = registry.byId('customAnte')!;
    expect(customAnte.protocol, ProviderProtocol.ante);
    expect(customAnte.catalogCommand, <String>['custom-ante', 'catalog']);
    expect(registry.byId('customCodex')!.protocol, ProviderProtocol.codex);
  });

  test('an override without protocol defaults to ACP', () {
    final ProviderRegistry registry = registryWith(<String, Object?>{
      'providers': <String, Object?>{
        'codex': <String, Object?>{
          'name': 'Legacy Codex ACP',
          'command': <String>['codex-acp'],
        },
      },
    });

    expect(registry.byId('codex')!.protocol, ProviderProtocol.acp);
  });

  test('malformed config entries are skipped defensively', () async {
    final registry = registryWith(<String, Object?>{
      'providers': <String, Object?>{
        'badCommand': <String, Object?>{'name': 'Bad', 'command': 'not-a-list'},
        'missingName': <String, Object?>{
          'command': <String>['x', 'y'],
        },
        'emptyCommand': <String, Object?>{
          'name': 'Empty',
          'command': <String>[],
        },
        'badItem': <String, Object?>{
          'name': 'BadItem',
          'command': <Object>['ok', 42],
        },
        'good': <String, Object?>{
          'name': 'Good',
          'command': <String>['g', '--x'],
        },
      },
    });

    expect(registry.byId('badCommand'), isNull);
    expect(registry.byId('missingName'), isNull);
    expect(registry.byId('emptyCommand'), isNull);
    expect(registry.byId('badItem'), isNull);
    final good = registry.byId('good')!;
    expect(good.name, 'Good');
    expect((await registry.list()).map((info) => info.id), contains('good'));
  });

  test('config without a providers key changes nothing', () async {
    final registry = registryWith(<String, Object?>{'other': 1});
    expect((await registry.list()).map((info) => info.id), <String>[
      'omp',
      'claude',
      'codex',
      'ante',
      'goose',
      'antigravity',
      'freehand',
    ]);
    expect(registry.byId('omp')!.command, <String>['omp', 'acp']);
  });

  group('models', () {
    test(
      'probes for every provider run concurrently, not one after another',
      () async {
        // Each probe blocks on a latch the others also wait on: a serial list()
        // would deadlock (or at best time out), while a concurrent one lets all
        // of them finish. Two providers probe (omp, ante); the rest are static.
        final Completer<void> release = Completer<void>();
        var started = 0;
        Future<List<String>> probe(List<String> command) async {
          started++;
          await release.future;
          return <String>['m1'];
        }

        final Map<String, Object?> overrides = spawnableOmp();
        (overrides['providers']! as Map<String, Object?>).addAll(
          spawnableAnte()['providers']! as Map<String, Object?>,
        );
        final registry = ProviderRegistry(
          configOverrides: overrides,
          modelsProbe: probe,
          catalogProbe: probe,
        );
        final Future<List<ProviderInfo>> listing = registry.list();
        // Let every probe reach its await before releasing them.
        await Future<void>.delayed(Duration.zero);
        expect(started, greaterThan(1));
        release.complete();
        expect((await listing).map((p) => p.id), contains('omp'));
      },
    );

    test('probed models populate ProviderInfo via modelsCommand', () async {
      var probedWith = <String>[];
      final registry = ProviderRegistry(
        configOverrides: spawnableOmp(),
        modelsProbe: (command) async {
          probedWith = command;
          return <String>['m1', 'm2'];
        },
      );
      final omp = (await registry.list()).firstWhere((p) => p.id == 'omp');
      expect(omp.models, <String>['m1', 'm2']);
      expect(probedWith, <String>['omp', 'models', '--json']);
    });

    test(
      'managed environment reaches probes and invalidates cached models',
      () async {
        final Directory tempDir = await Directory.systemTemp.createTemp(
          'provider_environment_test',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final String reportPath = p.join(tempDir.path, 'environment.txt');
        final File probe = File(p.join(tempDir.path, 'models.dart'));
        probe.writeAsStringSync('''
import 'dart:convert';
import 'dart:io';
void main() {
  final String value = Platform.environment['MANAGED_PROVIDER_ENV'] ?? '<missing>';
  File(${jsonEncode(reportPath)}).writeAsStringSync(value);
  stdout.writeln(jsonEncode(<String, Object?>{
    'models': <Object?>[<String, Object?>{'id': value}],
  }));
}
''');
        String managedValue = 'first';
        final ProviderRegistry registry = ProviderRegistry(
          configOverrides: <String, Object?>{
            'providers': <String, Object?>{
              'omp': <String, Object?>{
                'name': 'OMP',
                'command': <String>[Platform.resolvedExecutable],
                'modelsCommand': <String>[
                  Platform.resolvedExecutable,
                  probe.path,
                ],
              },
            },
          },
          environmentProvider: () => <String, String>{
            'MANAGED_PROVIDER_ENV': managedValue,
          },
        );

        ProviderInfo omp = (await registry.list()).firstWhere(
          (ProviderInfo value) => value.id == 'omp',
        );
        expect(omp.models, <String>['first']);
        expect(File(reportPath).readAsStringSync(), 'first');

        managedValue = 'second';
        registry.environmentChanged();
        omp = (await registry.list()).firstWhere(
          (ProviderInfo value) => value.id == 'omp',
        );
        expect(omp.models, <String>['second']);
        expect(File(reportPath).readAsStringSync(), 'second');
      },
    );

    test('ante models are catalog-probed as provider-qualified ids', () async {
      // The fixture's `catalog` mode emits the real `ante catalog` shape.
      final registry = ProviderRegistry(
        configOverrides: spawnableAnte(),
        modelsProbe: noModels,
      );
      final ante = (await registry.list()).firstWhere((p) => p.id == 'ante');
      expect(ante.models, const <String>[
        'fake-provider/fake-model',
        'fake-provider/fake-large',
      ]);
    });

    test('ante catalog drops providers the user cannot run', () async {
      // Ante 0.2 shape. A provider is usable when its auth descriptor resolves:
      // env_key in the daemon environment or the Ante home's stored
      // api_keys.json, oauth_preset with a token file under auth/, or the
      // provider is named by settings (`provider` / `provider_model`).
      // Everything else is dead weight in the picker: selecting it would
      // only fail at turn time.
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'ante_filter_test',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final Directory anteHome = Directory(p.join(tempDir.path, '.ante'))
        ..createSync();
      File(p.join(anteHome.path, 'settings.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'provider': 'settings-default',
          'model': 'default-model',
          'provider_model': <String, Object?>{'settings-model': 'm'},
        }),
      );
      Directory(p.join(anteHome.path, 'auth')).createSync();
      File(p.join(anteHome.path, 'auth', 'api_keys.json'))
          .writeAsStringSync(jsonEncode(<String, Object?>{'STORED_KEY': 'k'}));
      File(p.join(anteHome.path, 'auth', 'preset-ok.json'))
          .writeAsStringSync('{}');

      final File catalogScript = File(p.join(tempDir.path, 'catalog.dart'));
      catalogScript.writeAsStringSync('''
import 'dart:convert';
import 'dart:io';
void main() {
  Map<String, Object?> provider(String id, Object? auth, [List<String>? models]) =>
      <String, Object?>{
        'id': id,
        'preferred_models': <Object?>[
          for (final String m in models ?? <String>['model-\$id'])
            <String, Object?>{'id': m},
        ],
        if (auth != null) 'auth': auth,
      };
  stdout.writeln(jsonEncode(<String, Object?>{
    'providers': <Object?>[
      provider('env-ok', <String, Object?>{'bearer': <String, Object?>{'env_key': 'PRESENT_KEY'}}),
      provider('stored-ok', <String, Object?>{'bearer': <String, Object?>{'env_key': 'STORED_KEY'}}),
      provider('oauth-ok', <String, Object?>{'bearer': <String, Object?>{'oauth_preset': 'preset-ok'}}),
      // Settings-chosen default models are catalog-last here; the probe
      // must order them first so clients can offer the provider pick.
      provider('settings-default', <String, Object?>{'bearer': <String, Object?>{'env_key': 'MISSING_KEY'}}, <String>['other', 'default-model']),
      provider('settings-model', <String, Object?>{'bearer': <String, Object?>{'env_key': 'MISSING_KEY'}}, <String>['other', 'm']),
      provider('header-ok', <String, Object?>{'header': <String, Object?>{'name': 'x-api-key', 'env_key': 'PRESENT_KEY'}}),
      provider('env-missing', <String, Object?>{'bearer': <String, Object?>{'env_key': 'MISSING_KEY'}}),
      provider('oauth-missing', <String, Object?>{'bearer': <String, Object?>{'oauth_preset': 'preset-missing'}}),
      provider('no-auth', null),
    ],
  }));
}
''');
      final registry = ProviderRegistry(
        configOverrides: <String, Object?>{
          'providers': <String, Object?>{
            'ante': <String, Object?>{
              'name': 'Ante',
              'command': <String>[Platform.resolvedExecutable, 'serve'],
              'protocol': 'ante',
              'catalogCommand': <String>[
                Platform.resolvedExecutable,
                catalogScript.path,
              ],
            },
          },
        },
        modelsProbe: noModels,
        environment: <String, String>{
          'HOME': tempDir.path,
          'PRESENT_KEY': 'present',
        },
      );
      final ante = (await registry.list()).firstWhere((p) => p.id == 'ante');
      expect(
        ante.models,
        const <String>[
          'env-ok/model-env-ok',
          'stored-ok/model-stored-ok',
          'oauth-ok/model-oauth-ok',
          'settings-default/default-model',
          'settings-default/other',
          'settings-model/m',
          'settings-model/other',
          'header-ok/model-header-ok',
          'no-auth/model-no-auth',
        ],
        reason:
            'unconfigured providers are filtered; usable providers keep '
            'their settings-chosen default model first',
      );
      expect(ante.protocol, 'ante');
    });

    group('ante 0.3 credential references', () {
      late Directory anteHome;

      setUp(() async {
        anteHome = await Directory.systemTemp.createTemp('ante_credentials');
        addTearDown(() => anteHome.delete(recursive: true));
      });

      void writeAuthFile(List<String> segments, [String content = '{}']) {
        File(p.joinAll(<String>[anteHome.path, 'auth', ...segments]))
          ..createSync(recursive: true)
          ..writeAsStringSync(content);
      }

      List<Object?> usable(
        Map<String, Object?> credentials, [
        Map<String, String> environment = const <String, String>{},
      ]) {
        return ProviderRegistry.usableAnteCatalogProviders(
          <Object?>[
            for (final MapEntry<String, Object?> entry in credentials.entries)
              <String, Object?>{'id': entry.key, 'credential': entry.value},
          ],
          <String, String>{'ANTE_HOME': anteHome.path, ...environment},
        ).map((Map<String, Object?> provider) => provider['id']).toList();
      }

      test('resolve against the environment and credential store', () {
        writeAuthFile(<String>['credentials', 'secret', 'stored.json']);
        writeAuthFile(<String>['credentials', 'oauth', 'signed-in.json']);
        writeAuthFile(<String>['credentials', 'oauth', 'teams', 'work.json']);

        expect(
          usable(
            <String, Object?>{
              'env-ok': 'env:PRESENT_KEY',
              'secret-ok': 'secret:stored',
              'oauth-ok': 'oauth:signed-in',
              'label-ok': 'oauth:teams/work',
              'any-label-ok': 'oauth:teams',
              'helper-ok': 'helper:vault',
              'list-ok': <Object?>['env:MISSING_KEY', 'secret:stored'],
              'keyless': null,
              'env-missing': 'env:MISSING_KEY',
              'secret-missing': 'secret:absent',
              'oauth-missing': 'oauth:absent',
              'label-missing': 'oauth:teams/home',
              'list-missing': <Object?>['env:MISSING_KEY', 'secret:absent'],
              'empty-list': <Object?>[],
              'unknown-scheme': 'vault:stored',
            },
            <String, String>{'PRESENT_KEY': 'present'},
          ),
          <Object?>[
            'env-ok',
            'secret-ok',
            'oauth-ok',
            'label-ok',
            'any-label-ok',
            'helper-ok',
            'list-ok',
            'keyless',
          ],
        );
      });

      test('resolve against a home Ante has not migrated yet', () {
        // `ante catalog` reports 0.3 references but leaves auth/ alone; the
        // files move on the first credential lookup of a later session.
        writeAuthFile(<String>[
          'api_keys.json',
        ], jsonEncode(<String, Object?>{'STORED_KEY': 'k'}));
        writeAuthFile(<String>['openai.json']);

        expect(
          usable(<String, Object?>{
            'stored': <Object?>['env:STORED_KEY', 'secret:stored'],
            'signed-in': 'oauth:openai',
            'missing': 'env:MISSING_KEY',
          }),
          <Object?>['stored', 'signed-in'],
        );
      });
    });

    test('ante catalog probe failure degrades to empty models', () async {
      final registry = ProviderRegistry(
        configOverrides: spawnableAnte(),
        modelsProbe: noModels,
        catalogProbe: (command) async => throw const FileSystemException('x'),
      );
      final ante = (await registry.list()).firstWhere((p) => p.id == 'ante');
      expect(ante.models, isEmpty);
    });

    test('static config models win and skip the probe', () async {
      var probes = 0;
      final registry = ProviderRegistry(
        configOverrides: spawnableOmp(
          extra: <String, Object?>{
            'models': <String>['static-a', 'static-b'],
          },
        ),
        modelsProbe: (command) async {
          probes++;
          return <String>['probed'];
        },
      );
      final omp = (await registry.list()).firstWhere((p) => p.id == 'omp');
      expect(omp.models, <String>['static-a', 'static-b']);
      expect(probes, 0);
    });

    test('explicit empty modelsCommand disables probing', () async {
      var probes = 0;
      final registry = ProviderRegistry(
        configOverrides: spawnableOmp(
          extra: <String, Object?>{'modelsCommand': <String>[]},
        ),
        modelsProbe: (command) async {
          probes++;
          return <String>['probed'];
        },
      );
      final omp = (await registry.list()).firstWhere((p) => p.id == 'omp');
      expect(omp.models, isEmpty);
      expect(probes, 0);
    });

    test('probe failure yields empty models and is retried', () async {
      var probes = 0;
      final registry = ProviderRegistry(
        configOverrides: spawnableOmp(),
        modelsProbe: (command) async {
          probes++;
          throw StateError('boom');
        },
      );
      expect(
        (await registry.list()).firstWhere((p) => p.id == 'omp').models,
        isEmpty,
      );
      expect(
        (await registry.list()).firstWhere((p) => p.id == 'omp').models,
        isEmpty,
      );
      expect(probes, 2, reason: 'failures are not cached');
    });

    test('probe successes are cached and shared across list() calls', () async {
      var probes = 0;
      final registry = ProviderRegistry(
        configOverrides: spawnableOmp(),
        modelsProbe: (command) async {
          probes++;
          return <String>['m1'];
        },
      );
      await Future.wait(<Future<Object?>>[registry.list(), registry.list()]);
      await registry.list();
      expect(probes, 1, reason: 'concurrent lists share one probe');
    });

    test('unavailable providers are not probed', () async {
      var probes = 0;
      final registry = ProviderRegistry(
        configOverrides: <String, Object?>{
          'providers': <String, Object?>{
            'omp': <String, Object?>{
              'name': 'OMP',
              'command': <String>['definitely-not-a-real-binary-xyz-9876'],
            },
          },
        },
        modelsProbe: (command) async {
          probes++;
          return <String>['m1'];
        },
      );
      final omp = (await registry.list()).firstWhere((p) => p.id == 'omp');
      expect(omp.available, isFalse);
      expect(omp.models, isEmpty);
      expect(probes, 0);
    });

    test(
      'Freehand exposes ready connections locally from FREEHAND_HOME',
      () async {
        final Directory tempHome = Directory.systemTemp.createTempSync(
          'speeddial-freehand-reg-',
        );
        addTearDown(() => tempHome.deleteSync(recursive: true));
        File(p.join(tempHome.path, 'config.json')).writeAsStringSync(
          jsonEncode(<String, Object?>{
            'active_connection': 'gem',
            'connections': <String, Object?>{
              'current': <String, Object?>{
                'name': 'OpenAI',
                'config': <String, Object?>{},
              },
              'gem': <String, Object?>{
                'name': 'Google Gemini',
                'config': <String, Object?>{
                  'provider': 'openai-chat',
                  'model': 'models/gemini-4-neon',
                  'api_base':
                      'https://generativelanguage.googleapis.com/v1beta/openai',
                  'api_key_env': 'GEMINI_API_KEY',
                },
              },
              'or': <String, Object?>{
                'name': 'OpenRouter',
                'config': <String, Object?>{
                  'provider': 'openai-chat',
                  'model': 'openai/gpt-6.3-astra',
                  'api_base': 'https://openrouter.ai/api/v1',
                  'api_key_env': 'OPENROUTER_API_KEY',
                },
              },
            },
          }),
        );
        File(p.join(tempHome.path, 'auth.json')).writeAsStringSync(
          jsonEncode(<String, Object?>{
            'api_keys': <String, Object?>{'OPENROUTER_API_KEY': 'saved-key'},
          }),
        );

        final ProviderRegistry registry = ProviderRegistry(
          configOverrides: <String, Object?>{
            'providers': <String, Object?>{
              'freehand': <String, Object?>{
                'name': 'Freehand',
                'command': <String>[Platform.resolvedExecutable, 'acp'],
              },
            },
          },
          modelsProbe: noModels,
          catalogProbe: noModels,
          environment: <String, String>{
            'FREEHAND_HOME': tempHome.path,
            'GEMINI_API_KEY': 'env-key',
          },
        );

        final ProviderInfo freehand = (await registry.list()).firstWhere(
          (ProviderInfo info) => info.id == 'freehand',
        );
        expect(freehand.available, isTrue);
        expect(
          freehand.models,
          const <String>[
            'Google Gemini/models/gemini-4-neon',
            'OpenRouter/openai/gpt-6.3-astra',
          ],
        );
      },
    );
  });
}
