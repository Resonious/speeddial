/// Noise Protocol Framework (`Noise_NK_25519_ChaChaPoly_SHA256`) handshake and
/// transport framing for SpeedDial's anonymous relay.
///
/// The client knows the daemon's static X25519 public key out-of-band (from the
/// daemon's QR code or copyable relay ID) and has no static key of its own:
///
/// ```
/// <- s           (pre-message: daemon static key known to client)
/// ...
/// -> e, es       (client ephemeral + DH(e, rs) authenticates client knowledge
///                 of rs and encrypts payload to daemon)
/// <- e, ee       (daemon ephemeral + DH(e, re) provides forward secrecy and
///                 proves daemon identity)
/// ```
///
/// Because `roomId = SHA-256("speeddial-relay-room-v1:" || rs)`, the relay
/// server never learns `rs`, cannot impersonate the daemon, cannot complete a
/// client handshake, and never sees plaintext JSON-RPC frames.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'noise_compression.dart';

export 'noise_compression.dart' show noiseCompressionSupported;

/// Noise protocol name (32 ASCII bytes; initializes `h` directly per spec).
const String kNoiseProtocolName = 'Noise_NK_25519_ChaChaPoly_SHA256';

/// Domain-separation prologue bound into every SpeedDial relay handshake hash.
const String kSpeedDialRelayPrologue = 'speeddial-relay-v1';

/// Noise AEAD authentication tag length in bytes (Poly1305).
const int kNoiseTagLength = 16;

/// Curve25519 key length in bytes.
const int kNoiseKeyLength = 32;

/// Maximum Noise message size per Noise Protocol Framework Section 3.
const int kNoiseMaxMessageBytes = 65535;

/// Maximum payload bytes per Noise transport chunk (leaves room for 1-byte
/// chunk flag + 16-byte Poly1305 tag within [kNoiseMaxMessageBytes]).
const int kNoiseMaxChunkPlaintextBytes = 65000;

/// Maximum reassembled logical text frame size (64 MiB).
const int kNoiseMaxFrameBytes = 64 * 1024 * 1024;

/// Minimum UTF-8 frame size (bytes) before [NoiseTransport] attempts zlib
/// compression. Small frames stay uncompressed to avoid header/CPU overhead.
const int kNoiseCompressionMinBytes = 512;

/// Prefix for SpeedDial relay capability payloads carried inside the Noise_NK
/// handshake messages. Legacy peers send an empty payload and ignore unknown
/// payloads, so capability negotiation degrades cleanly to uncompressed frames.
const String kNoiseRelayCapabilitiesPrefix = 'sd-caps:';

/// Capability token advertising frame-level RFC 1950 zlib compression inside
/// [NoiseTransport] (signaled by `_kFlagFinalZlib`).
const String kNoiseRelayCapZlib = 'zlib';

/// Encodes SpeedDial relay transport capabilities for a Noise handshake
/// payload. Returns an empty buffer when no optional capabilities are enabled
/// so the handshake matches legacy wire bytes.
Uint8List encodeNoiseRelayCapabilities({bool zlib = false}) {
  if (!zlib) return Uint8List(0);
  return Uint8List.fromList(
    utf8.encode('$kNoiseRelayCapabilitiesPrefix$kNoiseRelayCapZlib'),
  );
}

/// Parses SpeedDial relay transport capabilities from a Noise handshake
/// payload. Unknown tokens and non-capability payloads are ignored cleanly.
({bool zlib}) parseNoiseRelayCapabilities(List<int> payload) {
  if (payload.isEmpty) return (zlib: false);
  final String decoded;
  try {
    decoded = utf8.decode(payload);
  } on FormatException {
    return (zlib: false);
  }
  if (!decoded.startsWith(kNoiseRelayCapabilitiesPrefix)) {
    return (zlib: false);
  }
  final String rest = decoded.substring(kNoiseRelayCapabilitiesPrefix.length);
  bool hasZlib = false;
  for (final String token in rest.split(',')) {
    if (token.trim() == kNoiseRelayCapZlib) {
      hasZlib = true;
    }
  }
  return (zlib: hasZlib);
}

/// Maximum safe nonce value across both 64-bit Dart VM and 53-bit JS numbers.
const int _kMaxNonce = 0x001fffffffffffff; // 2^53 - 1

const int _kFlagContinuation = 0x00;
const int _kFlagFinal = 0x01;
const int _kFlagKeepalive = 0x02;
const int _kFlagFinalZlib = 0x03;

