/// Wire models for SpeedDial's daemon-managed shared browser (CDP).
///
/// All models are hand-written JSON (no code generation) and travel over the
/// standard PROTOCOL.md JSON-RPC WebSocket / Noise_NK relay transport.
library;

/// Environment variable injected into managed MCP upstreams and agent
/// processes pointing at the daemon's loopback CDP lazy-proxy.
const String kBrowserCdpUrlEnv = 'SPEEDDIAL_BROWSER_CDP_URL';

/// Default persistent browser profile directory name under
/// `~/.speeddial/browser/profiles/`.
const String kBrowserDefaultProfileId = 'default';

/// Default desktop viewport width in logical CSS pixels.
const int kBrowserDefaultDesktopWidth = 1280;

/// Default desktop viewport height in logical CSS pixels.
const int kBrowserDefaultDesktopHeight = 800;

/// Built-in preset name for the official `chrome-devtools-mcp` server wired to
/// SpeedDial's shared browser.
const String kSharedBrowserMcpName = 'Shared Browser';

/// Default stdio command and arguments for the shared browser MCP preset.
const String kSharedBrowserMcpCommand = 'npx';
const List<String> kSharedBrowserMcpArgs = <String>[
  '-y',
  'chrome-devtools-mcp@latest',
  '--browserUrl',
  '\$$kBrowserCdpUrlEnv',
];

/// Returns true when an MCP server profile appears wired to SpeedDial's shared
/// browser (either via `$SPEEDDIAL_BROWSER_CDP_URL` or `chrome-devtools-mcp`).
bool mcpProfileUsesSharedBrowser({
  String? command,
  List<String> args = const <String>[],
  String? url,
  Iterable<String> secretNames = const <String>[],
}) {
  if (secretNames.contains(kBrowserCdpUrlEnv)) return true;
  if (url != null && url.contains(kBrowserCdpUrlEnv)) return true;
  if (command != null && command.contains('chrome-devtools-mcp')) return true;
  for (final String arg in args) {
    if (arg.contains(kBrowserCdpUrlEnv) || arg.contains('chrome-devtools-mcp')) {
      return true;
    }
  }
  return false;
}

/// How the daemon sizes a shared browser tab's viewport.
enum BrowserViewportMode {
  desktop,
  mobile,
  fit;

  String get wire => name;

  static BrowserViewportMode parse(String value) => switch (value) {
    'desktop' => BrowserViewportMode.desktop,
    'mobile' => BrowserViewportMode.mobile,
    'fit' => BrowserViewportMode.fit,
    _ => throw FormatException('Unknown BrowserViewportMode: "$value"'),
  };
}

/// One open page target inside the daemon's shared Chromium instance.
class BrowserTab {
  const BrowserTab({
    required this.id,
    required this.url,
    required this.title,
    this.loading = false,
    this.canGoBack = false,
    this.canGoForward = false,
    this.viewportMode = BrowserViewportMode.desktop,
    this.width = kBrowserDefaultDesktopWidth,
    this.height = kBrowserDefaultDesktopHeight,
    this.deviceScaleFactor = 1.0,
    this.agentActive = false,
  });

  final String id;
  final String url;
  final String title;
  final bool loading;
  final bool canGoBack;
  final bool canGoForward;
  final BrowserViewportMode viewportMode;
  final int width;
  final int height;
  final double deviceScaleFactor;
  final bool agentActive;

  BrowserTab copyWith({
    String? url,
    String? title,
    bool? loading,
    bool? canGoBack,
    bool? canGoForward,
    BrowserViewportMode? viewportMode,
    int? width,
    int? height,
    double? deviceScaleFactor,
    bool? agentActive,
  }) => BrowserTab(
    id: id,
    url: url ?? this.url,
    title: title ?? this.title,
    loading: loading ?? this.loading,
    canGoBack: canGoBack ?? this.canGoBack,
    canGoForward: canGoForward ?? this.canGoForward,
    viewportMode: viewportMode ?? this.viewportMode,
    width: width ?? this.width,
    height: height ?? this.height,
    deviceScaleFactor: deviceScaleFactor ?? this.deviceScaleFactor,
    agentActive: agentActive ?? this.agentActive,
  );

