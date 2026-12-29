import 'dart:convert';
import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

Uint8List _hexToBytes(String hex) {
  final Uint8List out = Uint8List(hex.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('Noise_NK_25519_ChaChaPoly_SHA256', () {
    test('completes 1-RTT handshake and agrees on handshake hash', () {
      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );

      final Uint8List msg1 = initiator.writeMessage1(utf8.encode('hello-1'));
      final Uint8List p1 = responder.readMessage1(msg1);
      expect(utf8.decode(p1), 'hello-1');

      final ({Uint8List message, NoiseTransport transport}) r2 = responder
          .writeMessage2(utf8.encode('hello-2'));
      final ({Uint8List payload, NoiseTransport transport}) i2 = initiator
          .readMessage2(r2.message);
      expect(utf8.decode(i2.payload), 'hello-2');

      expect(i2.transport.handshakeHash, equals(r2.transport.handshakeHash));
      expect(i2.transport.handshakeHash.length, 32);

      // Bidirectional transport round-trip.
      final List<Uint8List> c2d = i2.transport.encryptTextFrame(
        '{"jsonrpc":"2.0","id":1,"method":"daemon.info"}',
      );
      expect(c2d, hasLength(1));
      expect(
        r2.transport.decryptPacket(c2d.single),
        '{"jsonrpc":"2.0","id":1,"method":"daemon.info"}',
      );

      final List<Uint8List> d2c = r2.transport.encryptTextFrame(
        '{"jsonrpc":"2.0","id":1,"result":{"version":"0.1.0"}}',
      );
      expect(d2c, hasLength(1));
      expect(
        i2.transport.decryptPacket(d2c.single),
        '{"jsonrpc":"2.0","id":1,"result":{"version":"0.1.0"}}',
      );
    });

    test('matches deterministic Noise_NK vector (RFC 7748 keys)', () {
      // Deterministic seeds for reproducible handshake transcript verification.
      final NoiseKeyPair daemonStatic = NoiseKeyPair.fromPrivateKey(
        _hexToBytes(
          '4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893',
        ),
      );
      final NoiseKeyPair clientEphemeral = NoiseKeyPair.fromPrivateKey(
        _hexToBytes(
          '893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a',
        ),
      );
      final NoiseKeyPair daemonEphemeral = NoiseKeyPair.fromPrivateKey(
        _hexToBytes(
          'bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b',
        ),
      );

      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
        prologue: utf8.encode('Prologue123'),
        ephemeralKeyPair: clientEphemeral,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
        prologue: utf8.encode('Prologue123'),
        ephemeralKeyPair: daemonEphemeral,
      );

      final Uint8List msg1 = initiator.writeMessage1(utf8.encode('Ludwig'));
      expect(
        _bytesToHex(msg1),
        'ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944'
        '8134d00711fd0873c589d6aad3c57050efb2b785c27d',
      );
      expect(utf8.decode(responder.readMessage1(msg1)), 'Ludwig');
      final ({Uint8List message, NoiseTransport transport}) r2 = responder
          .writeMessage2(utf8.encode('van'));
      expect(
        _bytesToHex(r2.message),
        '95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843'
        'b5b57224a809b3de68362c4d63e7c37d7272f2',
      );
      final ({Uint8List payload, NoiseTransport transport}) i2 = initiator
          .readMessage2(r2.message);
      expect(utf8.decode(i2.payload), 'van');

      // Handshake hash matches OpenSSL/Node Noise_NK bit-for-bit.
      expect(
        _bytesToHex(i2.transport.handshakeHash),
        '5d8c06b0a8e1f4389d2d20fcc222c3f22cffeb76e7051828ad4ec24a5b9bad70',
      );
      expect(
        _bytesToHex(r2.transport.handshakeHash),
        '5d8c06b0a8e1f4389d2d20fcc222c3f22cffeb76e7051828ad4ec24a5b9bad70',
      );
      // Verify RFC 7748 public key derivation for daemon static key.
      expect(
        _bytesToHex(daemonStatic.publicKey),
        '31e0303fd6418d2f8c0e78b91f22e8caed0fbe48656dcf4767e4834f701b8f62',
      );
    });

    test('rejects wrong daemon public key immediately on message 1', () {
      final NoiseKeyPair realDaemon = NoiseKeyPair.generate();
      final NoiseKeyPair wrongDaemon = NoiseKeyPair.generate();

      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: wrongDaemon.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: realDaemon,
      );

      final Uint8List msg1 = initiator.writeMessage1();
      expect(() => responder.readMessage1(msg1), throwsA(isA<NoiseException>()));
    });

    test('rejects tampered handshake messages and low-order public keys', () {
      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );

      final Uint8List msg1 = initiator.writeMessage1();
      final Uint8List tampered = Uint8List.fromList(msg1)..[msg1.length - 1] ^= 1;
      expect(
        () => responder.readMessage1(tampered),
        throwsA(isA<NoiseException>()),
      );

      // All-zero X25519 public key yields all-zero shared secret -> rejected.
      final NoiseNkInitiator badInitiator = NoiseNkInitiator(
        remoteStaticPublicKey: Uint8List(32),
      );
      expect(badInitiator.writeMessage1, throwsA(isA<NoiseException>()));
    });

    test('chunks large JSON-RPC frames across <= 65535-byte Noise packets', () {
      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );

      responder.readMessage1(initiator.writeMessage1());
      final r2 = responder.writeMessage2();
      final i2 = initiator.readMessage2(r2.message);

      // 160 KiB UTF-8 frame (including multi-byte emojis).
      final String huge = '${'A' * 70000}🔥${'B' * 90000}';
      final Uint8List keepalive = i2.transport.encryptKeepalive();
      final List<Uint8List> packets = i2.transport.encryptTextFrame(huge);
      expect(packets.length, greaterThanOrEqualTo(3));
      for (final Uint8List packet in packets) {
        expect(packet.length, lessThanOrEqualTo(kNoiseMaxMessageBytes));
      }

      // Keepalive packet is ignored cleanly in order before the chunked frame.
      expect(r2.transport.decryptPacket(keepalive), isNull);
      expect(r2.transport.decryptPacket(packets[0]), isNull);
      expect(r2.transport.decryptPacket(packets[1]), isNull);
      expect(r2.transport.decryptPacket(packets[2]), equals(huge));

      // Empty frame round-trip.
      final List<Uint8List> emptyPackets = r2.transport.encryptTextFrame('');
      expect(i2.transport.decryptPacket(emptyPackets.single), '');
    });

    test('rejects tampered or replayed transport packets', () {
      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );

      responder.readMessage1(initiator.writeMessage1());
      final r2 = responder.writeMessage2();
      final i2 = initiator.readMessage2(r2.message);

      final Uint8List pkt1 = i2.transport.encryptTextFrame('first').single;
      final Uint8List pkt2 = i2.transport.encryptTextFrame('second').single;

      // Tampering fails authentication.
      final Uint8List bad = Uint8List.fromList(pkt1)..[0] ^= 0xff;
      expect(() => r2.transport.decryptPacket(bad), throwsA(isA<NoiseException>()));

      // Nonce did not advance on failure, so authentic pkt1 still succeeds.
      expect(r2.transport.decryptPacket(pkt1), 'first');

      // Replaying pkt1 fails because nonce advanced.
      expect(() => r2.transport.decryptPacket(pkt1), throwsA(isA<NoiseException>()));

      // Authentic pkt2 succeeds next.
      expect(r2.transport.decryptPacket(pkt2), 'second');
    });

    test('negotiates zlib compression and shrinks large frames', () {
      expect(noiseCompressionSupported, isTrue);
      expect(parseNoiseRelayCapabilities(const <int>[]).zlib, isFalse);
      expect(
        parseNoiseRelayCapabilities(utf8.encode('unrelated')).zlib,
        isFalse,
      );
      expect(
        parseNoiseRelayCapabilities(
          encodeNoiseRelayCapabilities(zlib: true),
        ).zlib,
        isTrue,
      );
      expect(
        parseNoiseRelayCapabilities(utf8.encode('sd-caps:future, zlib')).zlib,
        isTrue,
      );

      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );

      final Uint8List msg1 = initiator.writeMessage1(
        encodeNoiseRelayCapabilities(zlib: true),
      );
      final Uint8List clientCaps = responder.readMessage1(msg1);
      final bool useZlib = parseNoiseRelayCapabilities(clientCaps).zlib;
      expect(useZlib, isTrue);

      final r2 = responder.writeMessage2(
        encodeNoiseRelayCapabilities(zlib: useZlib),
      );
      r2.transport.compressionEnabled = useZlib;
      final i2 = initiator.readMessage2(r2.message);
      i2.transport.compressionEnabled =
          parseNoiseRelayCapabilities(i2.payload).zlib;
      expect(i2.transport.compressionEnabled, isTrue);

      // Large compressible JSON frame collapses from 4 chunks into 1 small packet.
      final String hugeJson =
          '{"events":[${List<String>.filled(2500, '{"type":"agentMessageChunk","text":"hello world ","messageId":"m1"}').join(',')}]}';
      expect(hugeJson.length, greaterThan(150000));
      final List<Uint8List> compressedPackets = r2.transport.encryptTextFrame(
        hugeJson,
      );
      expect(compressedPackets, hasLength(1));
      expect(compressedPackets.single.length, lessThan(4096));
      expect(i2.transport.decryptPacket(compressedPackets.single), hugeJson);

      // Small frames below kNoiseCompressionMinBytes still round-trip cleanly.
      final List<Uint8List> smallPackets = i2.transport.encryptTextFrame(
        '{"ok":true}',
      );
      expect(r2.transport.decryptPacket(smallPackets.single), '{"ok":true}');

      // Multi-chunk compressed frame (> 65 KB even after zlib) reassembles cleanly.
      final StringBuffer highEntropy = StringBuffer();
      int state = 0x12345678;
      for (int i = 0; i < 80000; i++) {
        state = (state * 1664525 + 1013904223) & 0xffffffff;
        highEntropy.writeCharCode(33 + (state % 90));
      }
      final String pseudoRandom = highEntropy.toString();
      final List<Uint8List> randPackets = i2.transport.encryptTextFrame(
        pseudoRandom,
      );
      expect(randPackets.length, greaterThanOrEqualTo(2));
      String? decodedRand;
      for (final Uint8List pkt in randPackets) {
        decodedRand = r2.transport.decryptPacket(pkt);
      }
      expect(decodedRand, pseudoRandom);
    });

    test('rejects unsolicited compressed frames and oversized decompression', () {
      final NoiseKeyPair daemonStatic = NoiseKeyPair.generate();
      final NoiseNkInitiator initiator = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder responder = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );
      responder.readMessage1(initiator.writeMessage1());
      final r2 = responder.writeMessage2();
      final i2 = initiator.readMessage2(r2.message);

      // Sender enables compression unilaterally; receiver did not negotiate it.
      i2.transport.compressionEnabled = true;
      final List<Uint8List> compressed = i2.transport.encryptTextFrame(
        'A' * 4096,
      );
      expect(
        () => r2.transport.decryptPacket(compressed.single),
        throwsA(isA<NoiseException>()),
      );

      // Receiver with tight maxFrameBytes rejects frames that expand past the cap.
      final NoiseNkInitiator init2 = NoiseNkInitiator(
        remoteStaticPublicKey: daemonStatic.publicKey,
      );
      final NoiseNkResponder resp2 = NoiseNkResponder(
        localStaticKeyPair: daemonStatic,
      );
      resp2.readMessage1(init2.writeMessage1());
      final r2b = resp2.writeMessage2();
      final i2b = init2.readMessage2(r2b.message);
      i2b.transport.compressionEnabled = true;
      final NoiseTransport tightReceiver = NoiseTransport(
        sendCipher: NoiseCipherState(),
        recvCipher: NoiseCipherState(),
        handshakeHash: r2b.transport.handshakeHash,
        maxFrameBytes: 2048,
        compressionEnabled: true,
      );
      expect(tightReceiver.maxFrameBytes, 2048);

      // Build a paired tight receiver by matching ciphers directly.
      final NoiseKeyPair key2 = NoiseKeyPair.generate();
      final NoiseCipherState sendC = NoiseCipherState(key2.privateKey);
      final NoiseCipherState recvC = NoiseCipherState(key2.privateKey);
      final NoiseTransport sender = NoiseTransport(
        sendCipher: sendC,
        recvCipher: NoiseCipherState(key2.publicKey),
        handshakeHash: Uint8List(32),
        compressionEnabled: true,
      );
      final NoiseTransport receiver = NoiseTransport(
        sendCipher: NoiseCipherState(key2.publicKey),
        recvCipher: recvC,
        handshakeHash: Uint8List(32),
        maxFrameBytes: 1024,
        compressionEnabled: true,
      );
      final List<Uint8List> bomb = sender.encryptTextFrame('Z' * 20000);
      expect(bomb, hasLength(1));
      expect(bomb.single.length, lessThan(200));
      expect(
        () => receiver.decryptPacket(bomb.single),
        throwsA(isA<NoiseException>()),
      );
    });
  });

  group('RelayAddress and RelayPairingLink', () {
    test('preserves case-sensitive base64url keys across all formats', () {
      // Key containing mixed uppercase/lowercase/dash/underscore in base64url.
      final NoiseKeyPair kp = NoiseKeyPair.fromPrivateKey(
        List<int>.generate(32, (int i) => (i * 37 + 11) & 0xff),
      );
      final RelayAddress addr = RelayAddress(publicKey: kp.publicKey);

      expect(addr.usesDefaultRelay, isTrue);
      expect(addr.publicKeyBase64.length, 43);
      expect(addr.roomId.length, 43);
      expect(addr.roomId, isNot(equals(addr.publicKeyBase64)));
      expect(addr.copyableId, startsWith('sd1_'));

      // Endpoint URI round-trip preserves exact bytes.
      final Uri endpointUri = addr.toEndpointUri();
      expect(endpointUri.scheme, kRelayEndpointScheme);
      expect(RelayAddress.isRelayEndpointUrl(endpointUri.toString()), isTrue);
      expect(RelayAddress.parseEndpointUri(endpointUri), equals(addr));

      // Compact copyable ID round-trip.
      final RelayPairingLink? fromCopyable = RelayPairingLink.tryParse(
        addr.copyableId,
      );
      expect(fromCopyable, isNotNull);
      expect(fromCopyable!.address, equals(addr));
      expect(fromCopyable.name, isNull);
      expect(fromCopyable.token, isNull);

      // Pairing URI round-trip with name & token.
      final Uri pairingUri = addr.toPairingUri(
        name: 'Workstation',
        token: 'secret-tok',
      );
      expect(pairingUri.scheme, 'speeddial');
      expect(pairingUri.host, 'relay');
      final RelayPairingLink? fromPairing = RelayPairingLink.tryParse(
        pairingUri.toString(),
      );
      expect(fromPairing, isNotNull);
      expect(fromPairing!.address, equals(addr));
      expect(fromPairing.name, 'Workstation');
      expect(fromPairing.token, 'secret-tok');

      // WebSocket URLs target roomId, never publicKey.
      final Uri clientWs = addr.clientWebSocketUri();
      expect(clientWs.toString(), contains(addr.roomId));
      expect(clientWs.toString(), isNot(contains(addr.publicKeyBase64)));
      expect(clientWs.queryParameters['role'], 'client');
      expect(addr.daemonWebSocketUri().queryParameters['role'], 'daemon');
    });

    test('supports custom relay URLs', () {
      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final RelayAddress custom = RelayAddress(
        publicKey: kp.publicKey,
        relayUrl: Uri.parse('ws://127.0.0.1:8787/api/relay/v1/'),
      );
      expect(custom.usesDefaultRelay, isFalse);
      expect(custom.relayUrl.toString(), 'ws://127.0.0.1:8787/api/relay/v1');
      expect(custom.copyableId, startsWith('speeddial://relay?'));

      final Uri endpoint = custom.toEndpointUri();
      expect(RelayAddress.parseEndpointUri(endpoint), equals(custom));
      expect(RelayAddress.tryParse(custom.copyableId), equals(custom));
    });

    test('derives distinct host secret from private key', () {
      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final String hostSecret = deriveRelayHostSecret(kp.privateKey);
      final String roomId = deriveRelayRoomId(kp.publicKey);
      expect(hostSecret.length, 43);
      expect(hostSecret, isNot(equals(roomId)));
      expect(hostSecret, isNot(equals(encodeRelayKeyBase64(kp.privateKey))));
    });

    test('encodes and decodes binary mux frames', () {
      final Uint8List payload = Uint8List.fromList(<int>[1, 2, 3, 4, 5]);
      final Uint8List frame = encodeRelayMuxFrame(
        RelayMuxType.clientData,
        0x12345678,
        payload,
      );
      expect(frame.length, 5 + 5);
      final decoded = decodeRelayMuxFrame(frame);
      expect(decoded.type, RelayMuxType.clientData);
      expect(decoded.connId, 0x12345678);
      expect(decoded.payload, equals(payload));

      expect(
        () => decodeRelayMuxFrame(Uint8List(4)),
        throwsFormatException,
      );
    });
  });
}
