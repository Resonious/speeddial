import 'dart:typed_data';

const bool noiseCompressionSupported = false;

Uint8List compressNoisePayload(Uint8List bytes) =>
    throw UnsupportedError('Noise payload compression is unsupported on web');

Uint8List decompressNoisePayload(Uint8List bytes, {required int maxBytes}) =>
    throw UnsupportedError('Noise payload decompression is unsupported on web');