  factory BrowserTab.fromJson(Map<String, Object?> json) => BrowserTab(
    id: json['id']! as String,
    url: (json['url'] as String?) ?? '',
    title: (json['title'] as String?) ?? '',
    loading: (json['loading'] as bool?) ?? false,
    canGoBack: (json['canGoBack'] as bool?) ?? false,
    canGoForward: (json['canGoForward'] as bool?) ?? false,
    viewportMode: json['viewportMode'] is String
        ? BrowserViewportMode.parse(json['viewportMode']! as String)
        : BrowserViewportMode.desktop,
    width: (json['width'] as num?)?.toInt() ?? kBrowserDefaultDesktopWidth,
    height: (json['height'] as num?)?.toInt() ?? kBrowserDefaultDesktopHeight,
    deviceScaleFactor: (json['deviceScaleFactor'] as num?)?.toDouble() ?? 1.0,
    agentActive: (json['agentActive'] as bool?) ?? false,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'url': url,
    'title': title,
    'loading': loading,
    'canGoBack': canGoBack,
    'canGoForward': canGoForward,
    'viewportMode': viewportMode.wire,
    'width': width,
    'height': height,
    'deviceScaleFactor': deviceScaleFactor,
    'agentActive': agentActive,
  };
}

/// Active request from an agent or Buddy asking the human to take over the
/// browser (e.g. SSO login, 2FA, CAPTCHA, or destructive confirmation).
class BrowserAttention {
  const BrowserAttention({
    required this.id,
    required this.tabId,
    required this.reason,
    required this.createdAt,
    this.sessionId,
    this.url,
    this.blocking = true,
  });

  final String id;
  final String? sessionId;
  final String tabId;
  final String reason;
  final String? url;
  final DateTime createdAt;
  final bool blocking;

  factory BrowserAttention.fromJson(Map<String, Object?> json) =>
      BrowserAttention(
        id: json['id']! as String,
        sessionId: json['sessionId'] as String?,
        tabId: json['tabId']! as String,
        reason: json['reason']! as String,
        url: json['url'] as String?,
        createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
        blocking: (json['blocking'] as bool?) ?? true,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'sessionId': sessionId,
    'tabId': tabId,
    'reason': reason,
    if (url != null) 'url': url,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'blocking': blocking,
  };
}

/// Snapshot of the daemon's shared Chromium instance and open tabs.
class BrowserStatus {
  const BrowserStatus({
    required this.available,
    required this.running,
    this.vizCompositor = false,
    this.executable,
    this.profileId = kBrowserDefaultProfileId,
    this.cdpProxyUrl,
    this.tabs = const <BrowserTab>[],
    this.attention,
  });

  final bool available;
  final bool running;
  final bool vizCompositor;
  final String? executable;
  final String profileId;
  final String? cdpProxyUrl;
  final List<BrowserTab> tabs;
  final BrowserAttention? attention;

  factory BrowserStatus.fromJson(Map<String, Object?> json) => BrowserStatus(
    available: (json['available'] as bool?) ?? false,
    running: (json['running'] as bool?) ?? false,
    vizCompositor: (json['vizCompositor'] as bool?) ?? false,
    executable: json['executable'] as String?,
    profileId: (json['profileId'] as String?) ?? kBrowserDefaultProfileId,
    cdpProxyUrl: json['cdpProxyUrl'] as String?,
    tabs: ((json['tabs'] as List<Object?>?) ?? const <Object?>[])
        .map((Object? raw) => BrowserTab.fromJson(raw! as Map<String, Object?>))
        .toList(growable: false),
    attention: json['attention'] is Map<String, Object?>
        ? BrowserAttention.fromJson(json['attention']! as Map<String, Object?>)
        : null,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'available': available,
    'running': running,
    'vizCompositor': vizCompositor,
    'executable': executable,
    'profileId': profileId,
    'cdpProxyUrl': cdpProxyUrl,
    'tabs': <Map<String, Object?>>[
      for (final BrowserTab tab in tabs) tab.toJson(),
    ],
    'attention': attention?.toJson(),
  };
}

