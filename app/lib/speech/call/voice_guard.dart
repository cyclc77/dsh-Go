// 人声门槛 (voice guard): before an utterance is sent to recognition, two
// gates check whether it is the owner's own voice.
//
// G-A 声纹: the utterance's speaker embedding must be close to the enrolled
// voiceprint. G-B 合成音: an AASIST model scores whether the utterance is a
// synthetic (TTS) voice.
//
// Both run once per utterance, after the 350 ms gate and before the
// recognizer. A gate that is off, has no model, or errors lets the utterance
// through, so the call behaves exactly as it did before.

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

enum VoiceGuardBlock { voiceprint, antiSpoof }

/// What the gates decided for one utterance.
class VoiceGuardVerdict {
  const VoiceGuardVerdict.allow() : blocked = null;
  const VoiceGuardVerdict.block(this.blocked);

  final VoiceGuardBlock? blocked;
  bool get allowed => blocked == null;
}

/// One utterance's check, handed to the call controller.
typedef VoiceGuardCheck = Future<VoiceGuardVerdict> Function(Uint8List wav, Duration duration);

/// Decode a 16 kHz, 16-bit, mono WAV (what an utterance is) to samples in
/// [-1, 1]. Null for anything else.
Float32List? voiceGuardSamples(Uint8List wav) {
  if (wav.length < 44) return null;
  final data = ByteData.sublistView(wav);
  int? channels;
  int? rate;
  int? bits;
  int? start;
  int? length;
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final id = ascii.decode(wav.sublist(offset, offset + 4), allowInvalid: true);
    var size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ' && body + 16 <= wav.length) {
      if (data.getUint16(body, Endian.little) != 1) return null; // not PCM
      channels = data.getUint16(body + 2, Endian.little);
      rate = data.getUint32(body + 4, Endian.little);
      bits = data.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      start = body;
      // Streaming writers can leave a placeholder size: take what is there.
      if (size == 0 || size == 0xFFFFFFFF || body + size > wav.length) size = wav.length - body;
      length = size;
      break;
    }
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  if (channels != 1 || rate != 16000 || bits != 16 || start == null || length == null) return null;
  final count = length ~/ 2;
  if (count == 0) return null;
  final samples = Float32List(count);
  for (var i = 0; i < count; i++) {
    samples[i] = data.getInt16(start + i * 2, Endian.little) / 32768.0;
  }
  return samples;
}

/// Element-wise mean of the sample embeddings; the voiceprint template.
/// Null when [samples] is empty, or when the lengths disagree (they all come
/// from one model, so that means one is broken).
Float32List? voiceGuardAverageEmbeddings(Iterable<Float32List> samples) {
  var count = 0;
  var length = 0;
  for (final sample in samples) {
    if (count == 0) {
      length = sample.length;
    } else if (sample.length != length) {
      return null;
    }
    count++;
  }
  if (count == 0 || length == 0) return null;
  final sum = Float32List(length);
  for (final sample in samples) {
    for (var i = 0; i < length; i++) {
      sum[i] += sample[i];
    }
  }
  for (var i = 0; i < length; i++) {
    sum[i] /= count;
  }
  return sum;
}

/// Cosine similarity of two embeddings; 0 when either is empty or zero.
double voiceGuardSimilarity(Float32List a, Float32List b) {
  if (a.isEmpty || a.length != b.length) return 0;
  var dot = 0.0;
  var na = 0.0;
  var nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na == 0 || nb == 0) return 0;
  return dot / math.sqrt(na * nb);
}
