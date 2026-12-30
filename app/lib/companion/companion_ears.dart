// 伙伴的耳朵: 陪看屏幕时听见两路声音。
//
// 手机里在播的声音（内录 AudioPlaybackCapture，复用看屏的 MediaProjection）
// 和对方说的话（麦克风，带 dBFS 门槛）都由原生侧切成 16 kHz WAV 段送来；
// 这里把它们交给端上流式 ASR 逐段转写，过滤掉幻听与重复，保留近 45 秒的
// 文字给屏幕观察的上下文。她自己的 TTS 播放期间暂停接收（防回声）。
//
// 这段链路是可选的：没有模型、没有投影或任何一步失败时它都只是“没听见”，
// 不打断看屏，也不抛错。

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../voice/streaming_asr.dart';

/// 一条已经转写出来的「听见」：手机里播的，或对方说的。
class CompanionEarLine {
  const CompanionEarLine({required this.text, required this.at, required this.playback, this.app});

  final String text;
  final DateTime at;

  /// true: 手机里在播的声音（内录）；false: 麦克风里对方说的话。
  final bool playback;

  /// 内录这条声音来自哪个应用（应用名）；不知道为 null。
  final String? app;
}

/// 最近「听见」的文本快照（手机内录台词 + 麦克风），给当轮对话上下文用。
/// 由 CompanionEars 维护；没有在听或没有内容时为空串。
final companionHeardTranscript = ValueNotifier<String>('');

class _Segment {
  const _Segment(this.playback, this.wav, this.at, [this.app]);

  final bool playback;
  final Uint8List wav;
  final DateTime at;
  final String? app;
}

/// 整段转写（非流式）：给一段 16 kHz 单声道 WAV，返回文字；null = 这条没听见。
typedef CompanionEarsTranscriber = Future<String?> Function(Uint8List wav);

class CompanionEars {
  CompanionEars({
    required Future<StreamingAsrModel?> Function() model,
    MethodChannel? channel,
    EventChannel? events,
    StreamingAsr? asr,
  }) : _model = model,
       _channel = channel ?? const MethodChannel('dsh/companion_audio'),
       _events = events ?? const EventChannel('dsh/companion_audio/events'),
       _asrOverride = asr;

  /// 保留多久以内的听见（上下文窗口）。
  static const Duration window = Duration(seconds: 45);

  /// 每段之后补喂的静音长度：分段只含人声，不含结尾静音，
  /// 识别器要等到端点才会给出最终结果。
  static const int silenceBytes = 64000; // 2 s @ 16 kHz, 16-bit mono
  static const int _maxChars = 120;

  /// 麦克风门槛（dBFS 相对电平）当前值；设置页的三档读它渲染。
  final threshold = ValueNotifier<double>(-45);

  static const _thresholdKey = 'companion_mic_threshold';

  /// 持久化的三档门槛；没存过用标准档 -45。
  static Future<double> savedMicThreshold() async =>
      (await SharedPreferences.getInstance()).getDouble(_thresholdKey) ?? -45;

  static Future<void> saveMicThreshold(double value) async =>
      (await SharedPreferences.getInstance()).setDouble(_thresholdKey, value);

  final Future<StreamingAsrModel?> Function() _model;
  final MethodChannel _channel;
  final EventChannel _events;
  final StreamingAsr? _asrOverride;

  /// 非流式（整段）转写器：非 null 时不用 StreamingAsr（读屏语音识别选了非流式或自动）。
  /// 每次转写前现取，改设置后不必重启。
  CompanionEarsTranscriber? Function()? transcriber;

  final _lines = <CompanionEarLine>[];
  final _queue = <_Segment>[];
  final _silence = Uint8List(silenceBytes);
  StreamSubscription<dynamic>? _subscription;
  StreamSubscription<StreamingAsrEvent>? _asrEvents;
  StreamingAsr? _asr;
  Completer<String?>? _final;
  bool _asrStarted = false;
  bool _running = false;
  bool _busy = false;
  bool _pausedForOwnVoice = false;
  bool _playbackOn = true;
  bool _micOn = true;
  bool _disposed = false;
  String? _error;
  String? _lastPlaybackText;
  String? _lastMicText;
  Timer? _retry;
  int _dropped = 0;

  /// 'idle' | 'listening' | 'paused' | 'unavailable'
  String get status {
    if (_disposed || !_running) return 'idle';
    if (_pausedForOwnVoice) return 'paused';
    if (_error != null) return 'unavailable';
    return 'listening';
  }

  bool get listening => status == 'listening';
  int get dropped => _dropped;
  bool get music => false;