/// One encoded screencast or crisp-settle frame for a subscribed browser tab.
class BrowserFrame {
  const BrowserFrame({
    required this.targetId,
    required this.frameId,
    required this.format,
    required this.width,
    required this.height,
    required this.data,
    this.crisp = false,
  });

  final String targetId;
  final int frameId;

  /// Encoded image format: `"jpeg"`, `"webp"`, or `"png"`.
  final String format;

  /// Logical CSS viewport width at capture time.
  final int width;

  /// Logical CSS viewport height at capture time.
  final int height;

  /// Base64-encoded image bytes.
  final String data;

  /// True when this frame is a high-quality post-motion settle capture.
  final bool crisp;

  factory BrowserFrame.fromJson(Map<String, Object?> json) => BrowserFrame(
    targetId: json['targetId']! as String,
    frameId: (json['frameId']! as num).toInt(),
    format: (json['format'] as String?) ?? 'jpeg',
    width: (json['width']! as num).toInt(),
    height: (json['height']! as num).toInt(),
    data: json['data']! as String,
    crisp: (json['crisp'] as bool?) ?? false,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'frameId': frameId,
    'format': format,
    'width': width,
    'height': height,
    'data': data,
    'crisp': crisp,
  };
}

/// Remote editable-element focus metadata driving the native mobile IME bar.
class BrowserInputFocus {
  const BrowserInputFocus({
    required this.targetId,
    required this.focused,
    this.inputType,
    this.autocomplete,
    this.placeholder,
    this.value = '',
    this.hasValue = false,
    this.selectionStart,
    this.selectionEnd,
  });

  final String targetId;
  final bool focused;
  final String? inputType;
  final String? autocomplete;
  final String? placeholder;

  /// Always empty for `inputType == "password"` so passwords are never echoed
  /// back over the wire.
  final String value;
  final bool hasValue;
  final int? selectionStart;
  final int? selectionEnd;

  factory BrowserInputFocus.fromJson(Map<String, Object?> json) =>
      BrowserInputFocus(
        targetId: json['targetId']! as String,
        focused: (json['focused'] as bool?) ?? false,
        inputType: json['inputType'] as String?,
        autocomplete: json['autocomplete'] as String?,
        placeholder: json['placeholder'] as String?,
        value: (json['value'] as String?) ?? '',
        hasValue: (json['hasValue'] as bool?) ?? false,
        selectionStart: (json['selectionStart'] as num?)?.toInt(),
        selectionEnd: (json['selectionEnd'] as num?)?.toInt(),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'focused': focused,
    'inputType': inputType,
    'autocomplete': autocomplete,
    'placeholder': placeholder,
    'value': value,
    'hasValue': hasValue,
    'selectionStart': selectionStart,
    'selectionEnd': selectionEnd,
  };
}

/// A JavaScript modal (`alert` / `confirm` / `prompt` / `beforeunload`) open on
/// a browser tab.
class BrowserDialog {
  const BrowserDialog({
    required this.targetId,
    required this.type,
    required this.message,
    this.defaultPrompt,
  });

  final String targetId;
  final String type;
  final String message;
  final String? defaultPrompt;

  factory BrowserDialog.fromJson(Map<String, Object?> json) => BrowserDialog(
    targetId: json['targetId']! as String,
    type: json['type']! as String,
    message: (json['message'] as String?) ?? '',
    defaultPrompt: json['defaultPrompt'] as String?,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'type': type,
    'message': message,
    if (defaultPrompt != null) 'defaultPrompt': defaultPrompt,
  };
}

/// An intercepted `<input type="file">` picker request on a browser tab.
class BrowserFileChooser {
  const BrowserFileChooser({
    required this.targetId,
    required this.backendNodeId,
    this.multiple = false,
  });

