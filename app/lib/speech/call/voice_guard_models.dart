// The two models the voice guard needs, and where they live on the phone.
//
// Each is one pinned file (byte count + SHA-256) fetched from the hosts here.
// The layout follows voice/streaming_asr_download.dart: a `.part` file while
// it comes in, a check before it takes its name.
//
// 声纹模型: 3D-Speaker CAM++ (sherpa-onnx speaker embedding), 28.3 MB.
// 合成音检测模型: AASIST (raw-wave anti-spoof), 1.6 MB.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

class VoiceGuardModelFile {
  const VoiceGuardModelFile(this.name, this.bytes, this.sha256);

  final String name;
  final int bytes;
  final String sha256;
}

class VoiceGuardModelSpec {
  const VoiceGuardModelSpec({
    required this.id,
    required this.files,
    required this.hosts,
    required this.repository,
  });

  final String id;
  final List<VoiceGuardModelFile> files;

  /// Tried in order for each file.
  final List<String> hosts;

  /// Path after the host, e.g. `k2-fsa/sherpa-onnx/releases/download/...`.
  final String repository;

  int get bytes => files.fold(0, (sum, file) => sum + file.bytes);
  Uri url(String host, VoiceGuardModelFile file) => Uri.parse('$host/$repository/${file.name}');
  List<String> paths(String directory) => [for (final file in files) '$directory/${file.name}'];
}

const voiceGuardVoiceprintModel = VoiceGuardModelSpec(
  id: 'voiceprint',
  hosts: ['https://github.com'],
  repository: 'k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models',
  files: [
    VoiceGuardModelFile(
      '3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx',
      28281139,
      'e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25',
    ),
  ],
);

const voiceGuardAntiSpoofModel = VoiceGuardModelSpec(
  id: 'antiSpoof',
  hosts: ['https://huggingface.co', 'https://hf-mirror.com'],
  repository: 'SpeechAntiSpoofingBenchmarks/AASIST/resolve/main',
  files: [
    VoiceGuardModelFile(
      'aasist.onnx',
      1615195,
      '130e536266b7c537f9a13029e1612a9f392fd1cc827783683b6d1c062a3db5e1',
    ),
  ],
);

// 环境音识别: YAMNet (AudioSet, 521 classes), waveform-in ONNX exported
// with its log-mel front end in the graph; the CSV maps class index to name.
const voiceGuardEnvSoundModel = VoiceGuardModelSpec(
  id: 'envSound',
  hosts: ['https://huggingface.co', 'https://hf-mirror.com'],
  repository: 'bragigmbh/yamnet-onnx/resolve/main',
  files: [
    VoiceGuardModelFile(
      'yamnet_wave15600.onnx',
      16061896,
      'eeb6971b50009526c918a324b8816c83b266856830c375cb3181efbce0f727a3',
    ),
    VoiceGuardModelFile(
      'yamnet_class_map.csv',
      14096,
      'cdf24d193e196d9e95912a2667051ae203e92a2ba09449218ccb40ef787c6df2',
    ),
  ],
);

enum VoiceGuardDownloadPhase { downloading, verifying }

class VoiceGuardDownloadProgress {
  const VoiceGuardDownloadProgress(this.phase, this.doneBytes, this.totalBytes);
  final VoiceGuardDownloadPhase phase;
  final int doneBytes;
  final int totalBytes;
}

class VoiceGuardDownloadCancelled implements Exception {
  const VoiceGuardDownloadCancelled();
}

/// One model on disk: its files, downloaded (resumable) from the spec.
class VoiceGuardModelStore {
  VoiceGuardModelStore(this.directory, this.spec);

  final Directory directory;
  final VoiceGuardModelSpec spec;
  Future<void>? _running;
  Future<void>? _deleting;
  bool _cancelled = false;
  HttpClient? _client;

  File _file(VoiceGuardModelFile file) => File('${directory.path}/${file.name}');
  File _part(VoiceGuardModelFile file) => File('${directory.path}/${file.name}.part');

  /// Every file is there at its pinned size (each was checked as it landed).
  Future<bool> installed() async {
    for (final file in spec.files) {
      final local = _file(file);
      if (!await local.exists() || await local.length() != file.bytes) return false;
    }
    return true;
  }

  /// The first file's path when all files are installed.
  Future<String?> installedPath() async => await installed() ? spec.paths(directory.path).first : null;