  /// 近窗口里手机内录的台词与对方说的话，按来源标注，供观察上下文使用。
  String get transcript {
    _trim();
    if (_lines.isEmpty) return '';
    final playback = <String>[];
    final mic = <String>[];
    final apps = <String>{};
    for (final line in _lines) {
      (line.playback ? playback : mic).add(line.text);
      if (line.playback && line.app != null) apps.add(line.app!);
    }
    final from = apps.isEmpty ? '' : '（来自：${apps.join('、')}）';
    return [
      if (playback.isNotEmpty) '手机里在播$from：${playback.join(' ')}',
      if (mic.isNotEmpty) '你刚才说：${mic.join(' ')}',
    ].join('\n');
  }

  Future<void> start({bool playback = true, bool mic = true, double micThreshold = -45}) async {
    if (_disposed || _running) return;
    _running = true;
    _playbackOn = playback;
    // 内录开着就不开麦克风：同一份声音再从麦克风收一遍是重复，也白占麦。
    _micOn = mic && !playback;
    threshold.value = micThreshold;
    _error = null;
    _lines.clear();
    companionHeardTranscript.value = '';
    _queue.clear();
    _lastPlaybackText = null;
    _lastMicText = null;
    // 非流式（整段）转写：给了转写器就不用等流式模型（也不用它下载）。
    if (transcriber?.call() == null) {
      // 模型读失败（含容器先卸载）只是听不见，不抛错。
      StreamingAsrModel? model;
      try {
        model = await _model();
      } on Object {
        model = null;
      }
      if (!_running || _disposed) return;
      if (model == null) {
        _error = 'model_unavailable';
        return;
      }
      _asr ??= _asrOverride ?? StreamingAsr();
      _asrEvents ??= _asr!.events.listen(_onAsrEvent);
      try {
        await _asr!.start(model);
        _asrStarted = true;
      } catch (_) {
        _error = 'model_unavailable';
        return;
      }
    }
    _subscription ??= _events.receiveBroadcastStream().listen(_onEvent, onError: (Object _) {});
    await _startNative(playback: playback, mic: _micOn);
  }

  /// 「多久开口=实时」才开内录（手机里在播的声音）；其它档只听麦克风。
  Future<void> setPlaybackEnabled(bool on) async {
    if (_playbackOn == on) return;
    _playbackOn = on;
    _micOn = !on;
    if (!_running || _disposed) return;
    await _startNative(playback: on, mic: _micOn);
  }

  /// 三档门槛即时生效：原生只重启麦克风路，内录不动；没在听则下次 start 用新值。
  Future<void> setMicThreshold(double value) async {
    threshold.value = value;
    if (_running && !_disposed) {
      try {
        await _channel.invokeMethod<Object?>('setMicThreshold', value);
      } catch (_) {
        // 原生不在听：下次 start 用新值。
      }
    }
  }

  Future<void> _startNative({required bool playback, required bool mic}) async {
    if (!_running || _disposed) return;
    try {
      final state = await _channel.invokeMapMethod<String, Object?>('start', {
        'playback': playback,
        'mic': mic,
        'micThreshold': threshold.value,
      });
      final err = state?['playbackError'] ?? state?['micError'];
      if (err != null) _error = '$err';
      if (_error == 'projection_required') _scheduleRetry(playback, mic);
    } catch (_) {
      _error = 'channel_unavailable';
    }
  }

