// 非流式（整段）读屏语音识别：sherpa-onnx OfflineRecognizer，SenseVoice / Paraformer。
//
// 一段 VAD 切好的 16 kHz 单声道 PCM16 整段送进去，一次给出文字（比流式准，但
// 要等这一整段说完）。耗时在后台 isolate，不卡 UI。

import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

class OfflineAsrModel {
  const OfflineAsrModel({required this.model, required this.tokens, required this.type});
  final String model;
  final String tokens;

  /// sherpa-onnx 的 modelType：'sense_voice' | 'paraformer'。
  final String type;
}

class OfflineAsr {
  /// [pcm16le]：16 kHz 单声道 PCM16（无 WAV 头）。
  static Future<String> transcribe(OfflineAsrModel model, Uint8List pcm16le) =>
      Isolate.run(() => _transcribeSync(model.model, model.tokens, model.type, pcm16le));
}

String _transcribeSync(String modelPath, String tokens, String type, Uint8List pcm16le) {
  sherpa.initBindings();
  final model = type == 'paraformer'
      ? sherpa.OfflineModelConfig(
          paraformer: sherpa.OfflineParaformerModelConfig(model: modelPath),
          tokens: tokens,
          modelType: 'paraformer',
          numThreads: 2,
          debug: false,
        )
      : sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: modelPath,
            language: 'zh',
            useInverseTextNormalization: true,
          ),
          tokens: tokens,
          modelType: 'sense_voice',
          numThreads: 2,
          debug: false,
        );
  final recognizer = sherpa.OfflineRecognizer(sherpa.OfflineRecognizerConfig(model: model));
  try {
    final stream = recognizer.createStream();
    try {
      final data = ByteData.sublistView(pcm16le);
      final samples = Float32List(pcm16le.length ~/ 2);
      for (var i = 0; i < samples.length; i++) {
        samples[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
      }
      stream.acceptWaveform(samples: samples, sampleRate: 16000);
      recognizer.decode(stream);
      return recognizer.getResult(stream).text.trim();
    } finally {
      stream.free();
    }
  } finally {
    recognizer.free();
  }
}

/// 从 16 kHz 单声道 16-bit WAV 里取出 PCM 数据（与 CompanionEars 的解析一致）。
Uint8List? wavPcm16(Uint8List wav) {
  if (wav.length < 44) return null;
  final data = ByteData.sublistView(wav);
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final id = String.fromCharCodes(wav.sublist(offset, offset + 4));
    var size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'data') {
      if (size == 0 || size == 0xFFFFFFFF || body + size > wav.length) size = wav.length - body;
      return Uint8List.sublistView(wav, body, body + size);
    }
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  return null;
}
