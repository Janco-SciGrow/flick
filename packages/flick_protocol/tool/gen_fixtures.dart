import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flick_protocol/flick_protocol.dart';

Uint8List snap(int size, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(size, (_) => r.nextInt(256)));
}

void main(List<String> args) {
  final dir = args[0];
  final base = snap(700000, 1);
  // A realistic-ish edit: modify a region, insert a block, delete a block.
  final target = Uint8List.fromList([
    ...base.sublist(0, 100000),
    ...snap(4096, 99),
    ...base.sublist(100000, 300000),
    ...base.sublist(310000),
  ]);
  for (var i = 0; i < 500; i++) {
    target[420000 + i] = (target[420000 + i] + 13) & 0xff;
  }

  final delta = createDelta(base: base, target: target);
  File('$dir/base.bin').writeAsBytesSync(base);
  File('$dir/target.bin').writeAsBytesSync(target);
  File('$dir/delta.bin').writeAsBytesSync(delta.bytes);
  File('$dir/full.gz').writeAsBytesSync(gzip.encode(target));
  print('base    ${sha256.convert(base)}');
  print('target  ${sha256.convert(target)}');
  print('delta   ${delta.bytes.length} bytes (${(delta.stats.ratio * 100).toStringAsFixed(2)}% of target)');
}
