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
    this.executable,
    this.profileId = kBrowserDefaultProfileId,
    this.cdpProxyUrl,
    this.tabs = const <BrowserTab>[],
    this.attention,
  });

  final bool available;
  final bool running;
  final String? executable;
  final String profileId;
  final String? cdpProxyUrl;
  final List<BrowserTab> tabs;
  final BrowserAttention? attention;

  factory BrowserStatus.fromJson(Map<String, Object?> json) => BrowserStatus(
    available: (json['available'] as bool?) ?? false,
    running: (json['running'] as bool?) ?? false,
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
