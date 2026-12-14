/// Anonymous relay addressing, pairing URI parsing, and binary multiplexing
/// frame codec shared by the SpeedDial daemon and UI clients.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'noise_nk.dart';

/// Default anonymous relay endpoint hosted on the SpeedDial Cloudflare Worker.
const String kDefaultRelayUrl = 'wss://speeddial.sh/api/relay/v1';

/// Canonical URL scheme stored in app endpoints for relayed daemons.
const String kRelayEndpointScheme = 'speeddial+relay';

/// Human-friendly prefix for compact copyable relay IDs using the default relay.
const String kRelayIdPrefix = 'sd1_';

/// HTTP header carrying the daemon's derived host proof to the relay room.
const String kRelayHostHeader = 'x-speeddial-relay-host';

/// Custom WebSocket close codes emitted by the Cloudflare RelayRoom DO.
const int kRelayCloseDaemonOffline = 4404;
const int kRelayCloseRejected = 4403;
const int kRelayCloseRoomFull = 4429;
const int kRelayCloseReplaced = 4409;

/// Binary multiplexing frame types on the Daemon <-> RelayRoom WebSocket.
abstract final class RelayMuxType {
  /// DO -> Daemon: a new app client connected with `connId`.
  static const int clientOpen = 0x01;

  /// Bidirectional: opaque Noise bytes for `connId`.
  static const int clientData = 0x02;

  /// Bidirectional: client disconnected (DO -> Daemon) or rejected/closed
  /// (Daemon -> DO).
  static const int clientClose = 0x03;

  /// Bidirectional: keepalive ping.
  static const int ping = 0x04;

  /// Bidirectional: keepalive pong.
  static const int pong = 0x05;

  /// DO -> Daemon: daemon registration acknowledged.
  static const int daemonReady = 0x06;
}

/// Fixed 5-byte multiplexing header length: `[type(1), connId(4 BE)]`.
const int kRelayMuxHeaderLength = 5;

/// Parsed daemon relay address: the daemon's 32-byte Noise static public key
/// plus the relay base WebSocket URL.
class RelayAddress {
  RelayAddress({required List<int> publicKey, Uri? relayUrl})
    : _publicKey = Uint8List.fromList(publicKey),
      relayUrl = _normalizeRelayBaseUrl(
        relayUrl ?? Uri.parse(kDefaultRelayUrl),
      ) {
    if (_publicKey.length != kNoiseKeyLength) {
      throw ArgumentError.value(
        publicKey.length,
        'publicKey',
        'Relay public key must be $kNoiseKeyLength bytes',
      );
    }
  }

  final Uint8List _publicKey;

  /// Relay base WebSocket URL (e.g. `wss://speeddial.sh/api/relay/v1`),
  /// without trailing slash or room ID.
  final Uri relayUrl;

  /// Copy of the daemon's 32-byte X25519 static public key.
  Uint8List get publicKey => Uint8List.fromList(_publicKey);

  /// Unpadded base64url encoding of [publicKey] (43 chars).
  String get publicKeyBase64 => _base64UrlNoPad(_publicKey);

  /// One-way rendezvous room ID sent to the relay server.
  ///
  /// `roomId = base64url(SHA-256("speeddial-relay-room-v1:" || publicKey))`.
  /// The relay server sees only [roomId] and can never recover [publicKey].
  String get roomId => deriveRelayRoomId(_publicKey);

  /// True when targeting [kDefaultRelayUrl].
  bool get usesDefaultRelay => relayUrl.toString() == kDefaultRelayUrl;

  /// Compact copyable ID for pasting into the SpeedDial app.
  ///
  /// Uses `sd1_<pubKey>` for the default relay, or the full
  /// `speeddial://relay?k=...&r=...` URI when using a custom relay URL.
  String get copyableId => usesDefaultRelay
      ? '$kRelayIdPrefix$publicKeyBase64'
      : toPairingUri().toString();

  /// Abbreviated identifier for compact UI subtitles (e.g. `sd1_AbCd…WxYz`).
  String get shortId {
    final String key = publicKeyBase64;
    return '$kRelayIdPrefix${key.substring(0, 6)}…${key.substring(key.length - 4)}';
  }

  /// Human-readable subtitle for daemon tiles and cards.
  String get displayLabel => usesDefaultRelay
      ? 'Relay · $shortId'
      : 'Relay (${relayUrl.host}) · $shortId';

  /// Canonical endpoint URI stored in `DaemonEndpoint.url`.
  ///
  /// The base64url public key lives in the case-sensitive path segment (never
  /// the host, which RFC 3986 lowercases).
  ///
  /// Example (default relay): `speeddial+relay://v1/<pubKey>`
  /// Example (custom relay): `speeddial+relay://v1/<pubKey>?relay=wss%3A%2F%2F...`
  Uri toEndpointUri() => Uri(
    scheme: kRelayEndpointScheme,
    host: 'v1',
    path: '/$publicKeyBase64',
    queryParameters: usesDefaultRelay
        ? null
        : <String, String>{'relay': relayUrl.toString()},
  );