  /// Bytes already here: whole files and the parts of the one under way.
  Future<int> downloadedBytes() async {
    var done = 0;
    for (final file in spec.files) {
      final local = _file(file);
      final part = _part(file);
      if (await local.exists()) {
        done += await local.length();
      } else if (await part.exists()) {
        done += await part.length();
      }
    }
    return done;
  }

  Future<void> download({void Function(VoiceGuardDownloadProgress)? onProgress}) {
    final deleting = _deleting;
    if (deleting != null) return deleting.then((_) => download(onProgress: onProgress));
    final running = _running;
    if (running != null) return running;
    _cancelled = false;
    late final Future<void> run;
    run = _download(onProgress).whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
    _running = run;
    return run;
  }

  Future<void> cancel() async {
    _cancelled = true;
    _client?.close(force: true);
    try {
      await _running;
    } catch (_) {
      // The download reports its own end; cancelling only waits for it.
    }
  }

  Future<void> delete() {
    final deleting = _deleting;
    if (deleting != null) return deleting;
    late final Future<void> run;
    run =
        (() async {
          await cancel();
          if (await directory.exists()) await directory.delete(recursive: true);
        })().whenComplete(() {
          if (identical(_deleting, run)) _deleting = null;
        });
    _deleting = run;
    return run;
  }

  void _checkCancelled() {
    if (_cancelled) throw const VoiceGuardDownloadCancelled();
  }

  Future<void> _download(void Function(VoiceGuardDownloadProgress)? progress) async {
    try {
      await directory.create(recursive: true);
      var before = 0;
      for (final file in spec.files) {
        final local = _file(file);
        if (!await local.exists() || await local.length() != file.bytes) {
          await _fetchFile(file, before, progress);
          _checkCancelled();
          progress?.call(
            VoiceGuardDownloadProgress(VoiceGuardDownloadPhase.verifying, before + file.bytes, spec.bytes),
          );
          final part = _part(file).path;
          final digest = (await sha256.bind(File(part).openRead()).first).toString();
          _checkCancelled();
          if (digest != file.sha256) {
            await File(part).delete();
            throw FormatException('Voice guard model checksum mismatch: ${file.name}');
          }
          await File(part).rename(local.path);
        }
        before += file.bytes;
      }
    } catch (error) {
      if (_cancelled) throw const VoiceGuardDownloadCancelled();
      rethrow;
    }
  }

  /// [file] into its `.part` from the first host that serves it.
  Future<void> _fetchFile(
    VoiceGuardModelFile file,
    int before,
    void Function(VoiceGuardDownloadProgress)? progress,
  ) async {
    Object? failure;
    for (final host in spec.hosts) {
      try {
        await _fetch(spec.url(host, file), file, before, progress);
        return;
      } catch (error) {
        if (_cancelled) rethrow;
        failure = error;
      }
    }
    throw failure!;
  }

  Future<void> _fetch(
    Uri url,
    VoiceGuardModelFile file,
    int before,
    void Function(VoiceGuardDownloadProgress)? progress,
  ) async {
    final part = _part(file);
    var offset = await part.exists() ? await part.length() : 0;
    if (offset > file.bytes) offset = 0;
    if (offset == file.bytes) return;
    _checkCancelled();
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(url);
      if (offset > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      final response = await request.close().timeout(const Duration(seconds: 30));
      _checkCancelled();
      if (response.statusCode == HttpStatus.ok) {
        offset = 0; // The server ignored the range: start over.
      } else if (response.statusCode != HttpStatus.partialContent) {
        throw HttpException('HTTP ${response.statusCode}', uri: url);
      }
      final output = await part.open(mode: offset == 0 ? FileMode.write : FileMode.append);
      var done = offset;
      var tooLong = false;
      var reportedAt = -250;
      final clock = Stopwatch()..start();
      try {
        await for (final bytes in response.timeout(const Duration(seconds: 30))) {
          _checkCancelled();
          if (done + bytes.length > file.bytes) {
            tooLong = true;
            break;
          }
          await output.writeFrom(bytes);
          done += bytes.length;
          if (clock.elapsedMilliseconds - reportedAt >= 250) {
            reportedAt = clock.elapsedMilliseconds;
            progress?.call(
              VoiceGuardDownloadProgress(VoiceGuardDownloadPhase.downloading, before + done, spec.bytes),
            );
          }
        }
      } finally {
        await output.close();
      }
      if (tooLong) {
        await part.delete();
        throw HttpException('Larger than expected: ${file.name}', uri: url);
      }
      if (done != file.bytes) throw HttpException('Incomplete ${file.name}', uri: url);
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
    }
  }
}
