import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../voice/screen_asr_models.dart';

/// 读屏语音识别（伙伴耳朵）用哪种模型：
/// - [streaming]：用本页下载的流式模型（边听边转）；
/// - [offline]：用本页下载的非流式模型（整段转写）；
/// - [auto]：跟随「识别方式」设置的自动模式，但不用上面两份本地模型。
enum ScreenAsrMode { streaming, offline, auto }

class ScreenAsrSettings {
  const ScreenAsrSettings({
    this.mode = ScreenAsrMode.streaming,
    this.streamingModel = screenAsrDefaultStreamingId,
    this.offlineModel = screenAsrDefaultOfflineId,
  });

  final ScreenAsrMode mode;
  final String streamingModel;
  final String offlineModel;

  ScreenAsrSettings copyWith({ScreenAsrMode? mode, String? streamingModel, String? offlineModel}) => ScreenAsrSettings(
    mode: mode ?? this.mode,
    streamingModel: streamingModel ?? this.streamingModel,
    offlineModel: offlineModel ?? this.offlineModel,
  );
}

class ScreenAsrSettingsController extends Notifier<ScreenAsrSettings> {
  static const modeKey = 'screen_asr_mode';
  static const streamingKey = 'screen_asr_streaming_model';
  static const offlineKey = 'screen_asr_offline_model';

  late Future<void> _loaded;

  @override
  ScreenAsrSettings build() {
    _loaded = _load();
    return const ScreenAsrSettings();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final mode = ScreenAsrMode.values.firstWhere(
        (m) => m.name == prefs.getString(modeKey),
        orElse: () => ScreenAsrMode.streaming,
      );
      state = ScreenAsrSettings(
        mode: mode,
        streamingModel: prefs.getString(streamingKey) ?? screenAsrDefaultStreamingId,
        offlineModel: prefs.getString(offlineKey) ?? screenAsrDefaultOfflineId,
      );
    } catch (_) {
      // Unreadable preferences: keep the defaults for this run.
    }
  }

  Future<void> ready() => _loaded;

  Future<void> setMode(ScreenAsrMode mode) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(mode: mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(modeKey, mode.name);
  }

  Future<void> setStreamingModel(String id) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(streamingModel: id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(streamingKey, id);
  }

  Future<void> setOfflineModel(String id) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(offlineModel: id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(offlineKey, id);
  }
}

final screenAsrSettingsProvider = NotifierProvider<ScreenAsrSettingsController, ScreenAsrSettings>(
  ScreenAsrSettingsController.new,
);