  /// Deep-link / QR-code pairing URI (`speeddial://relay?k=...`).
  Uri toPairingUri({String? name, String? token}) {
    final Map<String, String> params = <String, String>{'k': publicKeyBase64};
    if (!usesDefaultRelay) params['r'] = relayUrl.toString();
    final String cleanName = (name ?? '').trim();
    if (cleanName.isNotEmpty) params['n'] = cleanName;
    final String cleanToken = (token ?? '').trim();
    if (cleanToken.isNotEmpty) params['t'] = cleanToken;
    return Uri(scheme: 'speeddial', host: 'relay', queryParameters: params);
  }

  /// WebSocket URL the Flutter app connects to on the relay server.
  Uri clientWebSocketUri() => _roomWebSocketUri('client');

  /// WebSocket URL the daemon connects to on the relay server.
  Uri daemonWebSocketUri() => _roomWebSocketUri('daemon');

  Uri _roomWebSocketUri(String role) {
    final String basePath = relayUrl.path.endsWith('/')
        ? relayUrl.path.substring(0, relayUrl.path.length - 1)
        : relayUrl.path;
    return relayUrl.replace(
      path: '$basePath/$roomId',
      queryParameters: <String, String>{'role': role},
    );
  }

  /// Validates and normalizes a relay base WebSocket URL (`ws://` or `wss://`).
  static Uri parseRelayBaseUrl(String raw) {
    final Uri? parsed = Uri.tryParse(raw.trim());
    if (parsed == null ||
        (parsed.scheme != 'wss' && parsed.scheme != 'ws') ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty ||
        parsed.hasQuery ||
        parsed.hasFragment) {
      throw const FormatException(
        'Relay URL must be an absolute ws:// or wss:// URL without '
        'credentials, query, or fragment.',
      );
    }
    return _normalizeRelayBaseUrl(parsed);
  }

  static Uri _normalizeRelayBaseUrl(Uri uri) {
    String path = uri.path;
    while (path.endsWith('/') && path.length > 1) {
      path = path.substring(0, path.length - 1);
    }
    if (path.isEmpty || path == '/') {
      path = '/api/relay/v1';
    }
    return uri.replace(path: path, query: null, fragment: null);
  }

  /// Returns true if [raw] is a stored `speeddial+relay://` endpoint URL.
  static bool isRelayEndpointUrl(String raw) =>
      raw.trim().toLowerCase().startsWith('$kRelayEndpointScheme://');

  /// Parses a compact `sd1_...` ID, `speeddial://relay?...` pairing URI, or
  /// stored `speeddial+relay://...` endpoint URI. Returns null if [raw] is not
  /// a valid relay address.
  static RelayAddress? tryParse(String raw) =>
      RelayPairingLink.tryParse(raw)?.address;

  /// Parses a stored `speeddial+relay://v1/<pubKey>` URI, throwing
  /// [FormatException] if invalid.
  static RelayAddress parseEndpointUri(Uri uri) {
    if (uri.scheme != kRelayEndpointScheme ||
        uri.host != 'v1' ||
        uri.pathSegments.length != 1) {
      throw FormatException('Invalid relay endpoint URI: $uri');
    }
    final Uint8List? key = _decodeKeyBase64(uri.pathSegments.single);
    if (key == null) {
      throw FormatException('Invalid relay public key in URI: $uri');
    }
    Uri? relayUrl;
    final String? rawRelay = uri.queryParameters['relay'];
    if (rawRelay != null && rawRelay.trim().isNotEmpty) {
      relayUrl = parseRelayBaseUrl(rawRelay);
    }
    return RelayAddress(publicKey: key, relayUrl: relayUrl);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! RelayAddress) return false;
    return publicKeyBase64 == other.publicKeyBase64 &&
        relayUrl == other.relayUrl;
  }

  @override
  int get hashCode => Object.hash(publicKeyBase64, relayUrl);

  @override
  String toString() => toEndpointUri().toString();
}

/// Parsed pairing link or pasted relay input carrying a [RelayAddress] plus
/// optional suggested daemon [name] and auth [token].
class RelayPairingLink {
  const RelayPairingLink({required this.address, this.name, this.token});

  final RelayAddress address;
  final String? name;
  final String? token;

  /// Parses any supported relay input:
  /// - `sd1_<base64url-pubkey>`
  /// - `speeddial://relay?k=<base64url-pubkey>[&r=<relayUrl>][&n=<name>][&t=<token>]`
  /// - `speeddial+relay://<base64url-pubkey>[?relay=<relayUrl>]`
  static RelayPairingLink? tryParse(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    // 1. Compact copyable ID: `sd1_<43-char base64url>`
    if (trimmed.startsWith(kRelayIdPrefix)) {
      final Uint8List? key = _decodeKeyBase64(
        trimmed.substring(kRelayIdPrefix.length),
      );
      if (key == null) return null;
      return RelayPairingLink(address: RelayAddress(publicKey: key));
    }

    // 2. Stored endpoint URI: `speeddial+relay://v1/<pubKey>[?relay=...]`
    final Uri? uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    if (uri.scheme == kRelayEndpointScheme) {
      try {
        return RelayPairingLink(address: RelayAddress.parseEndpointUri(uri));
      } on FormatException {
        return null;
      }
    }

    // 3. Deep-link / QR pairing URI: `speeddial://relay?k=...`
    return fromUri(uri);
  }

