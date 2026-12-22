@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/mcp/built_in_mcp_server.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late List<({String method, Map<String, Object?> params})> calls;
  late BuiltInMcpServer server;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('built_in_mcp_test');
    calls = <({String method, Map<String, Object?> params})>[];
    server = BuiltInMcpServer(
      sessionId: 'current-session',
      cwd: tempDir.path,
      daemonCall: (String method, Map<String, Object?> params) async {
        calls.add((method: method, params: params));
        return switch (method) {
          'internal.mcpSessionContext' => <String, Object?>{'cwd': tempDir.path},
          'internal.mcpSearchProjects' => <String, Object?>{
            'projects': <Object?>[
              <String, Object?>{'id': 'p1', 'name': 'Demo'},
            ],
          },
          'internal.mcpSearchSessions' => <String, Object?>{
            'sessions': <Object?>[
              <String, Object?>{
                'id': 'other-session',
                'title': 'Useful',
                'archived': true,
              },
            ],
          },
          'internal.mcpReadSessionTranscript' => <String, Object?>{
            'session': <String, Object?>{
              'id': params['sessionId'],
              'title': 'Useful',
              'archived': false,
            },
            'events': <Object?>[
              <String, Object?>{
                'type': 'userMessage',
                'text': 'Earlier context',
                'seq': 12,
              },
            ],
            'hasMore': true,
            'nextBeforeSeq': 12,
          },
          'internal.mcpArchiveSession' => <String, Object?>{
            'session': <String, Object?>{
              'id': params['sessionId'],
              'title': 'Useful',
              'archived': params['archived'],
            },
          },
          'internal.mcpListTools' => <String, Object?>{
            'tools': <Object?>[
              <String, Object?>{
                'name': 'workspace__read',
                'description': 'Read a workspace file.',
                'inputSchema': <String, Object?>{'type': 'object'},
              },
            ],
            'warnings': <String>['offline: connection refused'],
          },
          'internal.mcpCallTool' => <String, Object?>{
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': 'proxied'},
            ],
            'structuredContent': params['arguments'],
            'isError': false,
          },
          _ => <String, Object?>{'ok': true},
        };
      },
    );
  });

  tearDown(() {
    try {
      tempDir.deleteSync(recursive: true);
    } on Object {
      // Cleanup failure is not a test failure.
    }
  });

  Future<Map<String, Object?>> request(
    int id,
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    return (await server.handle(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    }))!;
  }

  test('initialize and tools/list advertise all built-in tools', () async {
    final Map<String, Object?> initialized = await request(
      1,
      'initialize',
      <String, Object?>{'protocolVersion': '2025-11-25'},
    );
    final result = (initialized['result'] as Map).cast<String, Object?>();
    expect(result['protocolVersion'], '2025-11-25');
    expect(result['capabilities'], contains('tools'));
    expect(result['instructions'], contains(kSessionSummaryInstruction));

    final Map<String, Object?> listed = await request(2, 'tools/list');
    final listedResult = (listed['result'] as Map).cast<String, Object?>();
    final tools = (listedResult['tools'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(tools.map((Map<String, Object?> tool) => tool['name']), <String>[
      'discover_mcp_tools',
      'call_mcp_tool',
      'search_projects',
      'search_sessions',
      'read_session_transcript',
      'archive_session',
      'unarchive_session',
      'set_session_summary',
      'new_worktree',
      'display_image',
      'show_explainer',
      'workspace__read',
    ]);
    final Map<String, Object?> archiveTool = tools.singleWhere(
      (Map<String, Object?> tool) => tool['name'] == 'archive_session',
    );
    expect(archiveTool['annotations'], containsPair('destructiveHint', true));
    expect(archiveTool['annotations'], containsPair('idempotentHint', true));
    expect(
      ((listedResult['_meta']! as Map)['speeddial/warnings']! as List).single,
      'offline: connection refused',
    );
  });

  test(
    'set_session_summary trims text and rejects invalid summaries',
    () async {
      final Map<String, Object?> response = await request(1, 'tools/call', {
        'name': 'set_session_summary',
        'arguments': {'summary': '  Add session summaries  '},
      });
      expect((response['result'] as Map)['isError'], isFalse);
      expect(calls.single.method, 'internal.mcpSetSessionSummary');
      expect(calls.single.params, {'summary': 'Add session summaries'});
      calls.clear();
      for (final Object? summary in <Object?>[null, '', '  ', 42]) {
        final Map<String, Object?> invalid = await request(2, 'tools/call', {
          'name': 'set_session_summary',
          'arguments': {'summary': summary},
        });
        expect((invalid['result'] as Map)['isError'], isTrue);
      }
      expect(calls, isEmpty);
    },
  );

  test('new_worktree validates names and uses the session-bound bridge', () async {
    final Map<String, Object?> response = await request(1, 'tools/call', {
      'name': 'new_worktree',
      'arguments': {'name': 'feature-one', 'sessionId': 'other'},
    });
    expect((response['result'] as Map)['isError'], isFalse);
    expect(calls.single.method, 'internal.mcpNewWorktree');
    expect(calls.single.params, {'name': 'feature-one'});
    calls.clear();
    for (final Object? name in [null, '', '../escape', '-option', 'a/b', 42]) {
      final Map<String, Object?> invalid = await request(2, 'tools/call', {
        'name': 'new_worktree', 'arguments': {'name': name},
      });
      expect((invalid['result'] as Map)['isError'], isTrue);
    }
    expect(calls, isEmpty);
  });

  test('discovery returns filtered schemas and visible warnings', () async {
    final Map<String, Object?> response = await request(1, 'tools/call', {
      'name': 'discover_mcp_tools',
      'arguments': {'query': 'WORKSPACE'},
    });
    final Map result = response['result'] as Map;
    final Map discovered =
        jsonDecode((result['content'] as List).single['text'] as String) as Map;
    expect((discovered['tools'] as List).single['name'], 'workspace__read');
    expect((discovered['tools'] as List).single['inputSchema'], {
      'type': 'object',
    });
    expect(discovered['warnings'], ['offline: connection refused']);
    expect(calls.single.method, 'internal.mcpListTools');
    expect(calls.single.params, isNot(contains('waitBudgetMs')));
  });

  test('tools/list sends startup waitBudgetMs while discover_mcp_tools waits fully', () async {
    await request(1, 'tools/list');
    expect(calls.single.method, 'internal.mcpListTools');
    expect(
      calls.single.params['waitBudgetMs'],
      kMcpStartupListWait.inMilliseconds,
    );
    calls.clear();

    await request(2, 'tools/call', <String, Object?>{
      'name': 'discover_mcp_tools',
      'arguments': const <String, Object?>{},
    });
    expect(calls.single.method, 'internal.mcpListTools');
    expect(calls.single.params, isNot(contains('waitBudgetMs')));
  });

  test(
    'discovery retries after startup failure and recovered tools are callable',
    () async {
      int listings = 0;
      server = BuiltInMcpServer(
        sessionId: 'current-session',
        cwd: tempDir.path,
        daemonCall: (String method, Map<String, Object?> params) async {
          if (method == 'internal.mcpListTools') {
            if (++listings == 1) throw StateError('Linear discovery timed out');
            return {
              'tools': [
                {
                  'name': 'Linear__get_issue',
                  'inputSchema': {'type': 'object'},
                },
              ],
              'warnings': <String>[],
            };
          }
          expect(method, 'internal.mcpCallTool');
          expect(params, {
            'name': 'Linear__get_issue',
            'arguments': {'id': 'VPT-1354'},
          });
          return {
            'content': [
              {'type': 'text', 'text': 'Issue details'},
            ],
            'isError': false,
          };
        },
      );
      final Map startup = (await request(1, 'tools/list'))['result'] as Map;
      expect(
        (startup['tools'] as List).map((tool) => tool['name']),
        contains('discover_mcp_tools'),
      );
      expect(
        (startup['tools'] as List).map((tool) => tool['name']),
        isNot(contains('Linear__get_issue')),
      );
      final Map discovered =
          (await request(2, 'tools/call', {
                'name': 'discover_mcp_tools',
                'arguments': {'query': 'Linear'},
              }))['result']
              as Map;
      expect(jsonEncode(discovered), contains('Linear__get_issue'));
      expect(listings, 2);
      final Map called =
          (await request(3, 'tools/call', {
                'name': 'call_mcp_tool',
                'arguments': {
                  'name': 'Linear__get_issue',
                  'arguments': {'id': 'VPT-1354'},
                },
              }))['result']
              as Map;
      expect(called['isError'], false);
      expect(jsonEncode(called), contains('Issue details'));
    },
  );

  test('discovery exposes bridge failures in tool content', () async {
    server = BuiltInMcpServer(
      sessionId: 'current-session',
      cwd: tempDir.path,
      daemonCall: (_, _) async => throw StateError('bridge disconnected'),
    );
    final Map result =
        (await request(1, 'tools/call', {
              'name': 'discover_mcp_tools',
            }))['result']
            as Map;
    final Map discovered =
        jsonDecode((result['content'] as List).single['text'] as String) as Map;
    expect(discovered['tools'], isEmpty);
    expect(
      (discovered['warnings'] as List).single,
      contains('bridge disconnected'),
    );
  });

  test(
    'call_mcp_tool rejects malformed arguments without forwarding',
    () async {
      final Map result =
          (await request(1, 'tools/call', {
                'name': 'call_mcp_tool',
                'arguments': {
                  'name': 'workspace__read',
                  'arguments': 'invalid',
                },
              }))['result']
              as Map;
      expect(result['isError'], true);
      expect(calls, isEmpty);
    },
  );

  test('search tools forward filters and return daemon results', () async {
    final Map<String, Object?> projects = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'search_projects',
        'arguments': <String, Object?>{'query': 'dem'},
      },
    );
    final projectResult = (projects['result'] as Map).cast<String, Object?>();
    expect(jsonEncode(projectResult), contains('Demo'));

    final Map<String, Object?> sessions = await request(
      2,
      'tools/call',
      <String, Object?>{
        'name': 'search_sessions',
        'arguments': <String, Object?>{
          'query': 'use',
          'projectId': 'p1',
          'includeArchived': true,
          'limit': 7,
        },
      },
    );
    final sessionResult = (sessions['result'] as Map).cast<String, Object?>();
    expect(jsonEncode(sessionResult), contains('other-session'));
    expect(calls, hasLength(2));
    expect(calls.first.method, 'internal.mcpSearchProjects');
    expect(calls.first.params, <String, Object?>{'query': 'dem'});
    expect(calls.last.method, 'internal.mcpSearchSessions');
    expect(calls.last.params, <String, Object?>{
      'query': 'use',
      'projectId': 'p1',
      'includeArchived': true,
      'limit': 7,
    });
  });

  test('read_session_transcript forwards its pagination cursor', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'read_session_transcript',
        'arguments': <String, Object?>{
          'sessionId': 'other-session',
          'limit': 25,
          'beforeSeq': 40,
        },
      },
    );
    final Map<String, Object?> result = (response['result']! as Map)
        .cast<String, Object?>();
    expect(result['isError'], isFalse);
    final List<Object?> content = result['content']! as List<Object?>;
    expect((content.single! as Map)['text'], contains('Earlier context'));
    expect(calls.single.method, 'internal.mcpReadSessionTranscript');
    expect(calls.single.params, <String, Object?>{
      'sessionId': 'other-session',
      'limit': 25,
      'beforeSeq': 40,
    });
  });

  test('archive_session forwards the selected session id', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'archive_session',
        'arguments': <String, Object?>{'sessionId': 'other-session'},
      },
    );
    final Map<String, Object?> result = (response['result']! as Map)
        .cast<String, Object?>();
    expect(result['isError'], isFalse);
    final List<Object?> content = result['content']! as List<Object?>;
    expect((content.single! as Map)['text'], contains('"archived": true'));
    expect(calls.single.method, 'internal.mcpArchiveSession');
    expect(calls.single.params, <String, Object?>{
      'sessionId': 'other-session',
      'archived': true,
    });
  });

  test('unarchive_session forwards the selected session id', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'unarchive_session',
        'arguments': <String, Object?>{'sessionId': 'other-session'},
      },
    );
    final Map<String, Object?> result = (response['result']! as Map)
        .cast<String, Object?>();
    expect(result['isError'], isFalse);
    final List<Object?> content = result['content']! as List<Object?>;
    expect((content.single! as Map)['text'], contains('"archived": false'));
    expect(calls.single.method, 'internal.mcpArchiveSession');
    expect(calls.single.params, <String, Object?>{
      'sessionId': 'other-session',
      'archived': false,
    });
  });

  test('managed tool calls route through the daemon bridge', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'workspace__read',
        'arguments': <String, Object?>{'path': 'README'},
      },
    );
    final Map<String, Object?> result = (response['result']! as Map)
        .cast<String, Object?>();
    expect(result['structuredContent'], <String, Object?>{'path': 'README'});
    expect(calls.single.method, 'internal.mcpCallTool');
    expect(calls.single.params, <String, Object?>{
      'name': 'workspace__read',
      'arguments': <String, Object?>{'path': 'README'},
    });
  });

  test('show_explainer validates, then forwards the explainer', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'show_explainer',
        'arguments': <String, Object?>{
          'title': 'Boxes',
          'svg':
              '<svg viewBox="0 0 10 10"><rect id="a" width="4" height="4" '
              'filter="url(#f)"/></svg>',
          'steps': <Object?>[
            <String, Object?>{'caption': 'One'},
            <String, Object?>{
              'caption': 'Two',
              'set': <String, Object?>{
                '#a': <String, Object?>{'x': 5},
              },
            },
          ],
        },
      },
    );
    final result = (response['result'] as Map).cast<String, Object?>();
    expect(result['isError'], isFalse);
    final String text =
        ((result['content'] as List).single as Map)['text'] as String;
    expect(text, contains('"Boxes" with 2 steps'));
    expect(text, contains('filter'));
    expect(calls.single.method, 'internal.mcpShowExplainer');
    final explainer = (calls.single.params['explainer'] as Map)
        .cast<String, Object?>();
    expect(explainer['title'], 'Boxes');
    expect(explainer['steps'], hasLength(2));
  });

  test('show_explainer reports every problem without displaying', () async {
    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'show_explainer',
        'arguments': <String, Object?>{
          'svg':
              '<svg viewBox="0 0 10 10"><circle id="c" cx="1" cy="1"/>'
              '<image/></svg>',
        },
      },
    );
    final result = (response['result'] as Map).cast<String, Object?>();
    expect(result['isError'], isTrue);
    final String text =
        ((result['content'] as List).single as Map)['text'] as String;
    expect(text, contains('needs r'));
    expect(text, contains('<image>'));
    expect(calls, isEmpty);
  });

  test(
    'show_explainer help returns the reference without displaying',
    () async {
      final Map<String, Object?> response = await request(
        1,
        'tools/call',
        <String, Object?>{
          'name': 'show_explainer',
          'arguments': <String, Object?>{'help': true},
        },
      );
      final result = (response['result'] as Map).cast<String, Object?>();
      expect(result['isError'], isFalse);
      expect(
        ((result['content'] as List).single as Map)['text'],
        kShowExplainerReference,
      );
      expect(calls, isEmpty);

      final Map<String, Object?> missing = await request(
        2,
        'tools/call',
        <String, Object?>{
          'name': 'show_explainer',
          'arguments': <String, Object?>{'title': 'No scene'},
        },
      );
      final missingResult = (missing['result'] as Map).cast<String, Object?>();
      expect(missingResult['isError'], isTrue);
      expect(
        ((missingResult['content'] as List).single as Map)['text'],
        contains('{"help": true}'),
      );
      expect(calls, isEmpty);
    },
  );

  test('the show_explainer description stays short enough not to truncate', () {
    expect(kShowExplainerDescription.length, lessThan(800));
    expect(kShowExplainerDescription, contains('{"help": true}'));
  });

  test('the show_explainer reference example is a valid explainer', () {
    final String reference = kShowExplainerReference;
    final String example = reference.substring(
      reference.indexOf('Example: ') + 'Example: '.length,
    );
    final ExplainerDocument document = ExplainerDocument.parse(
      ExplainerSpec.fromJson(
        (jsonDecode(example.trim()) as Map).cast<String, Object?>(),
      ),
    );
    expect(document.steps, hasLength(3));
    expect(document.warnings, isEmpty);
  });

  test('display_image reads a session-relative file and returns MCP image content', () async {
    const String png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    final File image = File(p.join(tempDir.path, 'pixel.png'))
      ..writeAsBytesSync(base64Decode(png));

    final Map<String, Object?> response = await request(
      1,
      'tools/call',
      <String, Object?>{
        'name': 'display_image',
        'arguments': <String, Object?>{'path': p.basename(image.path)},
      },
    );
    final result = (response['result'] as Map).cast<String, Object?>();
    expect(result['isError'], isFalse);
    final content = (result['content'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(content.first['type'], 'image');
    expect(content.first['data'], png);
    expect(content.first['mimeType'], 'image/png');
    expect(calls.last.method, 'internal.mcpDisplayImage');
    expect(calls.last.params['name'], 'pixel.png');
    expect(calls.last.params['data'], png);
  });

  test(
    'display_image persists SVG for the timeline without returning an image block to the model',
    () async {
      const String svgMarkup =
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16">'
          '<rect width="16" height="16" fill="#ff7a33"/></svg>';
      final String encoded = base64Encode(utf8.encode(svgMarkup));
      final File image = File(p.join(tempDir.path, 'icon.svg'))
        ..writeAsStringSync(svgMarkup);

      final Map<String, Object?> response = await request(
        1,
        'tools/call',
        <String, Object?>{
          'name': 'display_image',
          'arguments': <String, Object?>{'path': p.basename(image.path)},
        },
      );
      final result = (response['result'] as Map).cast<String, Object?>();
      expect(result['isError'], isFalse);
      final content = (result['content'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(content.where((Map<String, Object?> c) => c['type'] == 'image'), isEmpty);
      expect(content.single['type'], 'text');
      expect(content.single['text'], contains('icon.svg'));
      expect(calls.last.method, 'internal.mcpDisplayImage');
      expect(calls.last.params['name'], 'icon.svg');
      expect(calls.last.params['mimeType'], 'image/svg+xml');
      expect(calls.last.params['data'], encoded);
    },
  );

  test('relative image paths follow a changed session directory', () async {
    final Directory moved = Directory(p.join(tempDir.path, 'moved'))..createSync();
    File(p.join(moved.path, 'pixel.png')).writeAsBytesSync([1, 2, 3]);
    server = BuiltInMcpServer(
      sessionId: 'current-session', cwd: '/stale-launch-directory',
      daemonCall: (method, params) async => method == 'internal.mcpSessionContext'
          ? {'cwd': moved.path} : {},
    );
    final response = await request(1, 'tools/call', {
      'name': 'display_image', 'arguments': {'path': 'pixel.png'},
    });
    final Map result = response['result'] as Map;
    expect(result['isError'], isFalse);
    expect((result['content'] as List).first['data'], 'AQID');
  });

  for (final String pathKind in <String>['absolute', 'relative', 'symlink']) {
    test(
      'display_image accepts $pathKind paths outside the session cwd',
      () async {
        final Directory cwd = Directory(p.join(tempDir.path, 'cwd'))
          ..createSync();
        final File outside = File(p.join(tempDir.path, 'outside.png'))
          ..writeAsBytesSync(const <int>[1, 2, 3]);
        final String imagePath;
        if (pathKind == 'symlink') {
          final Link link = Link(p.join(cwd.path, 'linked.png'))
            ..createSync(outside.path);
          imagePath = p.basename(link.path);
        } else {
          imagePath = pathKind == 'absolute'
              ? outside.path
              : p.relative(outside.path, from: cwd.path);
        }
        server = BuiltInMcpServer(
          sessionId: 'current-session',
          cwd: cwd.path,
          daemonCall: (String method, Map<String, Object?> params) async {
            calls.add((method: method, params: params));
            return <String, Object?>{'cwd': cwd.path};
          },
        );

        final Map<String, Object?> response = await request(
          1,
          'tools/call',
          <String, Object?>{
            'name': 'display_image',
            'arguments': <String, Object?>{'path': imagePath},
          },
        );
        final result = (response['result'] as Map).cast<String, Object?>();
        expect(result['isError'], isFalse);
        final content = (result['content'] as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(content.first['type'], 'image');
        expect(content.first['data'], 'AQID');
        expect(content.first['mimeType'], 'image/png');
        expect(calls.last.method, 'internal.mcpDisplayImage');
        expect(calls.last.params['data'], 'AQID');
      },
    );
  }
}
