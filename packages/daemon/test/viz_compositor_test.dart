import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/browser/viz_browser_installer.dart';
import 'package:speeddial_daemon/src/browser/viz_sidecar_bridge.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('VizSidecarBridge deduplicates tiles, replays to late joiners, and re-uploads evicted tiles', () async {
    final StreamController<String> lines = StreamController<String>();
    final List<String> controlMsgs = <String>[];
    final VizSidecarBridge bridge = VizSidecarBridge.forTesting(
      jsonlLines: lines.stream,
      onControlMessage: controlMsgs.add,
    );

    final List<BrowserTile> c1Tiles = <BrowserTile>[];
    final List<BrowserSceneCommit> c1Scenes = <BrowserSceneCommit>[];
    bridge.subscribe(
      VizCompositorSubscriber(
        clientId: 'c1',
        targetId: 'tab-A',
        onTile: c1Tiles.add,
        onScene: c1Scenes.add,
      ),
    );
    expect(controlMsgs, hasLength(1));

    lines.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': 'browser.tile',
        'params': const BrowserTile(
          targetId: 'viz-0',
          tileId: 'v_tile1',
          format: 'webp',
          width: 64,
          height: 64,
          dpr: 2.0,
          data: 'UklGRg==',
        ).toJson(),
      }),
    );
    lines.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': 'browser.scene',
        'params': const BrowserSceneCommit(
          targetId: 'viz-0',
          seq: 1,
          viewportWidth: 390,
          viewportHeight: 720,
          scrollNodes: <BrowserScrollNode>[
            BrowserScrollNode(
              id: 0,
              x: 0,
              y: 0,
              width: 390,
              height: 720,
              maxScrollY: 1200,
              contentWidth: 390,
              contentHeight: 1920,
            ),
          ],
          quads: <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'v_tile1',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 64,
              height: 64,
            ),
          ],
        ).toJson(),
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(c1Tiles, hasLength(1));
    expect(c1Tiles.single.targetId, 'tab-A');
    expect(c1Scenes, hasLength(1));
    expect(c1Scenes.single.targetId, 'tab-A');

    // While waiting for ack, seq 2 and seq 3 coalesce into a 1-slot mailbox so
    // slow cellular links never queue dead intermediate scenes.
    lines.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': 'browser.scene',
        'params': const BrowserSceneCommit(
          targetId: 'viz-0',
          seq: 2,
          viewportWidth: 390,
          viewportHeight: 720,
          quads: <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'v_tile1',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 64,
              height: 64,
            ),
          ],
        ).toJson(),
      }),
    );
    lines.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': 'browser.scene',
        'params': const BrowserSceneCommit(
          targetId: 'viz-0',
          seq: 3,
          viewportWidth: 390,
          viewportHeight: 720,
          quads: <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'v_tile1',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 64,
              height: 64,
            ),
          ],
        ).toJson(),
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c1Scenes, hasLength(1));

    // Acking seq 1 flushes ONLY the freshest conflated scene (seq 3) and does
    // NOT re-send already-known v_tile1.
    bridge.ackScene('c1', 1);
    expect(c1Tiles, hasLength(1));
    expect(c1Scenes, hasLength(2));
    expect(c1Scenes.last.seq, 3);

    // Late joiner c2 gets immediate replay of tile + latest scene.
    final List<BrowserTile> c2Tiles = <BrowserTile>[];
    final List<BrowserSceneCommit> c2Scenes = <BrowserSceneCommit>[];
    bridge.subscribe(
      VizCompositorSubscriber(
        clientId: 'c2',
        targetId: 'tab-A',
        onTile: c2Tiles.add,
        onScene: c2Scenes.add,
      ),
    );
    expect(c2Tiles, hasLength(1));
    expect(c2Scenes, hasLength(1));

    // Evicting v_tile1 on c1 and acking seq 3 causes seq 4 to re-upload it.
    bridge.reportClientEviction('c1', const <String>['v_tile1']);
    bridge.ackScene('c1', 3);
    lines.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': 'browser.scene',
        'params': const BrowserSceneCommit(
          targetId: 'viz-0',
          seq: 4,
          viewportWidth: 390,
          viewportHeight: 720,
          quads: <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'v_tile1',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 64,
              height: 64,
            ),
          ],
        ).toJson(),
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c1Tiles, hasLength(2));

    await bridge.dispose();
    await lines.close();
  });

  test('resolveInstalledVizBrowser discovers viz-chrome + sidecar and honors disable flag', () {
    final Directory tmp = Directory.systemTemp.createTempSync('sd-viz-inst-');
    try {
      final Directory vizDir = Directory(p.join(tmp.path, 'viz-chrome'))
        ..createSync(recursive: true);
      File(p.join(vizDir.path, 'chrome')).writeAsStringSync('#!/bin/sh\n');
      File(p.join(vizDir.path, 'speeddial-viz-sidecar'))
          .writeAsStringSync('#!/bin/sh\n');
      File(p.join(vizDir.path, 'version.json'))
          .writeAsStringSync('{"version":"162.0.8249.0-sd1"}\n');

      final VizBrowserInstallation? found = resolveInstalledVizBrowser(
        dataDirOverride: tmp.path,
        extraEnvironment: const <String, String>{},
      );
      expect(found, isNotNull);
      expect(found!.version, '162.0.8249.0-sd1');
      expect(found.chromePath, p.join(vizDir.path, 'chrome'));
      expect(found.sidecarPath, p.join(vizDir.path, 'speeddial-viz-sidecar'));

      final VizBrowserInstallation? disabled = resolveInstalledVizBrowser(
        dataDirOverride: tmp.path,
        extraEnvironment: const <String, String>{
          'SPEEDDIAL_BROWSER_DISABLE_VIZ': '1',
        },
      );
      expect(disabled, isNull);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });
}