const DartX25519 _x25519 = DartX25519();
const DartChacha20 _chachaPoly = DartChacha20.poly1305Aead();
const DartSha256 _sha256 = DartSha256();
final DartHmac _hmacSha256 = DartHmac(_sha256);

final Uint8List _x25519Basepoint = Uint8List(32)..[0] = 9;
final Uint8List _emptyBytes = Uint8List(0);

/// Thrown when a Noise handshake, key, or encrypted frame is invalid.
class NoiseException implements Exception {
  const NoiseException(this.message);

  final String message;

  @override
  String toString() => 'NoiseException: $message';
}

/// An X25519 key pair for Noise static or ephemeral keys.
class NoiseKeyPair {
  NoiseKeyPair._({
    required Uint8List privateKey,
    required Uint8List publicKey,
  }) : _privateKey = Uint8List.fromList(privateKey),
       _publicKey = Uint8List.fromList(publicKey);

  /// Generates a fresh cryptographically random X25519 key pair.
  factory NoiseKeyPair.generate([Random? random]) {
    final Random rng = random ?? Random.secure();
    final Uint8List seed = Uint8List(kNoiseKeyLength);
    for (int i = 0; i < seed.length; i++) {
      seed[i] = rng.nextInt(256);
    }
    return NoiseKeyPair.fromPrivateKey(seed);
  }

  /// Derives the X25519 key pair from a 32-byte private key seed.
  factory NoiseKeyPair.fromPrivateKey(List<int> privateKey) {
    if (privateKey.length != kNoiseKeyLength) {
      throw NoiseException(
        'X25519 private key must be $kNoiseKeyLength bytes',
      );
    }
    final Uint8List clamped = DartX25519.modifiedPrivateKeyBytes(privateKey);
    final Uint8List pub = _x25519ScalarMult(clamped, _x25519Basepoint);
    return NoiseKeyPair._(privateKey: clamped, publicKey: pub);
  }

  final Uint8List _privateKey;
  final Uint8List _publicKey;

  /// Copy of the 32-byte clamped private key.
  Uint8List get privateKey => Uint8List.fromList(_privateKey);

  /// Copy of the 32-byte public key.
  Uint8List get publicKey => Uint8List.fromList(_publicKey);
}

/// Noise CipherState (ChaChaPoly with 64-bit monotonic little-endian nonce).
class NoiseCipherState {
  NoiseCipherState([Uint8List? key]) {
    if (key != null) initializeKey(key);
  }

  SecretKeyData? _key;
  int _nonce = 0;

  bool get hasKey => _key != null;

  int get nonce => _nonce;

  void initializeKey(Uint8List key) {
    if (key.length != kNoiseKeyLength) {
      throw NoiseException('Cipher key must be $kNoiseKeyLength bytes');
    }
    _key = SecretKeyData(Uint8List.fromList(key));
    _nonce = 0;
  }

