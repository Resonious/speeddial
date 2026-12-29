import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const bool noiseCompressionSupported = true;

Uint8List compressNoisePayload(Uint8List bytes) {
  final List<int> encoded = zlib.encode(bytes);
  return encoded is Uint8List ? encoded : Uint8List.fromList(encoded);
}

Uint8List decompressNoisePayload(Uint8List bytes, {required int maxBytes}) {
  final BytesBuilder output = BytesBuilder(copy: false);
  final ByteConversionSink decoderSink = ZLibDecoder().startChunkedConversion(
    _BoundedByteSink(output, maxBytes),
  );
  try {
    decoderSink.add(bytes);
    decoderSink.close();
  } on FormatException {
    rethrow;
  } on Object catch (error) {
    throw FormatException('Invalid zlib stream: $error');
  }
  return output.takeBytes();
}

final class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this._builder, this._maxBytes);

  final BytesBuilder _builder;
  final int _maxBytes;

  @override
  void add(List<int> data) {
    if (_builder.length + data.length > _maxBytes) {
      throw FormatException(
        'Decompressed frame exceeds max $_maxBytes bytes',
      );
    }
    _builder.add(data);
  }

  @override
  void close() {}
}
