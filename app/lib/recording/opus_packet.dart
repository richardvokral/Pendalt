/// Opus packet inspection from the TOC byte (RFC 6716 §3.1). No decoding.
///
/// Used to know each packet's real duration (backlog timestamps, Ogg granule
/// positions, continuity report) and to reject bytes that cannot be an Opus
/// packet. This is the Opus specification, not a device assumption: the
/// pendant's TOC bytes seen by Omi (0xb8 0x78 0xf8 0xb0 0x70 0xf0) are standard
/// CELT/Hybrid configurations of 10 ms and 20 ms.
library;

/// Opus always decodes at 48 kHz internally; durations are in 48 kHz samples.
const int opusSampleRate = 48000;

/// 48 kHz samples in one 20 ms frame (the pendant's `opusFS320` frame size).
const int opusSamplesPer20ms = 960;

/// RFC 6716: a packet never holds more than 120 ms of audio.
const int maxOpusPacketSamples = 5760;

/// Samples per frame at 48 kHz for each TOC `config` (0..31).
const List<int> _frameSamples = [
  // 0-11 SILK NB/MB/WB: 10, 20, 40, 60 ms
  480, 960, 1920, 2880, 480, 960, 1920, 2880, 480, 960, 1920, 2880,
  // 12-15 Hybrid SWB/FB: 10, 20 ms
  480, 960, 480, 960,
  // 16-31 CELT NB/WB/SWB/FB: 2.5, 5, 10, 20 ms
  120, 240, 480, 960, 120, 240, 480, 960, 120, 240, 480, 960, 120, 240, 480, 960,
];

/// Duration of [packet] in 48 kHz samples, or null if it is not a
/// structurally valid Opus packet (empty, bad frame count, > 120 ms).
int? opusPacketSamples(List<int> packet) {
  if (packet.isEmpty) return null;
  final toc = packet[0];
  final perFrame = _frameSamples[toc >> 3];
  final int frames;
  switch (toc & 0x03) {
    case 0: // one frame
      frames = 1;
    case 1: // two frames of equal size
      if ((packet.length - 1).isOdd) return null;
      frames = 2;
    case 2: // two frames of different sizes (first size follows the TOC)
      if (packet.length < 2) return null;
      frames = 2;
    default: // 3: arbitrary number of frames, count in the next byte
      if (packet.length < 2) return null;
      frames = packet[1] & 0x3F;
      if (frames == 0) return null;
  }
  final total = perFrame * frames;
  return total > maxOpusPacketSamples ? null : total;
}

/// Whole milliseconds for [samples48k] (2.5 ms frames round down per frame;
/// accumulate samples, not milliseconds, when summing).
int opusSamplesToMs(int samples48k) => samples48k ~/ (opusSampleRate ~/ 1000);
