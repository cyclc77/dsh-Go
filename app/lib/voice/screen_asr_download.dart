// 读屏语音识别模型（流式 / 非流式）的通用下载：按 ScreenAsrModelSpec 的文件清单
// 逐个抓取、断点续传、按 SHA-256 校验。和 streaming_asr_download 的 store 同一套
// 纪律：同一目录只有一个写者，取消保留 .part，删除等写者结束。

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import 'screen_asr_models.dart';
import 'streaming_asr_download.dart'
    show StreamingAsrDownloadCancelled, StreamingAsrDownloadPhase, StreamingAsrDownloadProgress;

class ScreenAsrStore {
  ScreenAsrStore(this.directory, this.spec);

  final Directory directory;
  final ScreenAsrModelSpec spec;

  Future<void>? _running;
  Future<void>? _deleting;
  HttpClient? _client;
  bool _cancelled = false;

  File _file(ScreenAsrModelFile file) => File('${directory.path}/${file.name}');
  File _part(ScreenAsrModelFile file) => File('${directory.path}/${file.name}.part');

  Future<bool> installed() async {
    for (final file in spec.files) {
      final local = _file(file);
      if (!await local.exists() || await local.length() != file.bytes) return false;
    }
    return true;
  }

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

  Future<void> download({void Function(StreamingAsrDownloadProgress)? onProgress}) {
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
    run = (() async {
      await cancel();
      if (await directory.exists()) await directory.delete(recursive: true);
    })().whenComplete(() {
      if (identical(_deleting, run)) _deleting = null;
    });
    _deleting = run;
    return run;
  }

  void _checkCancelled() {
    if (_cancelled) throw StreamingAsrDownloadCancelled();
  }

  Future<void> _download(void Function(StreamingAsrDownloadProgress)? progress) async {
    try {
      await directory.create(recursive: true);
      var before = 0;
      for (final file in spec.files) {
        final local = _file(file);
        if (!await local.exists() || await local.length() != file.bytes) {
          await _fetchFile(file, before, progress);
          _checkCancelled();
          progress?.call(
            StreamingAsrDownloadProgress(StreamingAsrDownloadPhase.verifying, before + file.bytes, spec.bytes),
          );
          final part = _part(file).path;
          final digest = await Isolate.run(() async => (await sha256.bind(File(part).openRead()).first).toString());
          _checkCancelled();
          if (digest != file.sha256) {
            await File(part).delete();
            throw FormatException('Screen ASR model checksum mismatch: ${file.name}');
          }
          await File(part).rename(local.path);
        }
        before += file.bytes;
      }
    } catch (error) {
      if (_cancelled) throw StreamingAsrDownloadCancelled();
      rethrow;
    }
  }

  Future<void> _fetchFile(
    ScreenAsrModelFile file,
    int before,
    void Function(StreamingAsrDownloadProgress)? progress,
  ) async {
    Object? failure;
    for (final host in const ['https://huggingface.co', 'https://hf-mirror.com']) {
      try {
        await _fetch(Uri.parse('$host/${spec.repository}/resolve/${spec.revision}/${file.name}'), file, before, progress);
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
    ScreenAsrModelFile file,
    int before,
    void Function(StreamingAsrDownloadProgress)? progress,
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
              StreamingAsrDownloadProgress(StreamingAsrDownloadPhase.downloading, before + done, spec.bytes),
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