  final String targetId;
  final int backendNodeId;
  final bool multiple;

  factory BrowserFileChooser.fromJson(Map<String, Object?> json) =>
      BrowserFileChooser(
        targetId: json['targetId']! as String,
        backendNodeId: (json['backendNodeId']! as num).toInt(),
        multiple: (json['multiple'] as bool?) ?? false,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'backendNodeId': backendNodeId,
    'multiple': multiple,
  };
}

/// One `<option>` inside an intercepted HTML `<select>` popup menu.
class BrowserSelectOption {
  const BrowserSelectOption({
    required this.index,
    required this.label,
    required this.value,
    this.group,
    this.disabled = false,
    this.selected = false,
  });

  final int index;
  final String label;
  final String value;
  final String? group;
  final bool disabled;
  final bool selected;

  factory BrowserSelectOption.fromJson(Map<String, Object?> json) =>
      BrowserSelectOption(
        index: (json['index']! as num).toInt(),
        label: (json['label'] as String?) ?? '',
        value: (json['value'] as String?) ?? '',
        group: json['group'] as String?,
        disabled: (json['disabled'] as bool?) ?? false,
        selected: (json['selected'] as bool?) ?? false,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'index': index,
    'label': label,
    'value': value,
    if (group != null) 'group': group,
    'disabled': disabled,
    'selected': selected,
  };
}

/// An intercepted HTML `<select>` dropdown menu on a browser tab, rendered
/// natively by the client instead of Chromium's off-screen X11 popup window.
class BrowserSelectMenu {
  const BrowserSelectMenu({
    required this.targetId,
    required this.selectId,
    this.label,
    this.multiple = false,
    this.options = const <BrowserSelectOption>[],
  });

  final String targetId;
  final int selectId;
  final String? label;
  final bool multiple;
  final List<BrowserSelectOption> options;

  factory BrowserSelectMenu.fromJson(Map<String, Object?> json) =>
      BrowserSelectMenu(
        targetId: json['targetId']! as String,
        selectId: (json['selectId']! as num).toInt(),
        label: json['label'] as String?,
        multiple: (json['multiple'] as bool?) ?? false,
        options: ((json['options'] as List<Object?>?) ?? const <Object?>[])
            .map(
              (Object? raw) => BrowserSelectOption.fromJson(
                Map<String, Object?>.from(raw! as Map<Object?, Object?>),
              ),
            )
            .toList(growable: false),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'selectId': selectId,
    if (label != null) 'label': label,
    'multiple': multiple,
    'options': <Map<String, Object?>>[
      for (final BrowserSelectOption opt in options) opt.toJson(),
    ],
  };
}

/// Download progress or completion emitted by Chromium.
class BrowserDownload {
  const BrowserDownload({
    required this.guid,
    required this.targetId,
    required this.filename,
    required this.state,
    this.path,
    this.receivedBytes = 0,
    this.totalBytes,
  });

  final String guid;
  final String targetId;
  final String filename;

  /// `"inProgress"`, `"completed"`, or `"canceled"`.
  final String state;
  final String? path;
  final int receivedBytes;
  final int? totalBytes;

  factory BrowserDownload.fromJson(Map<String, Object?> json) =>
      BrowserDownload(
        guid: json['guid']! as String,
        targetId: (json['targetId'] as String?) ?? '',
        filename: (json['filename'] as String?) ?? '',
        state: (json['state'] as String?) ?? 'inProgress',
        path: json['path'] as String?,
        receivedBytes: (json['receivedBytes'] as num?)?.toInt() ?? 0,
        totalBytes: (json['totalBytes'] as num?)?.toInt(),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'guid': guid,
    'targetId': targetId,
    'filename': filename,
    'state': state,
    if (path != null) 'path': path,
    'receivedBytes': receivedBytes,
    if (totalBytes != null) 'totalBytes': totalBytes,
  };
}

