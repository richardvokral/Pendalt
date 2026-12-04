import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/ogg_opus_writer.dart';

/// Test-side Ogg reader, independent of the writer (it also reads ffmpeg's
/// files). Verifies the capture pattern and CRC of every page.

class OggPage {
  final int headerType;
  final int granule;
  final int serial;
  final int sequence;
  final List<int> lacing;
  final Uint8List data;
  OggPage(this.headerType, this.granule, this.serial, this.sequence, this.lacing, this.data);
}

List<OggPage> readOgg(Uint8List bytes) {
  final pages = <OggPage>[];
  var pos = 0;
  while (pos < bytes.length) {
    expect(ascii.decode(bytes.sublist(pos, pos + 4)), 'OggS', reason: 'capture pattern at $pos');
    final bd = ByteData.sublistView(bytes, pos);
    final nSeg = bytes[pos + 26];
    final lacing = bytes.sublist(pos + 27, pos + 27 + nSeg);
    final dataLen = lacing.fold<int>(0, (a, b) => a + b);
    final end = pos + 27 + nSeg + dataLen;
    final page = Uint8List.fromList(bytes.sublist(pos, end));
    final storedCrc = bd.getUint32(22, Endian.little);
    page.fillRange(22, 26, 0);
    expect(oggCrc32(page), storedCrc, reason: 'CRC of page at $pos');
    pages.add(OggPage(bytes[pos + 5], bd.getInt64(6, Endian.little), bd.getUint32(14, Endian.little),
        bd.getUint32(18, Endian.little), lacing, bytes.sublist(pos + 27 + nSeg, end)));
    pos = end;
  }
  return pages;
}

/// Reassembles packets (handles packets continued across pages).
List<Uint8List> packetsOf(List<OggPage> pages) {
  final out = <Uint8List>[];
  var current = BytesBuilder();
  for (final p in pages) {
    var off = 0;
    for (final l in p.lacing) {
      current.add(p.data.sublist(off, off + l));
      off += l;
      if (l < 255) out.add(current.takeBytes());
    }
  }
  return out;
}

Uint8List fixture() => File('test/fixtures/libopus_16k_20ms.ogg').readAsBytesSync();

/// Packets of a real 2 s libopus stream (16 kHz mono, 20 ms frames).
List<Uint8List> fixturePackets() => packetsOf(readOgg(fixture())).skip(2).toList();

String? which(String tool) {
  final r = Process.runSync('which', [tool]);
  return r.exitCode == 0 ? (r.stdout as String).trim() : null;
}

/// Decode [file] with ffmpeg to 48 kHz s16le PCM; fails the test on any
/// decoder complaint.
Future<List<int>> ffmpegPcm(String ffmpeg, File file) async {
  final r = await Process.run(ffmpeg, ['-v', 'error', '-i', file.path, '-f', 's16le', '-'], stdoutEncoding: null);
  expect(r.exitCode, 0, reason: '${r.stderr}');
  expect('${r.stderr}'.trim(), isEmpty, reason: 'decoder reported problems');
  return r.stdout as List<int>;
}