  /// The MediaProjection consent may arrive after watching starts; retry until
  /// it does, without spinning while the person has not granted it.
  void _scheduleRetry(bool playback, bool mic) {
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 20), () {
      if (!_running || _disposed || _error != 'projection_required') return;
      unawaited(_startNative(playback: playback, mic: mic));
    });
  }

  Future<void> stop() async {
    _retry?.cancel();
    _retry = null;
    if (!_running && !_asrStarted) return;
    _running = false;
    _queue.clear();
    _pausedForOwnVoice = false;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {
      // No listener or no native side: nothing to stop.
    }
    _asrStarted = false;
    final pending = _final;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    try {
      await _asr?.stop(finalize: false);
    } catch (_) {
      // A stopped worker is already quiet.
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _retry?.cancel();
    _retry = null;
    await stop();
    _disposed = true;
    await _subscription?.cancel();
    _subscription = null;
    await _asrEvents?.cancel();
    _asrEvents = null;
    await _asr?.dispose();
    _asr = null;
    threshold.dispose();
  }

  /// 她开始/停止说话时调用：说话期间采集到的段不分来源一律丢弃，避免把自己的回声当听见。
  void setPausedForOwnVoice(bool paused) {
    if (_pausedForOwnVoice == paused) return;
    _pausedForOwnVoice = paused;
    if (paused) _queue.clear();
  }

  void _onEvent(dynamic raw) {
    if (_disposed || !_running || raw is! Map) return;
    final kind = raw['kind'];
    if (kind != 'playback' && kind != 'mic') return;
    final wavRaw = raw['wav'];
    final Uint8List wav;
    if (wavRaw is Uint8List) {
      wav = wavRaw;
    } else if (wavRaw is List) {
      wav = Uint8List.fromList(wavRaw.cast<int>());
    } else {
      return;
    }
    final atMs = raw['at_ms'];
    final at = atMs is int ? DateTime.fromMillisecondsSinceEpoch(atMs) : DateTime.now();
    final source = raw['app'];
    if (_pausedForOwnVoice) {
      _dropped++;
      return;
    }
    _queue.add(_Segment(kind == 'playback', wav, at, source is String && source.isNotEmpty ? source : null));
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_queue.isNotEmpty && _running && !_disposed) {
        final segment = _queue.removeAt(0);
        if (_pausedForOwnVoice) {
          _dropped++;
          continue;
        }
        await _transcribe(segment);
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _transcribe(_Segment segment) async {
    final transcribe = transcriber?.call();
    if (transcribe != null) {
      try {
        final text = await transcribe(segment.wav);
        if (!_running || _disposed) return;
        if (text != null && text.trim().isNotEmpty) _accept(text, segment);
      } catch (_) {
        // 非流式这一次没听见，不算失败。
      }
      return;
    }
    final asr = _asr;
    if (asr == null || !_asrStarted) return;
    final pcm = _pcm(segment.wav);
    if (pcm == null || pcm.length < 8000) return;
    final completer = Completer<String?>();
    _final = completer;
    try {
      await asr.feed(pcm);
      await asr.feed(_silence);
      final text = await completer.future.timeout(const Duration(seconds: 8), onTimeout: () => null);
      if (!_running || _disposed) return;
      if (text == null) {
        await _restartAsr();
        return;
      }
      _accept(text, segment);
    } catch (_) {
      await _restartAsr();
    } finally {
      if (identical(_final, completer)) _final = null;
    }
  }

  Future<void> _restartAsr() async {
    _asrStarted = false;
    try {
      await _asr?.stop(finalize: false);
    } catch (_) {
      // Already stopped.
    }
    if (!_running || _disposed) return;
    StreamingAsrModel? model;
    try {
      model = await _model();
    } on Object {
      return;
    }
    if (model == null) return;
    try {
      await _asr!.start(model);
      _asrStarted = true;
    } catch (_) {
      // Stays not started; the next utterance retries.
    }
  }

  void _onAsrEvent(StreamingAsrEvent event) {
    if (event is! StreamingAsrFinal) return;
    final completer = _final;
    if (completer != null && !completer.isCompleted) completer.complete(event.text);
  }

  void _accept(String raw, _Segment segment) {
    final text = _clean(raw);
    if (text.isEmpty) return;
    // 幻听按原文查：重复字折叠会把「谢谢观看」折成「谢观看」，绕过词表。
    if (_isHallucination(raw) || _isLoop(text, segment.playback)) {
      _dropped++;
      return;
    }
    final trimmed = text.length > _maxChars ? text.substring(0, _maxChars) : text;
    debugPrint('CompanionEars: LINE ${segment.playback ? 'PLAY' : 'MIC'} $trimmed');
    _lines.add(CompanionEarLine(text: trimmed, at: segment.at, playback: segment.playback, app: segment.app));
    _trim();
    companionHeardTranscript.value = transcript;
    if (segment.playback) {
      _lastPlaybackText = trimmed;
    } else {
      _lastMicText = trimmed;
    }
  }

  bool _isLoop(String text, bool playback) {
    final last = playback ? _lastPlaybackText : _lastMicText;
    if (last == null) return false;
    final a = _bare(text);
    final b = _bare(last);
    if (a.length < 4) return a == b;
    return a == b || a.startsWith(b) || b.startsWith(a);
  }

  void _trim() {
    final newest = _lines.isEmpty ? null : _lines.last.at;
    if (newest == null) return;
    final cutoff = newest.subtract(window);
    _lines.removeWhere((line) => line.at.isBefore(cutoff));
  }

  static String _bare(String text) => text.replaceAll(RegExp(r'[\s，。！？、,.!?;；:："“”‘’（）()]'), '');

  static final _hallucinations = [
    RegExp(r'字幕|字幕由|字幕提供|字幕志愿者|由.*提供'),
    RegExp(r'谢谢观看|感谢观看|谢谢收看|感谢收看|下期再见|请不吝'),
    RegExp(r'点赞|订阅|转发|打赏|明镜|点点栏目|栏目'),
    RegExp(r'^[\s。，！？、,.!?]*$'),
    RegExp(r'^[Mm]usic$'),
  ];

  bool _isHallucination(String text) => _hallucinations.any((pattern) => pattern.hasMatch(text));

  static String _clean(String text) {
    // 小模型常见的重复字（“限限限定”）：三个以上相同字符才折成一个（“谢谢”不该被折）。
    var out = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    out = out.replaceAllMapped(RegExp(r'(.)\1{2,}'), (m) => m.group(1)!);
    return out;
  }

  static Uint8List? _pcm(Uint8List wav) {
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
}
