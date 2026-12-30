import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('BrowserStatus, BrowserTab, and BrowserAttention round trip', () {
    final DateTime now = DateTime.utc(2026, 12, 29, 8, 0, 0);
    final BrowserStatus status = BrowserStatus(
      available: true,
      running: true,
      executable: '/usr/bin/chromium',
      profileId: 'default',
      cdpProxyUrl: 'http://127.0.0.1:41234',
      tabs: const <BrowserTab>[
        BrowserTab(
          id: 'tab-1',
          url: 'https://dash.cloudflare.com',
          title: 'Cloudflare Dashboard',
          loading: false,
          canGoBack: true,
          canGoForward: false,
          viewportMode: BrowserViewportMode.mobile,
          width: 390,
          height: 844,
          deviceScaleFactor: 2.0,
          agentActive: true,
        ),
      ],
      attention: BrowserAttention(
        id: 'att-1',
        sessionId: 'sess-1',
        tabId: 'tab-1',
        reason: 'Complete 2FA login',
        url: 'https://dash.cloudflare.com/login',
        createdAt: now,
        blocking: true,
      ),
    );

    final BrowserStatus decoded = BrowserStatus.fromJson(status.toJson());
    expect(decoded.available, isTrue);
    expect(decoded.running, isTrue);
    expect(decoded.executable, '/usr/bin/chromium');
    expect(decoded.profileId, 'default');
    expect(decoded.cdpProxyUrl, 'http://127.0.0.1:41234');
    expect(decoded.tabs, hasLength(1));
    expect(decoded.tabs.first.id, 'tab-1');
    expect(decoded.tabs.first.viewportMode, BrowserViewportMode.mobile);
    expect(decoded.tabs.first.width, 390);
    expect(decoded.tabs.first.height, 844);
    expect(decoded.tabs.first.deviceScaleFactor, 2.0);
    expect(decoded.tabs.first.agentActive, isTrue);
    expect(decoded.attention, isNotNull);
    expect(decoded.attention!.id, 'att-1');
    expect(decoded.attention!.sessionId, 'sess-1');
    expect(decoded.attention!.reason, 'Complete 2FA login');
    expect(decoded.attention!.createdAt, now);
    expect(decoded.attention!.blocking, isTrue);
  });

  test('BrowserFrame, InputFocus, Dialog, FileChooser, Download, Activity round trip', () {
    const BrowserFrame frame = BrowserFrame(
      targetId: 'tab-1',
      frameId: 7,
      format: 'webp',
      width: 390,
      height: 844,
      data: 'AAECAw==',
      crisp: true,
    );
    final BrowserFrame decodedFrame = BrowserFrame.fromJson(frame.toJson());
    expect(decodedFrame.frameId, 7);
    expect(decodedFrame.format, 'webp');
    expect(decodedFrame.crisp, isTrue);
    expect(decodedFrame.data, 'AAECAw==');

    const BrowserInputFocus focus = BrowserInputFocus(
      targetId: 'tab-1',
      focused: true,
      inputType: 'password',
      autocomplete: 'current-password',
      placeholder: 'Password',
      value: '',
      hasValue: true,
      selectionStart: 0,
      selectionEnd: 0,
    );
    final BrowserInputFocus decodedFocus =
        BrowserInputFocus.fromJson(focus.toJson());
    expect(decodedFocus.focused, isTrue);
    expect(decodedFocus.inputType, 'password');
    expect(decodedFocus.autocomplete, 'current-password');
    expect(decodedFocus.value, '');
    expect(decodedFocus.hasValue, isTrue);

    const BrowserDialog dialog = BrowserDialog(
      targetId: 'tab-1',
      type: 'prompt',
      message: 'Confirm zone name',
      defaultPrompt: 'example.com',
    );
    expect(BrowserDialog.fromJson(dialog.toJson()).defaultPrompt, 'example.com');

    const BrowserFileChooser chooser = BrowserFileChooser(
      targetId: 'tab-1',
      backendNodeId: 42,
      multiple: true,
    );
    final BrowserFileChooser decodedChooser =
        BrowserFileChooser.fromJson(chooser.toJson());
    expect(decodedChooser.backendNodeId, 42);
    expect(decodedChooser.multiple, isTrue);

    const BrowserSelectMenu selectMenu = BrowserSelectMenu(
      targetId: 'tab-1',
      selectId: 3,
      label: 'Country',
      multiple: false,
      options: <BrowserSelectOption>[
        BrowserSelectOption(
          index: 0,
          label: 'Japan',
          value: 'JP',
          group: 'Asia',
          selected: true,
        ),
        BrowserSelectOption(
          index: 1,
          label: 'United States',
          value: 'US',
          group: 'Americas',
          disabled: true,
        ),
      ],
    );
    final BrowserSelectMenu decodedSelect =
        BrowserSelectMenu.fromJson(selectMenu.toJson());
    expect(decodedSelect.selectId, 3);
    expect(decodedSelect.label, 'Country');
    expect(decodedSelect.multiple, isFalse);
    expect(decodedSelect.options, hasLength(2));
    expect(decodedSelect.options.first.group, 'Asia');
    expect(decodedSelect.options.first.selected, isTrue);
    expect(decodedSelect.options.last.disabled, isTrue);

    const BrowserDownload download = BrowserDownload(
      guid: 'dl-1',
      targetId: 'tab-1',
      filename: 'invoice.pdf',
      state: 'completed',
      path: '/tmp/invoice.pdf',
      receivedBytes: 1234,
      totalBytes: 1234,
    );
    final BrowserDownload decodedDownload =
        BrowserDownload.fromJson(download.toJson());
    expect(decodedDownload.filename, 'invoice.pdf');
    expect(decodedDownload.state, 'completed');
    expect(decodedDownload.path, '/tmp/invoice.pdf');

    const BrowserAgentActivity activity = BrowserAgentActivity(
      targetId: 'tab-1',
      action: 'click',
      x: 120.5,
      y: 240.0,
      label: 'Sign in',
    );
    final BrowserAgentActivity decodedActivity =
        BrowserAgentActivity.fromJson(activity.toJson());
    expect(decodedActivity.action, 'click');
    expect(decodedActivity.x, 120.5);
    expect(decodedActivity.y, 240.0);
  });

  test('BrowserAttentionEvent round trips and survives summarizeSessionEvent', () {
    final BrowserAttentionEvent event = BrowserAttentionEvent(
      attention: BrowserAttention(
        id: 'att-9',
        sessionId: 'sess-9',
        tabId: 'tab-2',
        reason: 'Approve SSO prompt',
        createdAt: DateTime.utc(2026, 12, 29, 9, 0, 0),
      ),
      resolved: true,
      outcome: 'done',
      seq: 14,
      timestamp: DateTime.utc(2026, 12, 29, 9, 1, 0),
    );
    final SessionEvent decoded = SessionEvent.fromJson(event.toJson());
    expect(decoded, isA<BrowserAttentionEvent>());
    final BrowserAttentionEvent attentionEvent =
        decoded as BrowserAttentionEvent;
    expect(attentionEvent.seq, 14);
    expect(attentionEvent.resolved, isTrue);
    expect(attentionEvent.outcome, 'done');
    expect(attentionEvent.attention.reason, 'Approve SSO prompt');
    expect(summarizeSessionEvent(attentionEvent), same(attentionEvent));
  });

  test('SessionLink and BuddyLink preserve openBrowser flag', () {
    const SessionLink link = SessionLink(
      sessionId: 'sess_1',
      projectId: 'proj_1',
      openBrowser: true,
    );
    final SessionLink? parsed = SessionLink.fromUri(link.toUri());
    expect(parsed, isNotNull);
    expect(parsed!.openBrowser, isTrue);

    const BuddyLink buddyLink = BuddyLink(buddyId: 'buddy_1', openBrowser: true);
    final BuddyLink? parsedBuddy = BuddyLink.fromUri(buddyLink.toUri());
    expect(parsedBuddy, isNotNull);
    expect(parsedBuddy!.openBrowser, isTrue);
  });

  test('mcpProfileUsesSharedBrowser detects shared browser presets', () {
    expect(
      mcpProfileUsesSharedBrowser(
        command: kSharedBrowserMcpCommand,
        args: kSharedBrowserMcpArgs,
      ),
      isTrue,
    );
    expect(
      mcpProfileUsesSharedBrowser(
        command: 'npx',
        args: const <String>['-y', '@modelcontextprotocol/server-github'],
      ),
      isFalse,
    );
  });

  test('NoiseTransport.encryptTextFrame honors compress: false bypass', () {
    final NoiseKeyPair daemonKeys = NoiseKeyPair.generate();
    final NoiseNkInitiator initiator = NoiseNkInitiator(
      remoteStaticPublicKey: daemonKeys.publicKey,
    );
    final NoiseNkResponder responder = NoiseNkResponder(
      localStaticKeyPair: daemonKeys,
    );
    final Uint8List msg1 = initiator.writeMessage1(
      encodeNoiseRelayCapabilities(zlib: true),
    );
    responder.readMessage1(msg1);
    final ({Uint8List message, NoiseTransport transport}) server =
        responder.writeMessage2(encodeNoiseRelayCapabilities(zlib: true));
    final ({Uint8List payload, NoiseTransport transport}) client =
        initiator.readMessage2(server.message);
    server.transport.compressionEnabled = true;
    client.transport.compressionEnabled = true;

    // Highly compressible payload; with compress: false it must still decrypt
    // cleanly AND stay uncompressed (same size as plaintext + flag + tag).
    final String payload = '{"method":"browser.frame","data":"${'A' * 2048}"}';
    final List<Uint8List> uncompressedPackets = server.transport
        .encryptTextFrame(payload, compress: false);
    final List<Uint8List> compressedPackets = server.transport
        .encryptTextFrame(payload, compress: true);

    expect(uncompressedPackets, hasLength(1));
    expect(compressedPackets, hasLength(1));
    expect(
      uncompressedPackets.single.length,
      greaterThan(compressedPackets.single.length),
    );
    expect(
      client.transport.decryptPacket(uncompressedPackets.single),
      payload,
    );
    expect(
      client.transport.decryptPacket(compressedPackets.single),
      payload,
    );
  });

  test('BrowserTile, BrowserSceneCommit, ScrollNode, HitRegion, Quad round trip', () {
    const BrowserStatus vizStatus = BrowserStatus(
      available: true,
      running: true,
      vizCompositor: true,
      executable: '/home/user/.speeddial/browser/viz-chrome/chrome',
    );
    expect(BrowserStatus.fromJson(vizStatus.toJson()).vizCompositor, isTrue);

    const BrowserTile tile = BrowserTile(
      targetId: 'tab-1',
      tileId: 'v_abc123',
      format: 'webp',
      width: 256,
      height: 256,
      dpr: 2.0,
      data: 'UklGRg==',
    );
    final BrowserTile decodedTile = BrowserTile.fromJson(tile.toJson());
    expect(decodedTile.tileId, 'v_abc123');
    expect(decodedTile.format, 'webp');
    expect(decodedTile.dpr, 2.0);
    expect(decodedTile.withTargetId('tab-2').targetId, 'tab-2');

    const BrowserSceneCommit scene = BrowserSceneCommit(
      targetId: 'tab-1',
      seq: 42,
      viewportWidth: 390,
      viewportHeight: 844,
      deviceScaleFactor: 2.0,
      pageScale: 1.25,
      backgroundColor: 0xFF0D1117,
      scrollNodes: <BrowserScrollNode>[
        BrowserScrollNode(
          id: 0,
          x: 0,
          y: 0,
          width: 390,
          height: 844,
          scrollY: 120,
          maxScrollY: 1800,
          contentWidth: 390,
          contentHeight: 2644,
        ),
        BrowserScrollNode(
          id: 4,
          parentId: 0,
          x: 20,
          y: 200,
          width: 350,
          height: 160,
          scrollY: 12,
          maxScrollY: 300,
          contentWidth: 350,
          contentHeight: 460,
        ),
      ],
      hitRegions: <BrowserHitRegion>[
        BrowserHitRegion(
          x: 20,
          y: 40,
          width: 320,
          height: 120,
          scrollNodeId: 0,
          passThrough: true,
        ),
      ],
      quads: <BrowserSceneQuad>[
        BrowserSceneQuad(
          kind: 'solid',
          color: 0xFF0D1117,
          scrollNodeId: 0,
          x: 0,
          y: 0,
          width: 390,
          height: 844,
        ),
        BrowserSceneQuad(
          kind: 'tile',
          tileId: 'v_abc123',
          scrollNodeId: 0,
          x: 0,
          y: 0,
          width: 256,
          height: 256,
          srcX: 0,
          srcY: 16,
          srcW: 256,
          srcH: 240,
          clipX: 0,
          clipY: 0,
          clipW: 390,
          clipH: 844,
          opacity: 0.9,
        ),
      ],
    );
    final BrowserSceneCommit decoded = BrowserSceneCommit.fromJson(
      scene.toJson(),
    );
    expect(decoded.seq, 42);
    expect(decoded.rootScrollNode?.maxScrollY, 1800);
    expect(decoded.scrollNodes, hasLength(2));
    expect(decoded.scrollNodes[1].parentId, 0);
    expect(decoded.hitRegions, hasLength(1));
    expect(decoded.hitRegions.first.passThrough, isTrue);
    expect(decoded.quads, hasLength(2));
    expect(decoded.quads[1].srcY, 16);
    expect(decoded.quads[1].clipW, 390);
    expect(decoded.quads[1].opacity, closeTo(0.9, 1e-6));
    expect(decoded.withTargetId('tab-9').targetId, 'tab-9');
  });
}
