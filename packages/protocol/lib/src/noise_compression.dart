import 'dart:typed_data';

import 'noise_compression_stub.dart'
    if (dart.library.io) 'noise_compression_io.dart' as impl;

/// True when this runtime supports synchronous zlib compression for Noise
/// transport frames (native Dart VM; false on Web).
bool get noiseCompressionSupported => impl.noiseCompressionSupported;

/// Compresses [bytes] with RFC 1950 zlib framing.
Uint8List compressNoisePayload(Uint8List bytes) =>
    impl.compressNoisePayload(bytes);

/// Decompresses RFC 1950 zlib [bytes], failing with [FormatException] if the
/// stream is malformed or its decompressed length exceeds [maxBytes].
Uint8List decompressNoisePayload(Uint8List bytes, {required int maxBytes}) =>
    impl.decompressNoisePayload(bytes, maxBytes: maxBytes);
