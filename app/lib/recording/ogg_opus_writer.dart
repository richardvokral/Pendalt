import 'dart:convert';
import 'dart:typed_data';

/// Minimal Ogg Opus muxer (RFC 7845 over RFC 3533). It wraps raw Opus packets
/// byte-for-byte — nothing is decoded or re-encoded — so a stored session
/// becomes a standard `.ogg` that Android's built-in Opus decoder (and VLC,
/// ffmpeg, browsers, Soniox) can play. Pure Dart, unit-tested.
///
/// Pages always end on a packet boundary (no continued packets), which keeps
/// every page's granule position well defined.
class OggOpusWriter {
  /// Receives each finished Ogg page, in order.
  final void Function(Uint8List page) onPage;
  final int channels;

  /// Informational only (decoders always run at 48 kHz). Pendant: 16 kHz.
  final int inputSampleRate;

  /// Decoder samples (48 kHz) to discard at the start. The pendant's encoder
  /// delay is unknown, so 0 (plays a few ms of encoder warm-up; harmless).
  final int preSkip;
  final int serial;
  final String vendor;
  final Map<String, String> tags;

  /// A page is flushed after this many packets (50 × 20 ms ≈ 1 s).
  final int maxPacketsPerPage;

  OggOpusWriter({
    required this.onPage,
    this.channels = 1,
    this.inputSampleRate = 16000,
    this.preSkip = 0,
    this.serial = 0x50444C54, // "PDLT"
    this.vendor = 'pendant_lifelog',
    this.tags = const {},
    this.maxPacketsPerPage = 50,
  });

  final List<List<int>> _pending = [];
  int _pendingSegments = 0;
  int _granule = 0;
  int _pageSequence = 0;
  int _packets = 0;
  bool _headersWritten = false;
  bool _closed = false;

  /// Total decoded samples (48 kHz) written so far, including [preSkip].
  int get granulePosition => _granule;
  int get packetsWritten => _packets;

  /// Append one Opus packet lasting [samples48k] samples at 48 kHz.
  void addPacket(List<int> packet, int samples48k) {
    if (_closed) throw StateError('OggOpusWriter is closed');
    if (packet.isEmpty) throw ArgumentError('Empty Opus packet');
    _writeHeadersOnce();
    final segments = packet.length ~/ 255 + 1;
    if (segments > 255) {
      throw ArgumentError('Opus packet of ${packet.length} bytes does not fit one Ogg page');
    }
    if (_pendingSegments + segments > 255 || _pending.length >= maxPacketsPerPage) {
      _flushPage(eos: false);
    }
    _pending.add(packet);
    _pendingSegments += segments;
    _granule += samples48k;
    _packets++;
  }

  /// Flush the last page with the end-of-stream flag. Idempotent.
  void close() {
    if (_closed) return;
    _writeHeadersOnce();
    _flushPage(eos: true);
    _closed = true;
  }

  void _writeHeadersOnce() {
    if (_headersWritten) return;
    _headersWritten = true;

    final head = BytesBuilder()
      ..add(ascii.encode('OpusHead'))
      ..addByte(1) // version
      ..addByte(channels)
      ..add(_le16(preSkip))
      ..add(_le32(inputSampleRate))
      ..add(_le16(0)) // output gain
      ..addByte(0); // channel mapping family 0 (mono/stereo)
    onPage(_page(headerType: 0x02, granule: 0, packets: [head.takeBytes()]));

    final vendorBytes = utf8.encode(vendor);
    final opusTags = BytesBuilder()
      ..add(ascii.encode('OpusTags'))
      ..add(_le32(vendorBytes.length))
      ..add(vendorBytes)
      ..add(_le32(tags.length));
    tags.forEach((k, v) {
      final c = utf8.encode('$k=$v');
      opusTags
        ..add(_le32(c.length))
        ..add(c);
    });
    onPage(_page(headerType: 0x00, granule: 0, packets: [opusTags.takeBytes()]));
  }

  void _flushPage({required bool eos}) {
    if (_pending.isEmpty && !eos) return;
    onPage(_page(headerType: eos ? 0x04 : 0x00, granule: _granule, packets: _pending));
    _pending.clear();
    _pendingSegments = 0;
  }

  Uint8List _page({required int headerType, required int granule, required List<List<int>> packets}) {
    final lacing = <int>[];
    var dataLength = 0;
    for (final p in packets) {
      var n = p.length;
      while (n >= 255) {
        lacing.add(255);
        n -= 255;
      }
      lacing.add(n);
      dataLength += p.length;
    }
    if (lacing.length > 255) {
      throw StateError('Ogg page needs ${lacing.length} lacing values (max 255)');
    }

    final page = Uint8List(27 + lacing.length + dataLength);
    final bd = ByteData.sublistView(page);
    page.setAll(0, ascii.encode('OggS'));
    page[4] = 0; // stream structure version
    page[5] = headerType; // 0x02 BOS, 0x04 EOS
    bd.setInt64(6, granule, Endian.little);
    bd.setUint32(14, serial, Endian.little);
    bd.setUint32(18, _pageSequence++, Endian.little);
    // 22..25: CRC, computed below with these bytes zero.
    page[26] = lacing.length;
    page.setAll(27, lacing);
    var pos = 27 + lacing.length;
    for (final p in packets) {
      page.setAll(pos, p);
      pos += p.length;
    }
    bd.setUint32(22, oggCrc32(page), Endian.little);
    return page;
  }

  static List<int> _le16(int v) => [v & 0xff, (v >> 8) & 0xff];
  static List<int> _le32(int v) => [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
}

/// Ogg's CRC-32: polynomial 0x04C11DB7, initial value 0, not reflected, no
/// final XOR (RFC 3533 §6).
int oggCrc32(List<int> data) {
  var crc = 0;
  for (final b in data) {
    crc = ((crc << 8) & 0xffffffff) ^ _crcTable[((crc >> 24) ^ b) & 0xff];
  }
  return crc;
}

final Uint32List _crcTable = () {
  final t = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var r = i << 24;
    for (var j = 0; j < 8; j++) {
      r = (r & 0x80000000) != 0 ? ((r << 1) ^ 0x04c11db7) : (r << 1);
      r &= 0xffffffff;
    }
    t[i] = r;
  }
  return t;
}();
