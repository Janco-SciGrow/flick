import 'dart:typed_data';

/// LEB128-style unsigned varint codec.
///
/// The Kotlin updater implements the identical encoding; any change here must
/// be mirrored in `DeltaApplier.kt` or existing patches will fail to decode.
class ByteWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  int get length => _b.length;

  void u8(int v) => _b.addByte(v & 0xff);

  void bytes(List<int> v) => _b.add(v);

  void varint(int v) {
    if (v < 0) throw ArgumentError.value(v, 'v', 'varint must be non-negative');
    while (true) {
      final byte = v & 0x7f;
      v >>= 7;
      if (v == 0) {
        _b.addByte(byte);
        return;
      }
      _b.addByte(byte | 0x80);
    }
  }

  Uint8List takeBytes() => _b.takeBytes();
}

class ByteReader {
  ByteReader(this.data, [this.offset = 0]);

  final Uint8List data;
  int offset;

  bool get atEnd => offset >= data.length;

  int u8() {
    if (offset >= data.length) throw const FormatException('unexpected end of buffer');
    return data[offset++];
  }

  Uint8List bytes(int n) {
    if (offset + n > data.length) throw const FormatException('unexpected end of buffer');
    final r = Uint8List.sublistView(data, offset, offset + n);
    offset += n;
    return r;
  }

  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      final b = u8();
      result |= (b & 0x7f) << shift;
      if (b & 0x80 == 0) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('varint overflows 64 bits');
    }
  }
}