/// Observed agent interaction forwarded through the loopback CDP proxy for
/// live visual feedback (ember click ripples / active indicator) in the UI.
class BrowserAgentActivity {
  const BrowserAgentActivity({
    required this.targetId,
    required this.action,
    this.x,
    this.y,
    this.label,
  });

  final String targetId;

  /// `"click"`, `"type"`, or `"navigate"`.
  final String action;
  final double? x;
  final double? y;
  final String? label;

  factory BrowserAgentActivity.fromJson(Map<String, Object?> json) =>
      BrowserAgentActivity(
        targetId: json['targetId']! as String,
        action: json['action']! as String,
        x: (json['x'] as num?)?.toDouble(),
        y: (json['y'] as num?)?.toDouble(),
        label: json['label'] as String?,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'action': action,
    if (x != null) 'x': x,
    if (y != null) 'y': y,
    if (label != null) 'label': label,
  };
}

// ---------------------------------------------------------------------------
// Native Viz Compositor Streaming Models (Moonshot B)
// ---------------------------------------------------------------------------

/// Scrollable container bounds exported from Chromium's `cc::ScrollTree`.
class BrowserScrollNode {
  const BrowserScrollNode({
    required this.id,
    this.parentId,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.scrollX = 0,
    this.scrollY = 0,
    this.maxScrollX = 0,
    this.maxScrollY = 0,
    this.contentWidth = 0,
    this.contentHeight = 0,
  });

  final int id;
  final int? parentId;
  final double x;
  final double y;
  final double width;
  final double height;
  final double scrollX;
  final double scrollY;
  final double maxScrollX;
  final double maxScrollY;
  final double contentWidth;
  final double contentHeight;

  factory BrowserScrollNode.fromJson(Map<String, Object?> json) =>
      BrowserScrollNode(
        id: (json['id']! as num).toInt(),
        parentId: (json['parentId'] as num?)?.toInt(),
        x: (json['x'] as num?)?.toDouble() ?? 0,
        y: (json['y'] as num?)?.toDouble() ?? 0,
        width: (json['width'] as num?)?.toDouble() ?? 0,
        height: (json['height'] as num?)?.toDouble() ?? 0,
        scrollX: (json['scrollX'] as num?)?.toDouble() ?? 0,
        scrollY: (json['scrollY'] as num?)?.toDouble() ?? 0,
        maxScrollX: (json['maxScrollX'] as num?)?.toDouble() ?? 0,
        maxScrollY: (json['maxScrollY'] as num?)?.toDouble() ?? 0,
        contentWidth: (json['contentWidth'] as num?)?.toDouble() ?? 0,
        contentHeight: (json['contentHeight'] as num?)?.toDouble() ?? 0,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (parentId != null) 'parentId': parentId,
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'scrollX': scrollX,
    'scrollY': scrollY,
    'maxScrollX': maxScrollX,
    'maxScrollY': maxScrollY,
    'contentWidth': contentWidth,
    'contentHeight': contentHeight,
  };
}

/// Interactive touch-action pass-through region exported from Chromium's
/// `cc::TouchActionRegion` (e.g. canvases, maps, sliders).
class BrowserHitRegion {
  const BrowserHitRegion({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.scrollNodeId = 0,
    this.passThrough = true,
  });

  final double x;
  final double y;
  final double width;
  final double height;
  final int scrollNodeId;
  final bool passThrough;

  factory BrowserHitRegion.fromJson(Map<String, Object?> json) =>
      BrowserHitRegion(
        x: (json['x'] as num?)?.toDouble() ?? 0,
        y: (json['y'] as num?)?.toDouble() ?? 0,
        width: (json['width'] as num?)?.toDouble() ?? 0,
        height: (json['height'] as num?)?.toDouble() ?? 0,
        scrollNodeId: (json['scrollNodeId'] as num?)?.toInt() ?? 0,
        passThrough: (json['passThrough'] as bool?) ?? true,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'scrollNodeId': scrollNodeId,
    'passThrough': passThrough,
  };
}

