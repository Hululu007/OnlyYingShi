// Pure-Dart MD5 (RFC 1321), zero dependencies.
// Used only for cat-source .md5 update checks, not for security.
import 'dart:math' as math;
import 'dart:typed_data';

const _s = <int>[
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  7,
  12,
  17,
  22,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  5,
  9,
  14,
  20,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  4,
  11,
  16,
  23,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
  6,
  10,
  15,
  21,
];

int _rotl(int x, int c) => ((x << c) | (x >>> (32 - c))) & 0xffffffff;

String md5Hex(List<int> input) {
  final k = List<int>.generate(
    64,
    (i) => (math.sin(i + 1).abs() * 4294967296).floor() & 0xffffffff,
  );
  final origLen = input.length;
  final padded = BytesBuilder()
    ..add(input)
    ..addByte(0x80);
  while (padded.length % 64 != 56) {
    padded.addByte(0);
  }
  final lenBytes = ByteData(8)..setUint64(0, origLen * 8, Endian.little);
  padded.add(lenBytes.buffer.asUint8List());
  final msg = padded.toBytes();

  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  for (var off = 0; off < msg.length; off += 64) {
    final m = List<int>.generate(16, (i) {
      final j = off + i * 4;
      return msg[j] |
          (msg[j + 1] << 8) |
          (msg[j + 2] << 16) |
          (msg[j + 3] << 24);
    });
    var a = a0, b = b0, c = c0, d = d0;
    for (var i = 0; i < 64; i++) {
      int f, g;
      if (i < 16) {
        f = (b & c) | (~b & d);
        g = i;
      } else if (i < 32) {
        f = (d & b) | (~d & c);
        g = (5 * i + 1) % 16;
      } else if (i < 48) {
        f = b ^ c ^ d;
        g = (3 * i + 5) % 16;
      } else {
        f = c ^ (b | ~d);
        g = (7 * i) % 16;
      }
      f = (f + a + k[i] + m[g]) & 0xffffffff;
      a = d;
      d = c;
      c = b;
      b = (b + _rotl(f, _s[i])) & 0xffffffff;
    }
    a0 = (a0 + a) & 0xffffffff;
    b0 = (b0 + b) & 0xffffffff;
    c0 = (c0 + c) & 0xffffffff;
    d0 = (d0 + d) & 0xffffffff;
  }
  final out = StringBuffer();
  for (final v in [a0, b0, c0, d0]) {
    for (var i = 0; i < 4; i++) {
      out.write(((v >> (8 * i)) & 0xff).toRadixString(16).padLeft(2, '0'));
    }
  }
  return out.toString();
}
