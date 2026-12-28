// State for 人声门槛 (voice guard): the two models' download state, and the
// enrolled voiceprint template (kept on this phone only).
//
// The model states mirror state/streaming_asr_model_state.dart: checking →
// absent → downloading → verifying → ready, or failed. `blocked` is kept for
// a trial that crashed (not set by this first cut).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../speech/call/voice_guard_models.dart';

enum VoiceGuardModelStatus { checking, absent, downloading, verifying, ready, blocked, failed }

class VoiceGuardModelState {
  const VoiceGuardModelState({
    this.status = VoiceGuardModelStatus.checking,
    this.doneBytes = 0,
    this.totalBytes = 0,
    this.path,
    this.error,
  });

  final VoiceGuardModelStatus status;
  final int doneBytes;
  final int totalBytes;

  /// The model file when [status] is ready.
  final String? path;
  final Object? error;

  double get fraction => totalBytes == 0 ? 0 : (doneBytes / totalBytes).clamp(0, 1);
  bool get busy => status == VoiceGuardModelStatus.downloading || status == VoiceGuardModelStatus.verifying;
  bool get ready => status == VoiceGuardModelStatus.ready;
}

class VoiceGuardModelController extends Notifier<VoiceGuardModelState> {
  VoiceGuardModelController(this.spec);

  final VoiceGuardModelSpec spec;
  Future<VoiceGuardModelStore>? _store;

  @override
  VoiceGuardModelState build() {
    _store = _open();
    unawaited(_refresh());
    return VoiceGuardModelState(totalBytes: spec.bytes);
  }

  Future<VoiceGuardModelStore> _open() async {
    final support = await getApplicationSupportDirectory();
    return VoiceGuardModelStore(Directory('${support.path}/speech/voice-guard/${spec.id}'), spec);
  }

  Future<void> _refresh() async {
    try {
      final store = await _store!;
      final ready = await store.installed();
      final done = ready ? spec.bytes : await store.downloadedBytes();
      if (!ref.mounted) return;
      state = VoiceGuardModelState(
        status: ready ? VoiceGuardModelStatus.ready : VoiceGuardModelStatus.absent,
        doneBytes: done,
        totalBytes: spec.bytes,
        path: ready ? spec.paths(store.directory.path).first : null,
      );
    } catch (error) {
      if (ref.mounted) {
        state = VoiceGuardModelState(status: VoiceGuardModelStatus.failed, totalBytes: spec.bytes, error: error);
      }
    }
  }

  Future<void> refresh() => _refresh();

  Future<void> download() async {
    if (state.busy) return;
    state = VoiceGuardModelState(status: VoiceGuardModelStatus.downloading, totalBytes: spec.bytes);
    try {
      final store = await _store!;
      await store.download(
        onProgress: (progress) {
          if (!ref.mounted) return;
          state = VoiceGuardModelState(
            status: progress.phase == VoiceGuardDownloadPhase.downloading
                ? VoiceGuardModelStatus.downloading
                : VoiceGuardModelStatus.verifying,
            doneBytes: progress.doneBytes,
            totalBytes: progress.totalBytes,
          );
        },
      );
      if (ref.mounted) await _refresh();
    } on VoiceGuardDownloadCancelled {
      if (ref.mounted) await _refresh();
    } catch (error) {
      if (ref.mounted) {
        state = VoiceGuardModelState(status: VoiceGuardModelStatus.failed, totalBytes: spec.bytes, error: error);
      }
    }
  }

  Future<void> cancel() async {
    try {
      await (await _store!).cancel();
    } catch (_) {
      // Stopping is best effort; refresh shows where it really is.
    }
    if (ref.mounted) await _refresh();
  }

  Future<void> delete() async {
    try {
      await (await _store!).delete();
    } catch (_) {
      // Same as cancel: the next refresh tells the truth.
    }
    if (ref.mounted) await _refresh();
  }
}

final voiceGuardVoiceprintModelProvider = NotifierProvider<VoiceGuardModelController, VoiceGuardModelState>(
  () => VoiceGuardModelController(voiceGuardVoiceprintModel),
);

final voiceGuardAntiSpoofModelProvider = NotifierProvider<VoiceGuardModelController, VoiceGuardModelState>(
  () => VoiceGuardModelController(voiceGuardAntiSpoofModel),
);

final voiceGuardEnvSoundModelProvider = NotifierProvider<VoiceGuardModelController, VoiceGuardModelState>(
  () => VoiceGuardModelController(voiceGuardEnvSoundModel),
);

/// The enrolled voiceprint template: the average embedding. Stored as base64
/// float32 in SharedPreferences — this phone only, never uploaded.
class VoiceprintTemplateController extends Notifier<Float32List?> {
  static const _key = 'speech_voice_guard_template_v1';

  @override
  Float32List? build() {
    unawaited(_load());
    return null;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return;
      final bytes = base64Decode(raw);
      final out = Float32List(bytes.length ~/ 4);
      final view = ByteData.sublistView(bytes);
      for (var i = 0; i < out.length; i++) {
        out[i] = view.getFloat32(i * 4, Endian.little);
      }
      if (ref.mounted && out.isNotEmpty) state = out;
    } catch (_) {
      // Unreadable: treat as not enrolled.
    }
  }

  Future<void> save(Float32List embedding) async {
    state = embedding;
    final bytes = Uint8List.view(embedding.buffer, embedding.offsetInBytes, embedding.lengthInBytes);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, base64Encode(bytes));
  }

  Future<void> clear() async {
    state = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}

final voiceprintTemplateProvider = NotifierProvider<VoiceprintTemplateController, Float32List?>(
  VoiceprintTemplateController.new,
);