/// One draw quad inside a [BrowserSceneCommit], ordered back-to-front in
/// cropped viewport CSS coordinates.
class BrowserSceneQuad {
  const BrowserSceneQuad({
    required this.kind,
    this.tileId,
    this.color,
    this.scrollNodeId = 0,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.srcX,
    this.srcY,
    this.srcW,
    this.srcH,
    this.clipX,
    this.clipY,
    this.clipW,
    this.clipH,
    this.opacity,
  });

  /// `"tile"` or `"solid"`.
  final String kind;
  final String? tileId;
  final int? color;
  final int scrollNodeId;
  final double x;
  final double y;
  final double width;
  final double height;
  final double? srcX;
  final double? srcY;
  final double? srcW;
  final double? srcH;
  final double? clipX;
  final double? clipY;
  final double? clipW;
  final double? clipH;
  final double? opacity;

  factory BrowserSceneQuad.fromJson(Map<String, Object?> json) =>
      BrowserSceneQuad(
        kind: (json['kind'] as String?) ?? 'tile',
        tileId: json['tileId'] as String?,
        color: (json['color'] as num?)?.toInt(),
        scrollNodeId: (json['scrollNodeId'] as num?)?.toInt() ?? 0,
        x: (json['x'] as num?)?.toDouble() ?? 0,
        y: (json['y'] as num?)?.toDouble() ?? 0,
        width: (json['width'] as num?)?.toDouble() ?? 0,
        height: (json['height'] as num?)?.toDouble() ?? 0,
        srcX: (json['srcX'] as num?)?.toDouble(),
        srcY: (json['srcY'] as num?)?.toDouble(),
        srcW: (json['srcW'] as num?)?.toDouble(),
        srcH: (json['srcH'] as num?)?.toDouble(),
        clipX: (json['clipX'] as num?)?.toDouble(),
        clipY: (json['clipY'] as num?)?.toDouble(),
        clipW: (json['clipW'] as num?)?.toDouble(),
        clipH: (json['clipH'] as num?)?.toDouble(),
        opacity: (json['opacity'] as num?)?.toDouble(),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    if (tileId != null) 'tileId': tileId,
    if (color != null) 'color': color,
    'scrollNodeId': scrollNodeId,
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    if (srcX != null) 'srcX': srcX,
    if (srcY != null) 'srcY': srcY,
    if (srcW != null) 'srcW': srcW,
    if (srcH != null) 'srcH': srcH,
    if (clipX != null) 'clipX': clipX,
    if (clipY != null) 'clipY': clipY,
    if (clipW != null) 'clipW': clipW,
    if (clipH != null) 'clipH': clipH,
    if (opacity != null) 'opacity': opacity,
  };
}

/// Content-addressed encoded compositor tile uploaded via `browser.tile`.
class BrowserTile {
  const BrowserTile({
    required this.targetId,
    required this.tileId,
    required this.format,
    required this.width,
    required this.height,
    this.dpr = 1.0,
    required this.data,
  });

  final String targetId;
  final String tileId;

  /// Encoded image format: `"webp"`, `"jpeg"`, or `"png"`.
  final String format;

  /// Raster pixel width.
  final int width;

  /// Raster pixel height.
  final int height;

  /// Effective device scale factor at rasterization time.
  final double dpr;

  /// Base64-encoded image bytes.
  final String data;

  BrowserTile withTargetId(String nextTargetId) => BrowserTile(
    targetId: nextTargetId,
    tileId: tileId,
    format: format,
    width: width,
    height: height,
    dpr: dpr,
    data: data,
  );

  factory BrowserTile.fromJson(Map<String, Object?> json) => BrowserTile(
    targetId: json['targetId']! as String,
    tileId: json['tileId']! as String,
    format: (json['format'] as String?) ?? 'webp',
    width: (json['width']! as num).toInt(),
    height: (json['height']! as num).toInt(),
    dpr: (json['dpr'] as num?)?.toDouble() ?? 1.0,
    data: json['data']! as String,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'tileId': tileId,
    'format': format,
    'width': width,
    'height': height,
    'dpr': dpr,
    'data': data,
  };
}

