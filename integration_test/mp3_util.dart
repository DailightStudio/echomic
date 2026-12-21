import 'dart:io';
import 'dart:typed_data';

/// One MPEG1 Layer III frame (44.1 kHz, mono, no padding: 1152 samples, 26.1 ms), made by hand: the runner has
/// no MP3 encoder. [gain] 0 is silence (all zero). Else the frame holds one spectral line (about 1.5 kHz) with that
/// `global_gain`: a steady tone whose level goes up 1.5 dB with every step, so the level says which frame it is.
/// [kbps] is 128 (417 bytes) or 64 (208 bytes): a file that mixes the two is VBR, its bytes are not in a
/// straight line with its time.
Uint8List mp3Frame({int gain = 0, int kbps = 128}) {
  assert(kbps == 128 || kbps == 64);
  final f = Uint8List(kbps == 128 ? 417 : 208)
    ..setAll(0, [0xFF, 0xFB, kbps == 128 ? 0x90 : 0x50, 0xC4]);
  if (gain == 0) return f;
  var bit = 32;
  void put(int value, int bits) {
    for (var i = bits - 1; i >= 0; i--, bit++) {
      if (((value >> i) & 1) == 1) f[bit >> 3] |= 0x80 >> (bit & 7);
    }
  }

  const zeroQuads = 10; // the line is number 40
  // side info (17 bytes): main_data_begin, private_bits, scfsi
  put(0, 9 + 5 + 4);
  for (var g = 0; g < 2; g++) {
    put(zeroQuads * 4 + 5, 12); // part2_3_length
    put(0, 9); // big_values
    put(gain, 8); // global_gain
    // scalefac_compress, window_switching_flag, table_select, region0_count, region1_count, preflag, scalefac_scale
    put(0, 4 + 1 + 15 + 4 + 3 + 1 + 1);
    put(1, 1); // count1table_select: table B, 4 bits a quadruple
  }
  // main data, no scale factors: quadruples of the count1 region
  for (var g = 0; g < 2; g++) {
    for (var q = 0; q < zeroQuads; q++) {
      put(0xF, 4); // 0 0 0 0
    }
    put(0x7, 4); // 1 0 0 0
    put(0, 1); // its sign
  }
  return f;
}

/// An MP3 of [frames], behind a Xing header frame that says the file holds [claimed] frames.
File writeMp3(String path, List<Uint8List> frames, {required int claimed}) {
  final head = mp3Frame();
  final tag = ByteData.sublistView(head, 21); // after the 17 bytes of mono side info
  for (var i = 0; i < 4; i++) {
    tag.setUint8(i, 'Xing'.codeUnitAt(i));
  }
  tag.setUint32(4, 3); // frames + bytes follow
  tag.setUint32(8, claimed);
  tag.setUint32(12, frames.fold<int>(head.length, (n, f) => n + f.length));
  return File(path)..writeAsBytesSync([...head, for (final f in frames) ...f]);
}

/// The marker file: [frames] frames, the first half at 64 kbps and the rest at 128, whose tone is one step
/// (1.5 dB) louder with every second of audio: `global_gain` = [markerGain] + the second the frame starts in.
List<Uint8List> markerFrames(int frames) => [
      for (var i = 0; i < frames; i++)
        mp3Frame(gain: markerGain + i * 1152 ~/ 44100, kbps: i < frames ~/ 2 ? 64 : 128),
    ];

const int markerGain = 180;
