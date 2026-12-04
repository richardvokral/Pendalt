import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/ogg_opus_writer.dart';
import 'package:pendant_lifelog/recording/opus_packet.dart';

import 'support/ogg_test_utils.dart';

Uint8List writeOgg(List<List<int>> packets, {int preSkip = 0, int maxPacketsPerPage = 50}) {
  final out = BytesBuilder();
  final w = OggOpusWriter(onPage: out.add, preSkip: preSkip, maxPacketsPerPage: maxPacketsPerPage);
  for (final p in packets) {
    w.addPacket(p, opusPacketSamples(p)!);
  }
  w.close();
  return out.takeBytes();
}

void main() {
  group('opusPacketSamples (RFC 6716 TOC)', () {
    test('pendant TOC bytes seen by Omi', () {
      expect(opusPacketSamples([0xb8, 0]), 960); // CELT WB 20 ms (opusFS320)
      expect(opusPacketSamples([0xf8, 0]), 960); // CELT FB 20 ms
      expect(opusPacketSamples([0x78, 0]), 960); // Hybrid FB 20 ms
      expect(opusPacketSamples([0xb0, 0]), 480); // CELT WB 10 ms
      expect(opusPacketSamples([0x70, 0]), 480); // Hybrid FB 10 ms
      expect(opusPacketSamples([0xf0, 0]), 480); // CELT FB 10 ms
    });

    test('frame-count codes', () {
      expect(opusPacketSamples([0xb9, 1, 2]), 1920); // code 1: two equal frames
      expect(opusPacketSamples([0xb9, 1]), isNull); // code 1 needs an even payload
      expect(opusPacketSamples([0xba, 5, 1, 2]), 1920); // code 2: two frames
      expect(opusPacketSamples([0xbb, 0x03, 0]), 2880); // code 3: 3 x 20 ms
      expect(opusPacketSamples([0xbb, 0x00]), isNull); // code 3: zero frames
      expect(opusPacketSamples([0xbb, 0x07]), isNull); // 7 x 20 ms > 120 ms
      expect(opusPacketSamples([0x83, 48]), 5760); // 48 x 2.5 ms = 120 ms
    });

    test('rejects empty input', () => expect(opusPacketSamples(const []), isNull));

    test('every packet of a real libopus 16 kHz/20 ms stream is 20 ms', () {
      final packets = packetsOf(readOgg(fixture())).skip(2).toList(); // skip OpusHead/OpusTags
      expect(packets, isNotEmpty);
      expect(packets.map(opusPacketSamples).toSet(), {960});
    });
  });

  group('OggOpusWriter', () {
    test('Ogg CRC-32 matches the standard check value', () {
      expect(oggCrc32(ascii.encode('123456789')), 0x89a1897f);
    });

    test('header pages: BOS OpusHead (mono, 16 kHz) then OpusTags', () {
      final pages = readOgg(writeOgg([
        [0xb8, 1, 2, 3],
      ], preSkip: 312));
      expect(pages.first.headerType, 0x02);
      final head = ByteData.sublistView(pages[0].data);
      expect(ascii.decode(pages[0].data.sublist(0, 8)), 'OpusHead');
      expect(pages[0].data[8], 1); // version
      expect(pages[0].data[9], 1); // channels
      expect(head.getUint16(10, Endian.little), 312); // pre-skip
      expect(head.getUint32(12, Endian.little), 16000); // input sample rate
      expect(ascii.decode(pages[1].data.sublist(0, 8)), 'OpusTags');
      expect(pages[0].granule, 0);
      expect(pages[1].granule, 0);
      expect([for (final p in pages) p.sequence], [for (var i = 0; i < pages.length; i++) i]);
    });

    test('lossless: packets and granule positions round-trip; last page is EOS', () {
      final input = packetsOf(readOgg(fixture())).skip(2).toList();
      final pages = readOgg(writeOgg(input, maxPacketsPerPage: 7));
      final output = packetsOf(pages).skip(2).toList();
      expect(output, input);
      expect(pages.last.headerType & 0x04, 0x04);
      expect(pages.last.granule, input.length * 960);
      // Granule never decreases and each audio page ends on a whole packet.
      for (var i = 3; i < pages.length; i++) {
        expect(pages[i].granule, greaterThanOrEqualTo(pages[i - 1].granule));
        expect(pages[i].lacing.last, lessThan(255));
      }
    });

    test('lacing for packets of 255, 300 and 510 bytes', () {
      final pages = readOgg(writeOgg([
        [0xb8, ...List.filled(254, 7)], // 255 bytes
        [0xb8, ...List.filled(299, 7)], // 300 bytes
        [0xb8, ...List.filled(509, 7)], // 510 bytes
      ]));
      expect(pages[2].lacing, [255, 0, 255, 45, 255, 255, 0]);
      expect(packetsOf(pages).skip(2).map((p) => p.length), [255, 300, 510]);
    });

    test('splits pages before 255 lacing values', () {
      final big = [0xb8, ...List.filled(600, 1)]; // 3 segments each
      final pages = readOgg(writeOgg(List.filled(120, big), maxPacketsPerPage: 1000));
      for (final p in pages) {
        expect(p.lacing.length, lessThanOrEqualTo(255));
      }
      expect(packetsOf(pages).skip(2).length, 120);
    });

    test('an empty session is still a valid stream (headers + EOS page)', () {
      final pages = readOgg(writeOgg(const []));
      expect(pages.length, 3);
      expect(pages.last.headerType, 0x04);
      expect(pages.last.granule, 0);
    });

    final ffmpeg = which('ffmpeg');
    test('ffmpeg decodes our file to exactly the same audio as the libopus original', () async {
      final original = fixture();
      final head = ByteData.sublistView(readOgg(original).first.data);
      final preSkip = head.getUint16(10, Endian.little);
      final ours = writeOgg(packetsOf(readOgg(original)).skip(2).toList(), preSkip: preSkip);

      final dir = await Directory.systemTemp.createTemp('ogg_ffmpeg');
      addTearDown(() => dir.delete(recursive: true));
      final a = File('${dir.path}/original.ogg')..writeAsBytesSync(original);
      final b = File('${dir.path}/ours.ogg')..writeAsBytesSync(ours);
      final pa = await ffmpegPcm(ffmpeg!, a);
      final pb = await ffmpegPcm(ffmpeg, b);
      expect(pa.length, greaterThan(48000 * 2 * 3 ~/ 2)); // > 1.5 s of 48 kHz s16
      // libopus trims its last frame's padding via the final granule; we can't
      // know that, so ours may be up to one 20 ms frame longer. Every sample
      // the original produces must be identical.
      expect(pb.length - pa.length, inInclusiveRange(0, 960 * 2));
      expect(pb.sublist(0, pa.length), pa);
    }, skip: ffmpeg == null ? 'ffmpeg not installed' : false);
  });
}