/// Atomic compositor scene commit (`browser.scene`) referencing cached
/// [BrowserTile]s, `cc::ScrollTree` bounds, and `cc::TouchActionRegion`
/// pass-through hit regions.
class BrowserSceneCommit {
  const BrowserSceneCommit({
    required this.targetId,
    required this.seq,
    required this.viewportWidth,
    required this.viewportHeight,
    this.deviceScaleFactor = 1.0,
    this.pageScale = 1.0,
    this.backgroundColor = 0xFFFFFFFF,
    this.scrollNodes = const <BrowserScrollNode>[],
    this.hitRegions = const <BrowserHitRegion>[],
    this.quads = const <BrowserSceneQuad>[],
  });

  final String targetId;
  final int seq;
  final int viewportWidth;
  final int viewportHeight;
  final double deviceScaleFactor;
  final double pageScale;
  final int backgroundColor;
  final List<BrowserScrollNode> scrollNodes;
  final List<BrowserHitRegion> hitRegions;
  final List<BrowserSceneQuad> quads;

  BrowserScrollNode? get rootScrollNode {
    for (final BrowserScrollNode node in scrollNodes) {
      if (node.id == 0) return node;
    }
    return scrollNodes.isEmpty ? null : scrollNodes.first;
  }

  BrowserSceneCommit withTargetId(String nextTargetId) => BrowserSceneCommit(
    targetId: nextTargetId,
    seq: seq,
    viewportWidth: viewportWidth,
    viewportHeight: viewportHeight,
    deviceScaleFactor: deviceScaleFactor,
    pageScale: pageScale,
    backgroundColor: backgroundColor,
    scrollNodes: scrollNodes,
    hitRegions: hitRegions,
    quads: quads,
  );

  factory BrowserSceneCommit.fromJson(Map<String, Object?> json) =>
      BrowserSceneCommit(
        targetId: json['targetId']! as String,
        seq: (json['seq']! as num).toInt(),
        viewportWidth: (json['viewportWidth']! as num).toInt(),
        viewportHeight: (json['viewportHeight']! as num).toInt(),
        deviceScaleFactor: (json['deviceScaleFactor'] as num?)?.toDouble() ?? 1,
        pageScale: (json['pageScale'] as num?)?.toDouble() ?? 1,
        backgroundColor:
            (json['backgroundColor'] as num?)?.toInt() ?? 0xFFFFFFFF,
        scrollNodes:
            ((json['scrollNodes'] as List<Object?>?) ?? const <Object?>[])
                .map(
                  (Object? raw) => BrowserScrollNode.fromJson(
                    Map<String, Object?>.from(raw! as Map<Object?, Object?>),
                  ),
                )
                .toList(growable: false),
        hitRegions:
            ((json['hitRegions'] as List<Object?>?) ?? const <Object?>[])
                .map(
                  (Object? raw) => BrowserHitRegion.fromJson(
                    Map<String, Object?>.from(raw! as Map<Object?, Object?>),
                  ),
                )
                .toList(growable: false),
        quads: ((json['quads'] as List<Object?>?) ?? const <Object?>[])
            .map(
              (Object? raw) => BrowserSceneQuad.fromJson(
                Map<String, Object?>.from(raw! as Map<Object?, Object?>),
              ),
            )
            .toList(growable: false),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'targetId': targetId,
    'seq': seq,
    'viewportWidth': viewportWidth,
    'viewportHeight': viewportHeight,
    'deviceScaleFactor': deviceScaleFactor,
    'pageScale': pageScale,
    'backgroundColor': backgroundColor,
    'scrollNodes': <Map<String, Object?>>[
      for (final BrowserScrollNode node in scrollNodes) node.toJson(),
    ],
    'hitRegions': <Map<String, Object?>>[
      for (final BrowserHitRegion region in hitRegions) region.toJson(),
    ],
    'quads': <Map<String, Object?>>[
      for (final BrowserSceneQuad quad in quads) quad.toJson(),
    ],
  };
}
