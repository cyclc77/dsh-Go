import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../voice/screen_asr_download.dart';
import '../voice/screen_asr_models.dart';
import '../voice/streaming_asr_download.dart';

enum ScreenAsrModelStatus { checking, absent, downloading, verifying, ready, cancelling, deleting, failed }

class ScreenAsrModelState {
  const ScreenAsrModelState({
    this.status = ScreenAsrModelStatus.checking,
    this.doneBytes = 0,
    this.totalBytes = 0,
    this.error,
  });

  final ScreenAsrModelStatus status;
  final int doneBytes;
  final int totalBytes;
  final Object? error;

  double get fraction => totalBytes == 0 ? 0 : (doneBytes / totalBytes).clamp(0, 1);
  bool get busy => switch (status) {
    ScreenAsrModelStatus.absent || ScreenAsrModelStatus.ready || ScreenAsrModelStatus.failed => false,
    _ => true,
  };
}

/// 一个读屏语音识别模型的下载/安装状态（按 spec id）。
final screenAsrModelProvider = NotifierProvider.family<ScreenAsrModelController, ScreenAsrModelState, String>(
  ScreenAsrModelController.new,
);

class ScreenAsrModelController extends Notifier<ScreenAsrModelState> {
  ScreenAsrModelController(this.id);

  final String id;
  ScreenAsrModelSpec get spec => screenAsrSpecById(id)!;
  int _generation = 0;

  Future<ScreenAsrStore> _store() async {
    final support = await getApplicationSupportDirectory();
    return ScreenAsrStore(Directory('${support.path}/speech/screen-asr/$id'), spec);
  }

  @override
  ScreenAsrModelState build() {
    final generation = ++_generation;
    unawaited(_refresh(generation));
    return ScreenAsrModelState(totalBytes: screenAsrSpecById(id)?.bytes ?? 0);
  }

  bool _alive(int generation) => ref.mounted && generation == _generation;

  Future<void> refresh() {
    if (state.busy) return Future.value();
    return _refresh(++_generation);
  }

  Future<void> _refresh(int generation) async {
    try {
      final store = await _store();
      final ready = await store.installed();
      final done = ready ? spec.bytes : await store.downloadedBytes();
      if (!_alive(generation)) return;
      state = ScreenAsrModelState(
        status: ready ? ScreenAsrModelStatus.ready : ScreenAsrModelStatus.absent,
        doneBytes: done,
        totalBytes: spec.bytes,
      );
    } catch (error) {
      if (_alive(generation)) state = ScreenAsrModelState(status: ScreenAsrModelStatus.failed, error: error);
    }
  }

  Future<void> download() async {
    if (state.busy) return;
    final generation = ++_generation;
    state = ScreenAsrModelState(status: ScreenAsrModelStatus.downloading, totalBytes: spec.bytes);
    try {
      final store = await _store();
      await store.download(
        onProgress: (progress) {
          if (!_alive(generation)) return;
          state = ScreenAsrModelState(
            status: switch (progress.phase) {
              StreamingAsrDownloadPhase.downloading => ScreenAsrModelStatus.downloading,
              StreamingAsrDownloadPhase.verifying => ScreenAsrModelStatus.verifying,
            },
            doneBytes: progress.doneBytes,
            totalBytes: progress.totalBytes,
          );
        },
      );
      if (!_alive(generation)) return;
      state = ScreenAsrModelState(status: ScreenAsrModelStatus.ready, doneBytes: spec.bytes, totalBytes: spec.bytes);
    } on StreamingAsrDownloadCancelled {
      if (_alive(generation)) await _refresh(generation);
    } catch (error) {
      if (_alive(generation)) {
        state = ScreenAsrModelState(
          status: ScreenAsrModelStatus.failed,
          doneBytes: state.doneBytes,
          totalBytes: spec.bytes,
          error: error,
        );
      }
    }
  }

  Future<void> cancel() async {
    final generation = ++_generation;
    state = ScreenAsrModelState(status: ScreenAsrModelStatus.cancelling, totalBytes: spec.bytes);
    try {
      await (await _store()).cancel();
      if (_alive(generation)) await _refresh(generation);
    } catch (error) {
      if (_alive(generation)) state = ScreenAsrModelState(status: ScreenAsrModelStatus.failed, error: error);
    }
  }

  Future<void> delete() async {
    final generation = ++_generation;
    state = ScreenAsrModelState(status: ScreenAsrModelStatus.deleting, totalBytes: spec.bytes);
    try {
      await (await _store()).delete();
      if (_alive(generation)) {
        state = ScreenAsrModelState(status: ScreenAsrModelStatus.absent, totalBytes: spec.bytes);
      }
    } catch (error) {
      if (_alive(generation)) state = ScreenAsrModelState(status: ScreenAsrModelStatus.failed, error: error);
    }
  }
}

/// 已安装的读屏模型路径（供 CompanionEars 的「非流式」分支取用）。
Future<ScreenAsrStore?> screenAsrInstalledStore(String id) async {
  final spec = screenAsrSpecById(id);
  if (spec == null) return null;
  final support = await getApplicationSupportDirectory();
  final store = ScreenAsrStore(Directory('${support.path}/speech/screen-asr/$id'), spec);
  return await store.installed() ? store : null;
}
