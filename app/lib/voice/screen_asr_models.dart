// 读屏语音识别（伙伴耳朵）可选的本地 ASR 模型目录。
//
// 流式（streaming）与整段（offline）各有两个候选：每个候选写清好处/坏处，
// 由用户在 设置 › 语音 › 读屏语音识别模型 里自行选一个下载。
// 文件大小、SHA-256 与 Hugging Face 上的固定修订钉死，下载时逐个校验。

import 'streaming_asr_model.dart';

enum ScreenAsrModelKind { streaming, offline }

class ScreenAsrModelFile {
  const ScreenAsrModelFile(this.name, this.bytes, this.sha256);
  final String name;
  final int bytes;
  final String sha256;
}

class ScreenAsrModelSpec {
  const ScreenAsrModelSpec({
    required this.id,
    required this.kind,
    required this.name,
    required this.pros,
    required this.cons,
    required this.repository,
    required this.revision,
    this.offlineType = '',
    this.encoder,
    this.decoder,
    this.joiner,
    this.model,
    this.tokens,
  });

  final String id;
  final ScreenAsrModelKind kind;
  final String name;

  /// 好处：一句话给挑模型的人看。
  final String pros;

  /// 坏处：一句话给挑模型的人看。
  final String cons;
  final String repository;
  final String revision;

  /// 非流式模型的家族（sherpa-onnx 的 modelType）：'sense_voice' | 'paraformer'。
  final String offlineType;

  // 流式 zipformer 的四件套。
  final ScreenAsrModelFile? encoder;
  final ScreenAsrModelFile? decoder;
  final ScreenAsrModelFile? joiner;

  // 非流式（SenseVoice / Paraformer）的 model.onnx + tokens.txt。
  final ScreenAsrModelFile? model;
  final ScreenAsrModelFile? tokens;

  List<ScreenAsrModelFile> get files => kind == ScreenAsrModelKind.streaming
      ? [encoder!, decoder!, joiner!, tokens!]
      : [model!, tokens!];

  int get bytes => files.fold(0, (sum, file) => sum + file.bytes);

  StreamingAsrModel streamingPaths(String directory) => StreamingAsrModel(
    encoder: '$directory/${encoder!.name}',
    decoder: '$directory/${decoder!.name}',
    joiner: '$directory/${joiner!.name}',
    tokens: '$directory/${tokens!.name}',
  );
}

const screenAsrDefaultStreamingId = 'zipformer-zh-int8-2025-06-30';
const screenAsrDefaultOfflineId = 'sense-voice-int8-2025-09-09';