  /// Encrypts [plaintext] with [associatedData] and increments the nonce.
  /// Returns `ciphertext || mac` (length `plaintext.length + 16`).
  Uint8List encryptWithAd(List<int> associatedData, List<int> plaintext) {
    final SecretKeyData? key = _key;
    if (key == null) return Uint8List.fromList(plaintext);
    if (_nonce >= _kMaxNonce) {
      throw const NoiseException('Noise cipher nonce exhausted');
    }
    final Uint8List nonceBytes = _encodeNoiseNonce(_nonce++);
    final SecretBox box = _chachaPoly.encryptSync(
      plaintext,
      secretKey: key,
      nonce: nonceBytes,
      aad: associatedData,
    );
    final Uint8List out = Uint8List(
      box.cipherText.length + box.mac.bytes.length,
    );
    out.setRange(0, box.cipherText.length, box.cipherText);
    out.setRange(box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Decrypts `ciphertext || mac` with [associatedData] and increments the nonce
  /// only after authentication succeeds.
  Uint8List decryptWithAd(List<int> associatedData, List<int> ciphertext) {
    final SecretKeyData? key = _key;
    if (key == null) return Uint8List.fromList(ciphertext);
    if (_nonce >= _kMaxNonce) {
      throw const NoiseException('Noise cipher nonce exhausted');
    }
    if (ciphertext.length < kNoiseTagLength) {
      throw const NoiseException('Ciphertext shorter than AEAD tag');
    }
    final int bodyLen = ciphertext.length - kNoiseTagLength;
    final Uint8List nonceBytes = _encodeNoiseNonce(_nonce);
    final SecretBox box = SecretBox(
      ciphertext.sublist(0, bodyLen),
      nonce: nonceBytes,
      mac: Mac(ciphertext.sublist(bodyLen)),
    );
    try {
      final List<int> plain = _chachaPoly.decryptSync(
        box,
        secretKey: key,
        aad: associatedData,
      );
      _nonce++;
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw const NoiseException('Noise AEAD authentication failed');
    }
  }
}

/// Noise SymmetricState for `SHA256` + `ChaChaPoly`.
class NoiseSymmetricState {
  NoiseSymmetricState(String protocolName) {
    final Uint8List nameBytes = Uint8List.fromList(utf8.encode(protocolName));
    if (nameBytes.length <= 32) {
      _h = Uint8List(32)..setRange(0, nameBytes.length, nameBytes);
    } else {
      _h = _sha256Hash(nameBytes);
    }
    _ck = Uint8List.fromList(_h);
  }

  final NoiseCipherState _cipher = NoiseCipherState();
  late Uint8List _ck;
  late Uint8List _h;

  Uint8List get handshakeHash => Uint8List.fromList(_h);

  void mixKey(Uint8List inputKeyMaterial) {
    final (Uint8List ck, Uint8List tempK) = _hkdf2(_ck, inputKeyMaterial);
    _ck = ck;
    _cipher.initializeKey(tempK);
  }

  void mixHash(List<int> data) {
    final Uint8List combined = Uint8List(_h.length + data.length);
    combined.setRange(0, _h.length, _h);
    combined.setRange(_h.length, combined.length, data);
    _h = _sha256Hash(combined);
  }

  Uint8List encryptAndHash(List<int> plaintext) {
    final Uint8List ciphertext = _cipher.encryptWithAd(_h, plaintext);
    mixHash(ciphertext);
    return ciphertext;
  }

  Uint8List decryptAndHash(List<int> ciphertext) {
    final Uint8List plaintext = _cipher.decryptWithAd(_h, ciphertext);
    mixHash(ciphertext);
    return plaintext;
  }

  (NoiseCipherState, NoiseCipherState) split() {
    final (Uint8List tempK1, Uint8List tempK2) = _hkdf2(_ck, _emptyBytes);
    return (NoiseCipherState(tempK1), NoiseCipherState(tempK2));
  }
}

/// Initiator (SpeedDial app) side of a `Noise_NK_25519_ChaChaPoly_SHA256`
/// handshake.
class NoiseNkInitiator {
  NoiseNkInitiator({
    required List<int> remoteStaticPublicKey,
    List<int>? prologue,
    NoiseKeyPair? ephemeralKeyPair,
  }) : _remoteStaticPublicKey = Uint8List.fromList(remoteStaticPublicKey),
       _ephemeralOverride = ephemeralKeyPair,
       _symmetric = NoiseSymmetricState(kNoiseProtocolName) {
    if (_remoteStaticPublicKey.length != kNoiseKeyLength) {
      throw NoiseException(
        'Remote static public key must be $kNoiseKeyLength bytes',
      );
    }
    _symmetric.mixHash(prologue ?? utf8.encode(kSpeedDialRelayPrologue));
    // Pre-message: <- s
    _symmetric.mixHash(_remoteStaticPublicKey);
  }

  final Uint8List _remoteStaticPublicKey;
  final NoiseKeyPair? _ephemeralOverride;
  final NoiseSymmetricState _symmetric;
  NoiseKeyPair? _ephemeral;
  bool _sentMsg1 = false;
  bool _completed = false;

  /// Generates handshake message 1 (`-> e, es`).
  Uint8List writeMessage1([List<int> payload = const <int>[]]) {
    if (_sentMsg1) {
      throw const NoiseException('Handshake message 1 already sent');
    }
    _sentMsg1 = true;
    final NoiseKeyPair e = _ephemeralOverride ?? NoiseKeyPair.generate();
    _ephemeral = e;
    final Uint8List ePub = e.publicKey;
    _symmetric.mixHash(ePub);
    final Uint8List es = _dh(e.privateKey, _remoteStaticPublicKey);
    _symmetric.mixKey(es);
    final Uint8List encryptedPayload = _symmetric.encryptAndHash(payload);
    final Uint8List out = Uint8List(ePub.length + encryptedPayload.length);
    out.setRange(0, ePub.length, ePub);
    out.setRange(ePub.length, out.length, encryptedPayload);
    if (out.length > kNoiseMaxMessageBytes) {
      throw const NoiseException('Handshake message 1 exceeds Noise max size');
    }
    return out;
  }

  /// Processes handshake message 2 (`<- e, ee`) and returns the decrypted
  /// payload plus the ready [NoiseTransport].
  ({Uint8List payload, NoiseTransport transport}) readMessage2(
    List<int> message,
  ) {
    if (!_sentMsg1 || _completed) {
      throw const NoiseException('Invalid handshake state for message 2');
    }
    if (message.length < kNoiseKeyLength + kNoiseTagLength ||
        message.length > kNoiseMaxMessageBytes) {
      throw const NoiseException('Invalid handshake message 2 length');
    }
    final Uint8List re = Uint8List.fromList(message.sublist(0, kNoiseKeyLength));
    _symmetric.mixHash(re);
    final Uint8List ee = _dh(_ephemeral!.privateKey, re);
    _symmetric.mixKey(ee);
    final Uint8List payload = _symmetric.decryptAndHash(
      message.sublist(kNoiseKeyLength),
    );
    _completed = true;
    final (NoiseCipherState sendCipher, NoiseCipherState recvCipher) =
        _symmetric.split();
    return (
      payload: payload,
      transport: NoiseTransport(
        sendCipher: sendCipher,
        recvCipher: recvCipher,
        handshakeHash: _symmetric.handshakeHash,
      ),
    );
  }
}

/// Responder (SpeedDial daemon) side of a `Noise_NK_25519_ChaChaPoly_SHA256`
/// handshake.
class NoiseNkResponder {
  NoiseNkResponder({
    required NoiseKeyPair localStaticKeyPair,
    List<int>? prologue,
    NoiseKeyPair? ephemeralKeyPair,
  }) : _localStatic = localStaticKeyPair,
       _ephemeralOverride = ephemeralKeyPair,
       _symmetric = NoiseSymmetricState(kNoiseProtocolName) {
    _symmetric.mixHash(prologue ?? utf8.encode(kSpeedDialRelayPrologue));
    // Pre-message: <- s
    _symmetric.mixHash(_localStatic.publicKey);
  }

  final NoiseKeyPair _localStatic;
  final NoiseKeyPair? _ephemeralOverride;
  final NoiseSymmetricState _symmetric;
  Uint8List? _remoteEphemeral;
  bool _readMsg1 = false;
  bool _completed = false;

  /// Verifies and decrypts handshake message 1 (`-> e, es`). Throws
  /// [NoiseException] immediately if the initiator does not know the daemon's
  /// static public key.
  Uint8List readMessage1(List<int> message) {
    if (_readMsg1) {
      throw const NoiseException('Handshake message 1 already read');
    }
    if (message.length < kNoiseKeyLength + kNoiseTagLength ||
        message.length > kNoiseMaxMessageBytes) {
      throw const NoiseException('Invalid handshake message 1 length');
    }
    final Uint8List re = Uint8List.fromList(message.sublist(0, kNoiseKeyLength));
    _symmetric.mixHash(re);
    final Uint8List es = _dh(_localStatic.privateKey, re);
    _symmetric.mixKey(es);
    final Uint8List payload = _symmetric.decryptAndHash(
      message.sublist(kNoiseKeyLength),
    );
    _remoteEphemeral = re;
    _readMsg1 = true;
    return payload;
  }

  /// Generates handshake message 2 (`<- e, ee`) and returns it along with the
  /// ready [NoiseTransport].
  ({Uint8List message, NoiseTransport transport}) writeMessage2([
    List<int> payload = const <int>[],
  ]) {
    if (!_readMsg1 || _completed) {
      throw const NoiseException('Invalid handshake state for message 2');
    }
    final NoiseKeyPair e = _ephemeralOverride ?? NoiseKeyPair.generate();
    final Uint8List ePub = e.publicKey;
    _symmetric.mixHash(ePub);
    final Uint8List ee = _dh(e.privateKey, _remoteEphemeral!);
    _symmetric.mixKey(ee);
    final Uint8List encryptedPayload = _symmetric.encryptAndHash(payload);
    final Uint8List out = Uint8List(ePub.length + encryptedPayload.length);
    out.setRange(0, ePub.length, ePub);
    out.setRange(ePub.length, out.length, encryptedPayload);
    if (out.length > kNoiseMaxMessageBytes) {
      throw const NoiseException('Handshake message 2 exceeds Noise max size');
    }
    _completed = true;
    final (NoiseCipherState recvCipher, NoiseCipherState sendCipher) =
        _symmetric.split();
    return (
      message: out,
      transport: NoiseTransport(
        sendCipher: sendCipher,
        recvCipher: recvCipher,
        handshakeHash: _symmetric.handshakeHash,
      ),
    );
  }
}

/// Encrypted bidirectional text-frame transport built over a completed Noise
/// session. Splits large JSON-RPC frames across Noise messages so every packet
/// stays strictly within the Noise 65,535-byte message limit.
class NoiseTransport {
  NoiseTransport({
    required NoiseCipherState sendCipher,
    required NoiseCipherState recvCipher,
    required Uint8List handshakeHash,
    this.maxFrameBytes = kNoiseMaxFrameBytes,
    this.compressionEnabled = false,
  }) : _sendCipher = sendCipher, // ignore: prefer_initializing_formals
       _recvCipher = recvCipher, // ignore: prefer_initializing_formals
       handshakeHash = Uint8List.fromList(handshakeHash);

  final NoiseCipherState _sendCipher;
  final NoiseCipherState _recvCipher;

  /// Final 32-byte Noise handshake hash (`h`) binding both peers to the same
  /// session transcript.
  final Uint8List handshakeHash;

  /// Maximum allowed reassembled UTF-8 frame size.
  final int maxFrameBytes;

  /// Whether RFC 1950 zlib compression was negotiated for this transport.
  /// When true on a runtime with [noiseCompressionSupported], outgoing frames
  /// >= [kNoiseCompressionMinBytes] that shrink under zlib are compressed
  /// before chunking and encryption, and inbound `_kFlagFinalZlib` frames are
  /// accepted.
  bool compressionEnabled;

  final BytesBuilder _reassembly = BytesBuilder(copy: false);

  /// Encrypts one UTF-8 JSON-RPC text frame into one or more Noise transport
  /// packets, each <= [kNoiseMaxMessageBytes].
  ///
  /// Pass [compress] = `false` for payloads that are already entropy-coded
  /// (such as base64 JPEG/WebP screencast frames) to skip wasted zlib CPU.
  List<Uint8List> encryptTextFrame(String text, {bool compress = true}) {
    final Uint8List utf8Bytes = Uint8List.fromList(utf8.encode(text));
    if (utf8Bytes.length > maxFrameBytes) {
      throw NoiseException(
        'Frame length ${utf8Bytes.length} exceeds max $maxFrameBytes bytes',
      );
    }
    if (utf8Bytes.isEmpty) {
      return <Uint8List>[
        _sendCipher.encryptWithAd(_emptyBytes, const <int>[_kFlagFinal]),
      ];
    }
    Uint8List wireBytes = utf8Bytes;
    int finalFlag = _kFlagFinal;
    if (compress &&
        compressionEnabled &&
        noiseCompressionSupported &&
        utf8Bytes.length >= kNoiseCompressionMinBytes) {
      final Uint8List compressed = compressNoisePayload(utf8Bytes);
      if (compressed.length < utf8Bytes.length) {
        wireBytes = compressed;
        finalFlag = _kFlagFinalZlib;
      }
    }
    final List<Uint8List> packets = <Uint8List>[];
    int offset = 0;
    while (offset < wireBytes.length) {
      final int end = min(
        offset + kNoiseMaxChunkPlaintextBytes,
        wireBytes.length,
      );
      final bool isFinal = end == wireBytes.length;
      final Uint8List chunk = Uint8List(1 + (end - offset));
      chunk[0] = isFinal ? finalFlag : _kFlagContinuation;
      chunk.setRange(1, chunk.length, wireBytes, offset);
      packets.add(_sendCipher.encryptWithAd(_emptyBytes, chunk));
      offset = end;
    }
    return packets;
  }

  /// Encrypts an end-to-end keepalive packet (ignored by [decryptPacket]).
  Uint8List encryptKeepalive() =>
      _sendCipher.encryptWithAd(_emptyBytes, const <int>[_kFlagKeepalive]);

  /// Decrypts one inbound Noise transport packet. Returns the reassembled UTF-8
  /// JSON-RPC frame when a final chunk arrives, or `null` for continuation
  /// chunks and keepalives.
  String? decryptPacket(List<int> packet) {
    if (packet.length > kNoiseMaxMessageBytes) {
      throw const NoiseException('Transport packet exceeds Noise max size');
    }
    final Uint8List plain = _recvCipher.decryptWithAd(_emptyBytes, packet);
    if (plain.isEmpty) {
      throw const NoiseException('Empty transport payload');
    }
    final int flag = plain[0];
    if (flag == _kFlagKeepalive) {
      return null;
    }
    if (flag != _kFlagContinuation &&
        flag != _kFlagFinal &&
        flag != _kFlagFinalZlib) {
      throw NoiseException('Unknown transport chunk flag: $flag');
    }
    if (flag == _kFlagFinalZlib &&
        (!compressionEnabled || !noiseCompressionSupported)) {
      _reassembly.clear();
      throw const NoiseException(
        'Compressed transport frame received without negotiated compression',
      );
    }
    final int payloadLen = plain.length - 1;
    if (_reassembly.length + payloadLen > maxFrameBytes) {
      _reassembly.clear();
      throw NoiseException('Reassembled frame exceeds max $maxFrameBytes bytes');
    }
    if (payloadLen > 0) {
      _reassembly.add(Uint8List.sublistView(plain, 1));
    }
    if (flag == _kFlagContinuation) {
      return null;
    }
    Uint8List complete = _reassembly.takeBytes();
    if (flag == _kFlagFinalZlib) {
      try {
        complete = decompressNoisePayload(complete, maxBytes: maxFrameBytes);
      } on FormatException catch (error) {
        throw NoiseException('Invalid compressed frame: ${error.message}');
      }
    }
    try {
      return utf8.decode(complete);
    } on FormatException catch (error) {
      throw NoiseException('Invalid UTF-8 frame: ${error.message}');
    }
  }
}

/// Computes SHA-256 synchronously.
Uint8List noiseSha256(List<int> data) => _sha256Hash(data);

Uint8List _sha256Hash(List<int> data) =>
    Uint8List.fromList(_sha256.hashSync(data).bytes);

Uint8List _hmac(Uint8List key, List<int> data) {
  final Mac mac = _hmacSha256.calculateMacSync(
    data,
    secretKeyData: SecretKeyData(key),
    nonce: _emptyBytes,
  );
  return Uint8List.fromList(mac.bytes);
}

(Uint8List, Uint8List) _hkdf2(Uint8List chainingKey, Uint8List ikm) {
  final Uint8List tempKey = _hmac(chainingKey, ikm);
  final Uint8List out1 = _hmac(tempKey, const <int>[0x01]);
  final Uint8List out2Input = Uint8List(out1.length + 1)
    ..setRange(0, out1.length, out1)
    ..[out1.length] = 0x02;
  final Uint8List out2 = _hmac(tempKey, out2Input);
  return (out1, out2);
}

Uint8List _encodeNoiseNonce(int nonce) {
  final Uint8List out = Uint8List(12);
  final int lo = nonce & 0xffffffff;
  final int hi = nonce ~/ 0x100000000;
  out[4] = lo & 0xff;
  out[5] = (lo >> 8) & 0xff;
  out[6] = (lo >> 16) & 0xff;
  out[7] = (lo >> 24) & 0xff;
  out[8] = hi & 0xff;
  out[9] = (hi >> 8) & 0xff;
  out[10] = (hi >> 16) & 0xff;
  out[11] = (hi >> 24) & 0xff;
  return out;
}

Uint8List _x25519ScalarMult(Uint8List privateKey, Uint8List publicKey) {
  final SimpleKeyPairData keyPairData = SimpleKeyPairData(
    privateKey,
    publicKey: SimplePublicKey(_x25519Basepoint, type: KeyPairType.x25519),
    type: KeyPairType.x25519,
  );
  final SecretKey shared = _x25519.sharedSecretSync(
    keyPairData: keyPairData,
    remotePublicKey: SimplePublicKey(publicKey, type: KeyPairType.x25519),
  );
  final List<int> bytes = (shared as SecretKeyData).bytes;
  return Uint8List.fromList(bytes);
}

Uint8List _dh(Uint8List privateKey, Uint8List remotePublicKey) {
  final Uint8List shared = _x25519ScalarMult(privateKey, remotePublicKey);
  int acc = 0;
  for (final int b in shared) {
    acc |= b;
  }
  if (acc == 0) {
    throw const NoiseException('Rejected low-order X25519 public key');
  }
  return shared;
}