  /// Parses a `speeddial://relay?k=...` deep-link [Uri].
  static RelayPairingLink? fromUri(Uri uri) {
    if (uri.scheme != 'speeddial' ||
        uri.host != 'relay' ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    final String? rawKey = uri.queryParameters['k'];
    if (rawKey == null) return null;
    final Uint8List? key = _decodeKeyBase64(rawKey);
    if (key == null) return null;
    Uri? relayUrl;
    final String? rawRelay = uri.queryParameters['r'];
    if (rawRelay != null && rawRelay.trim().isNotEmpty) {
      try {
        relayUrl = RelayAddress.parseRelayBaseUrl(rawRelay);
      } on FormatException {
        return null;
      }
    }
    final String? rawName = uri.queryParameters['n']?.trim();
    final String? rawToken = uri.queryParameters['t']?.trim();
    return RelayPairingLink(
      address: RelayAddress(publicKey: key, relayUrl: relayUrl),
      name: (rawName == null || rawName.isEmpty) ? null : rawName,
      token: (rawToken == null || rawToken.isEmpty) ? null : rawToken,
    );
  }
}

/// Computes the anonymous relay rendezvous room ID from a daemon's 32-byte
/// Noise static public key.
String deriveRelayRoomId(List<int> publicKey) {
  if (publicKey.length != kNoiseKeyLength) {
    throw ArgumentError.value(
      publicKey.length,
      'publicKey',
      'Public key must be $kNoiseKeyLength bytes',
    );
  }
  final List<int> prefix = utf8.encode('speeddial-relay-room-v1:');
  final Uint8List input = Uint8List(prefix.length + publicKey.length)
    ..setRange(0, prefix.length, prefix)
    ..setRange(prefix.length, prefix.length + publicKey.length, publicKey);
  return _base64UrlNoPad(noiseSha256(input));
}

/// Computes the daemon-only host registration secret from its 32-byte Noise
/// static private key. Clients never receive the private key and therefore
/// cannot impersonate or displace the daemon in the relay room.
String deriveRelayHostSecret(List<int> privateKey) {
  if (privateKey.length != kNoiseKeyLength) {
    throw ArgumentError.value(
      privateKey.length,
      'privateKey',
      'Private key must be $kNoiseKeyLength bytes',
    );
  }
  final List<int> prefix = utf8.encode('speeddial-relay-host-v1:');
  final Uint8List input = Uint8List(prefix.length + privateKey.length)
    ..setRange(0, prefix.length, prefix)
    ..setRange(prefix.length, prefix.length + privateKey.length, privateKey);
  return _base64UrlNoPad(noiseSha256(input));
}

/// Encodes a 32-byte key as unpadded base64url.
String encodeRelayKeyBase64(List<int> bytes) => _base64UrlNoPad(bytes);

/// Decodes a 32-byte key from unpadded (or padded) base64url, or null if
/// malformed.
Uint8List? decodeRelayKeyBase64(String raw) => _decodeKeyBase64(raw);

/// Encodes a Daemon <-> RelayRoom binary multiplexing frame.
Uint8List encodeRelayMuxFrame(
  int type,
  int connId, [
  List<int> payload = const <int>[],
]) {
  final Uint8List out = Uint8List(kRelayMuxHeaderLength + payload.length);
  out[0] = type & 0xff;
  out[1] = (connId >> 24) & 0xff;
  out[2] = (connId >> 16) & 0xff;
  out[3] = (connId >> 8) & 0xff;
  out[4] = connId & 0xff;
  if (payload.isNotEmpty) {
    out.setRange(kRelayMuxHeaderLength, out.length, payload);
  }
  return out;
}

/// Decodes a Daemon <-> RelayRoom binary multiplexing frame.
/// Throws [FormatException] if shorter than [kRelayMuxHeaderLength].
({int type, int connId, Uint8List payload}) decodeRelayMuxFrame(
  List<int> bytes,
) {
  if (bytes.length < kRelayMuxHeaderLength) {
    throw const FormatException('Relay mux frame shorter than 5-byte header');
  }
  final Uint8List view = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final int type = view[0];
  final int connId =
      ((view[1] & 0xff) << 24) |
      ((view[2] & 0xff) << 16) |
      ((view[3] & 0xff) << 8) |
      (view[4] & 0xff);
  final Uint8List payload = Uint8List.sublistView(view, kRelayMuxHeaderLength);
  return (type: type, connId: connId, payload: payload);
}

String _base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

final RegExp _kBase64UrlKeyRe = RegExp(r'^[A-Za-z0-9_-]{43}=?$');

Uint8List? _decodeKeyBase64(String raw) {
  final String trimmed = raw.trim();
  if (!_kBase64UrlKeyRe.hasMatch(trimmed)) return null;
  try {
    final Uint8List decoded = base64Url.decode(base64Url.normalize(trimmed));
    return decoded.length == kNoiseKeyLength ? decoded : null;
  } on FormatException {
    return null;
  }
}
