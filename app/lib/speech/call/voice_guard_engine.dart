// The two inference calls behind the voice guard.
//
// 声纹: sherpa-onnx's SpeakerEmbeddingExtractor (the app already ships
// sherpa_onnx 1.13.4). The extractor is opened lazily for a model file and
// kept for later utterances.
//
// 合成音: AASIST ONNX (raw 16 kHz waveform → a bona-fide logit) run by the
// Kotlin side's ONNX Runtime over the `dsh/voice_guard` channel. Higher is
// more bona fide; a negative score means spoof.
//
// Both return null when the gate cannot run (model absent, bad wav, native
// failure): the caller then lets the utterance through (fail-open).

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'voice_guard.dart';

const _voiceGuardChannel = MethodChannel('dsh/voice_guard');

class VoiceprintEmbedder {
  VoiceprintEmbedder(this.modelPath);

  final String modelPath;
  sherpa.SpeakerEmbeddingExtractor? _extractor;

  sherpa.SpeakerEmbeddingExtractor _open() {
    final existing = _extractor;
    if (existing != null) return existing;
    sherpa.initBindings();
    final created = sherpa.SpeakerEmbeddingExtractor(
      config: sherpa.SpeakerEmbeddingExtractorConfig(model: modelPath, numThreads: 1, debug: false),
    );
    _extractor = created;
    return created;
  }

  Float32List? embedding(Uint8List wav) {
    final samples = voiceGuardSamples(wav);
    if (samples == null) return null;
    final extractor = _open();
    final stream = extractor.createStream();
    stream.acceptWaveform(samples: samples, sampleRate: 16000);
    stream.inputFinished();
    if (!extractor.isReady(stream)) return null;
    return extractor.compute(stream);
  }

  void dispose() {
    _extractor?.free();
    _extractor = null;
  }
}

final Map<String, VoiceprintEmbedder> _embedders = {};

VoiceprintEmbedder? _embedderFor(String path) {
  try {
    return _embedders.putIfAbsent(path, () => VoiceprintEmbedder(path));
  } catch (_) {
    return null;
  }
}

/// The embedding of [wav] for the voiceprint model at [modelPath], or null
/// when it cannot be computed.
Float32List? voiceGuardVoiceprintEmbedding(String modelPath, Uint8List wav) {
  try {
    return _embedderFor(modelPath)?.embedding(wav);
  } catch (_) {
    return null;
  }
}

/// AASIST's bona-fide logit for [wav] (higher = more likely a real voice), or
/// null when the native side cannot score it.
Future<double?> voiceGuardAntiSpoofScore(String modelPath, Uint8List wav) async {
  try {
    return await _voiceGuardChannel.invokeMethod<double>('antiSpoof', {'model': modelPath, 'wav': wav});
  } catch (_) {
    return null;
  }
}

/// One YAMNet class scored for an utterance: [index] into the class map.
class VoiceGuardEnvTag {
  const VoiceGuardEnvTag(this.index, this.score);

  final int index;
  final double score;
}

/// YAMNet 环境音: the top tags for [wav], or null when it cannot be scored.
Future<List<VoiceGuardEnvTag>?> voiceGuardEnvTags(String modelPath, Uint8List wav) async {
  try {
    final raw = await _voiceGuardChannel.invokeMethod<List<Object?>>('envTags', {'model': modelPath, 'wav': wav});
    if (raw == null) return null;
    return [
      for (final item in raw)
        if (item is Map)
          VoiceGuardEnvTag((item['index'] as num).toInt(), (item['score'] as num).toDouble()),
    ];
  } catch (_) {
    return null;
  }
}

/// YAMNet's class map (index,mid,display_name) → display names by index.
List<String> voiceGuardEnvClassNames(String csv) {
  final names = <String>[];
  for (final line in const LineSplitter().convert(csv).skip(1)) {
    if (line.isEmpty) continue;
    final first = line.indexOf(',');
    final second = line.indexOf(',', first + 1);
    if (first < 0 || second < 0) continue;
    var name = line.substring(second + 1).trim();
    if (name.length >= 2 && name.startsWith('"') && name.endsWith('"')) {
      name = name.substring(1, name.length - 1).replaceAll('""', '"');
    }
    names.add(name);
  }
  return names;
}

// YAMNet 人声相关类（AudioSet ontology）：对方说话时这些分最高，不是环境声。
const _envSpeechClasses = {
  'Speech', 'Conversation', 'Narration, monologue', 'Babbling',
  'Speech synthesizer', 'Male speech, man speaking',
  'Female speech, woman speaking', 'Child speech, kid speaking',
};

// 无信息量的泛类：几乎任何声音都触发，报出来等于没说。
const _envGenericClasses = {'Sound effect', 'Silence'};

/// 从 YAMNet top-5 里挑出值得报的环境声标签（最多 [limit] 个）。
///
/// 人声主导（top-1 是人声且 ≥0.5）时返回空——对方在说话，不报环境声，
/// 避免把 "Music" 等旁生类误当环境声。否则过滤人声类与泛类，
/// 只留 score ≥ [threshold] 的前 [limit] 个非人声标签。
List<String> voiceGuardPickAmbient(
  List<VoiceGuardEnvTag> tags,
  List<String> names, {
  double threshold = 0.4,
  int limit = 2,
}) {
  if (tags.isEmpty || names.isEmpty) return const [];
  final top = tags.first;
  if (top.index < names.length &&
      _envSpeechClasses.contains(names[top.index]) &&
      top.score >= 0.5) {
    return const [];
  }
  final picked = <String>[];
  for (final tag in tags) {
    if (tag.score < threshold || tag.index >= names.length) continue;
    final name = names[tag.index];
    if (_envSpeechClasses.contains(name) || _envGenericClasses.contains(name)) continue;
    if (picked.contains(name)) continue;
    picked.add(name);
    if (picked.length == limit) break;
  }
  return picked;
}
