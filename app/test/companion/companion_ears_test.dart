// 伙伴耳朵的行为：两路转写按来源进上下文、幻听与重复过滤、防回声、
// 窗口裁剪、重复字折叠、投影未授权与恢复。识别器用可注入的假 decoder
// （真 sherpa 需要模型文件），原生两路用 mock 通道模拟。

import 'dart:typed_data';

import 'package:dsh_app/companion/companion_ears.dart';
import 'package:dsh_app/voice/streaming_asr.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methods = MethodChannel('dsh/companion_audio');
  const events = EventChannel('dsh/companion_audio/events');
  const model = StreamingAsrModel.system();

  late TestDefaultBinaryMessenger messenger;
  MockStreamHandlerEventSink? sink;
  late Map<String, Object?> startReply;
  var stops = 0;
  Map<String, Object?>? lastStartArgs;
  List<Object?> micThresholdCalls = [];

  setUp(() {
    messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    companionHeardTranscript.value = '';
    sink = null;
    stops = 0;
    lastStartArgs = null;
    micThresholdCalls = [];
    startReply = {'status': 'listening', 'playback': true, 'mic': true};
    messenger.setMockMethodCallHandler(methods, (call) async {
      switch (call.method) {
        case 'start':
          lastStartArgs = (call.arguments as Map).cast<String, Object?>();
          return startReply;
        case 'state':
          return startReply;
        case 'setMicThreshold':
          micThresholdCalls.add(call.arguments);
          return startReply;
        case 'stop':
          stops++;
          return {'status': 'idle'};
      }
      return null;
    });
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (arguments, eventSink) => sink = eventSink,
        onCancel: (arguments) => sink = null,
      ),
    );
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockStreamHandler(events, null);
  });

  CompanionEars ears(String response, {Future<StreamingAsrModel?> Function()? modelOf}) {
    final e = CompanionEars(
      model: modelOf ?? () async => model,
      asr: StreamingAsr(createDecoder: (_) => _FakeDecoder(response)),
    );
    addTearDown(e.dispose);
    return e;
  }

  Uint8List wav({int samples = 8000, int value = 1000}) {
    final pcm = ByteData(samples * 2);
    for (var i = 0; i < samples; i++) {
      pcm.setInt16(i * 2, value, Endian.little);
    }
    final bytes = pcm.buffer.asUint8List();
    final out = BytesBuilder();
    void tag(String s) => out.add(s.codeUnits);
    void u32(int v) => out.add((ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
    void u16(int v) => out.add((ByteData(2)..setUint16(0, v, Endian.little)).buffer.asUint8List());
    tag('RIFF');
    u32(36 + bytes.length);
    tag('WAVE');
    tag('fmt ');
    u32(16);
    u16(1);
    u16(1);
    u32(16000);
    u32(32000);
    u16(2);
    u16(16);
    tag('data');
    u32(bytes.length);
    out.add(bytes);
    return out.toBytes();
  }

  void emit(String kind, Uint8List bytes, {DateTime? at}) {
    sink!.success({
      'kind': kind,
      'wav': bytes,
      'at_ms': (at ?? DateTime.now()).millisecondsSinceEpoch,
      'level': -20.0,
    });
  }

  Future<void> until(bool Function() done) async {
    final end = DateTime.now().add(const Duration(seconds: 8));
    while (!done() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'condition not reached in time');
  }

  test('两路声音转写后按来源进入上下文', () async {
    final e = ears('周末去公园');
    await e.start();
    expect(e.listening, isTrue);
    emit('playback', wav());
    await until(() => e.transcript.contains('手机里在播'));
    emit('mic', wav());
    await until(() => e.transcript.contains('你刚才说'));
    expect(e.transcript, contains('周末去公园'));
    expect(companionHeardTranscript.value, contains('周末去公园'));
  });

  test('幻听词被丢弃，不进上下文', () async {
    final e = ears('谢谢观看');
    await e.start();
    emit('playback', wav());
    await until(() => e.dropped == 1);
    expect(e.transcript, isEmpty);
  });

  test('同一来源的重复句被丢弃', () async {
    final e = ears('限定优惠');
    await e.start();
    emit('playback', wav());
    await until(() => e.transcript.isNotEmpty);
    emit('playback', wav());
    await until(() => e.dropped == 1);
    expect('限定优惠'.allMatches(e.transcript).length, 1);
  });

  test('她说话期间的段一律丢弃，停说后恢复', () async {
    final e = ears('你好');
    await e.start();
    e.setPausedForOwnVoice(true);
    expect(e.status, 'paused');
    emit('mic', wav());
    await until(() => e.dropped == 1);
    expect(e.transcript, isEmpty);
    e.setPausedForOwnVoice(false);
    expect(e.listening, isTrue);
    emit('mic', wav());
    await until(() => e.transcript.contains('你好'));
  });

  test('超出窗口的旧行被裁掉', () async {
    final e = ears('旧闻');
    await e.start();
    emit('playback', wav(), at: DateTime.now().subtract(const Duration(seconds: 60)));
    await until(() => e.transcript.contains('手机里在播'));
    emit('mic', wav());
    await until(() => e.transcript.contains('你刚才说'));
    expect(e.transcript, isNot(contains('手机里在播')));
  });

  test('小模型的连续重复字折成一个', () async {
    final e = ears('限限限定优惠');
    await e.start();
    emit('playback', wav());
    await until(() => e.transcript.isNotEmpty);
    expect(e.transcript, contains('限定优惠'));
    expect(e.transcript, isNot(contains('限限')));
  });

  test('投影未授权报 unavailable，授权后重启恢复', () async {
    final e = ears('你好');
    startReply = {'status': 'idle', 'playbackError': 'projection_required', 'mic': true};
    await e.start();
    expect(e.status, 'unavailable');
    startReply = {'status': 'listening', 'playback': true, 'mic': true};
    await e.stop();
    await e.start();
    expect(e.listening, isTrue);
  });

  test('没有模型时只是听不见，不抛错', () async {
    final e = ears('你好', modelOf: () async => null);
    await e.start();
    expect(e.status, 'unavailable');
    expect(e.transcript, isEmpty);
  });

  test('过短的段不算听见', () async {
    final e = ears('你好');
    await e.start();
    emit('playback', wav(samples: 100));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(e.transcript, isEmpty);
    expect(e.dropped, 0);
  });

  test('stop 后原生停采，不再接收', () async {
    final e = ears('你好');
    await e.start();
    await e.stop();
    expect(e.status, 'idle');
    expect(stops, 1);
    emit('mic', wav());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(e.transcript, isEmpty);
  });

  test('内录开着就不开麦克风：播放档 mic=false，其它档 mic=true', () async {
    final e = ears('你好');
    await e.start(playback: true);
    expect(lastStartArgs?['playback'], true);
    expect(lastStartArgs?['mic'], false);
    await e.setPlaybackEnabled(false);
    expect(lastStartArgs?['playback'], false);
    expect(lastStartArgs?['mic'], true);
    await e.setPlaybackEnabled(true);
    expect(lastStartArgs?['playback'], true);
    expect(lastStartArgs?['mic'], false);
  });

  test('正常叠词不被重复字折叠误伤', () async {
    final e = ears('谢谢');
    await e.start();
    emit('playback', wav());
    await until(() => e.transcript.isNotEmpty);
    expect(e.transcript, contains('谢谢'));
  });

  test('start 把门槛传给原生，setMicThreshold 即时改值并下发', () async {
    final e = ears('你好');
    await e.start(micThreshold: -55);
    expect(lastStartArgs?['micThreshold'], -55);
    expect(e.threshold.value, -55);
    await e.setMicThreshold(-35);
    expect(e.threshold.value, -35);
    expect(micThresholdCalls, [-35]);
  });

  test('没在听时 setMicThreshold 只改值不下发', () async {
    final e = ears('你好');
    await e.setMicThreshold(-35);
    expect(e.threshold.value, -35);
    expect(micThresholdCalls, isEmpty);
  });

  test('门槛持久化：存后读回，未存用标准档 -45', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await CompanionEars.savedMicThreshold(), -45);
    await CompanionEars.saveMicThreshold(-35);
    expect(await CompanionEars.savedMicThreshold(), -35);
  });
}

/// 喂到人声后的第一段静音就给出固定答复并触底（模拟端点），
/// 让耳朵的「补喂静音尾」路径在测试里真的走一遍。
class _FakeDecoder implements StreamingAsrDecoder {
  _FakeDecoder(this.response);

  final String response;
  var _speech = false;
  var _text = '';
  var _endpoint = false;

  @override
  void feed(Float32List samples) {
    final silent = samples.every((s) => s == 0);
    if (silent && _speech) {
      _text = response;
      _endpoint = true;
    } else if (!silent) {
      _speech = true;
    }
  }

  @override
  String get text => _text;

  @override
  bool get isEndpoint => _endpoint;

  @override
  void reset() {
    _speech = false;
    _text = '';
    _endpoint = false;
  }

  @override
  void finish() {}

  @override
  void close() {}
}