const screenAsrStreamingModels = <ScreenAsrModelSpec>[
  ScreenAsrModelSpec(
    id: screenAsrDefaultStreamingId,
    kind: ScreenAsrModelKind.streaming,
    name: 'Zipformer 中文 int8 · 2025-06-30',
    pros: '中文最准的一版流式模型，体积最小（约 167 MB），边听边转、延迟低',
    cons: '只认中文，英文听不准',
    repository: 'csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30',
    revision: 'a65c41b60ff6b0a4da38b0e64eabf038861c2318',
    encoder: ScreenAsrModelFile(
      'encoder.int8.onnx',
      161141793,
      '5ac51e27981bb4dab01bb9be4958453ba50c3b61c063ddda0eab23fd3671aa4f',
    ),
    decoder: ScreenAsrModelFile(
      'decoder.onnx',
      5165083,
      '06522ad63cec0fdf6809f4e1db9bb4f7d710c34582e3b35db62ac60eccafac7e',
    ),
    joiner: ScreenAsrModelFile(
      'joiner.int8.onnx',
      1033416,
      'b34584dc6f561089e1d747fedebb3765f2caa72c927ef54d7ca55e5ae40a814b',
    ),
    tokens: ScreenAsrModelFile(
      'tokens.txt',
      20628,
      '6193c7ea1c96d0d9a1e9652789b40d13a8a913b434a5451e93158f5a09fd6652',
    ),
  ),
  ScreenAsrModelSpec(
    id: 'zipformer-bilingual-zh-en-2023-02-20',
    kind: ScreenAsrModelKind.streaming,
    name: 'Zipformer 中英双语 int8 · 2023-02-20',
    pros: '中英双语，中文里夹英文也认；训练语料里中英混杂更常见',
    cons: '2023 年的旧模型，中文准确率不如上面的 2025 版；更大（约 198 MB）',
    repository: 'csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20',
    revision: '98590b7ed6443e77b714204da2757d75e1a642f4',
    encoder: ScreenAsrModelFile(
      'encoder-epoch-99-avg-1.int8.onnx',
      181895032,
      '8fa764187a261844f859d7143ebaa563af5d10adfece4c18a8f414c88cba2a9b',
    ),
    decoder: ScreenAsrModelFile(
      'decoder-epoch-99-avg-1.int8.onnx',
      13091040,
      '1a70c593d71e53f023f5f55b0b4cfff5055abb786ee3992e5f63dc2e273cc4fa',
    ),
    joiner: ScreenAsrModelFile(
      'joiner-epoch-99-avg-1.int8.onnx',
      3228404,
      '1ed689c5ed19dbaa725d9d191bb4822b5f4855a39e1ffd28cbc1f340d25b2ee0',
    ),
    tokens: ScreenAsrModelFile(
      'tokens.txt',
      56317,
      'a8e0e4ec53810e433789b54a5c0134a7eaa2ffca595a6334d54c00da858841d3',
    ),
  ),
];

const screenAsrOfflineModels = <ScreenAsrModelSpec>[
  ScreenAsrModelSpec(
    id: screenAsrDefaultOfflineId,
    kind: ScreenAsrModelKind.offline,
    name: 'SenseVoice 多语言 int8 · 2025-09-09',
    pros: '整段转写，中文准确率最高（比流式好一档）；中英日韩粤多语言，自带标点',
    cons: '要等这一段说完才出字（有整段延迟）；约 237 MB',
    repository: 'csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09',
    revision: '355f4d4884d8afd08aef04b9007a8556d7b463b2',
    offlineType: 'sense_voice',
    model: ScreenAsrModelFile(
      'model.int8.onnx',
      237115547,
      '12ca1a2ae7ecf3e0019ef2822307ee0b5cadc9196569e379b4c4026f8205276d',
    ),
    tokens: ScreenAsrModelFile(
      'tokens.txt',
      315894,
      'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc',
    ),
  ),
  ScreenAsrModelSpec(
    id: 'paraformer-zh-small-2024-03-09',
    kind: ScreenAsrModelKind.offline,
    name: 'Paraformer 中文 small int8 · 2024-03-09',
    pros: '很小的整段模型（约 78 MB），下载快、省内存；中文够用',
    cons: '只认中文（含口音）；准确率比 SenseVoice 差一档',
    repository: 'csukuangfj/sherpa-onnx-paraformer-zh-small-2024-03-09',
    revision: '63ddc3cd0f2810b68289a7b3876e62ef5d53d6df',
    offlineType: 'paraformer',
    model: ScreenAsrModelFile(
      'model.int8.onnx',
      81828675,
      '3ef6c19369b912f7caf3cef8e545c5ccd1a33d9d7ec792a46668dc41c4b229ec',
    ),
    tokens: ScreenAsrModelFile(
      'tokens.txt',
      75352,
      '4b2d964e18b9cf139b473003b6698fb2ed9a2a5ec55b93daa677b28f578897aa',
    ),
  ),
];

List<ScreenAsrModelSpec> screenAsrModelsOf(ScreenAsrModelKind kind) =>
    kind == ScreenAsrModelKind.streaming ? screenAsrStreamingModels : screenAsrOfflineModels;

ScreenAsrModelSpec? screenAsrSpecById(String id) {
  for (final spec in screenAsrStreamingModels) {
    if (spec.id == id) return spec;
  }
  for (final spec in screenAsrOfflineModels) {
    if (spec.id == id) return spec;
  }
  return null;
}
