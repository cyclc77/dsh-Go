// 我的声纹: the enrollment flow (3–5 utterances → averaged template → save /
// clear) and the averaging helper behind it.

import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/speech/call/voice_guard.dart';
import 'package:dsh_app/speech/call/voice_guard_models.dart';
import 'package:dsh_app/state/voice_guard_state.dart';
import 'package:dsh_app/state/voice_state.dart' show voiceBridgeProvider;
import 'package:dsh_app/ui/settings/voice_guard_settings.dart';
import 'package:dsh_app/ui/settings/voiceprint_enroll_page.dart';
import 'package:dsh_app/voice/voice_bridge.dart' show VoicePermission;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart';
import '../chat/support/harness.dart';

class _FixedVoiceGuardModel extends VoiceGuardModelController {
  _FixedVoiceGuardModel(this.fixed) : super(voiceGuardVoiceprintModel);

  final VoiceGuardModelState fixed;

  @override
  VoiceGuardModelState build() => fixed;
  @override
  Future<void> refresh() async {}
}

class _FixedAntiSpoofModel extends VoiceGuardModelController {
  _FixedAntiSpoofModel(this.fixed) : super(voiceGuardAntiSpoofModel);

  final VoiceGuardModelState fixed;

  @override
  VoiceGuardModelState build() => fixed;
  @override
  Future<void> refresh() async {}
}

class _FixedEnvModel extends VoiceGuardModelController {
  _FixedEnvModel(this.fixed) : super(voiceGuardEnvSoundModel);

  final VoiceGuardModelState fixed;

  @override
  VoiceGuardModelState build() => fixed;
  @override
  Future<void> refresh() async {}
}

const _ready = VoiceGuardModelState(status: VoiceGuardModelStatus.ready, path: '/fake/voiceprint.onnx');
const _absent = VoiceGuardModelState(status: VoiceGuardModelStatus.absent);

List<Override> _guardOverrides({
  VoiceGuardModelState voiceprint = _ready,
  VoiceprintEmbedder? embedder,
}) => [
  voiceGuardVoiceprintModelProvider.overrideWith(() => _FixedVoiceGuardModel(voiceprint)),
  voiceGuardAntiSpoofModelProvider.overrideWith(() => _FixedAntiSpoofModel(_absent)),
  voiceGuardEnvSoundModelProvider.overrideWith(() => _FixedEnvModel(_absent)),
  voiceprintEmbedderProvider.overrideWithValue(
    embedder ??
        (path, wav) => Float32List.fromList([1, 2, 3, 4]),
  ),
];

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  group('voiceGuardAverageEmbeddings', () {
    test('averages element-wise', () {
      final mean = voiceGuardAverageEmbeddings([
        Float32List.fromList([1, 2, 3]),
        Float32List.fromList([3, 4, 5]),
      ]);
      expect(mean, isNotNull);
      expect(mean!.length, 3);
      expect(mean[0], 2);
      expect(mean[1], 3);
      expect(mean[2], 4);
    });

    test('one sample returns a copy of it', () {
      final mean = voiceGuardAverageEmbeddings([
        Float32List.fromList([0.5, -1]),
      ]);
      expect(mean!.toList(), [0.5, -1]);
    });

    test('empty and mismatched lengths yield null', () {
      expect(voiceGuardAverageEmbeddings(const []), isNull);
      expect(
        voiceGuardAverageEmbeddings([
          Float32List.fromList([1, 2]),
          Float32List.fromList([1, 2, 3]),
        ]),
        isNull,
      );
      expect(voiceGuardAverageEmbeddings([Float32List(0)]), isNull);
    });
  });

  testWidgets('file row opens the enrollment page (need model when absent)', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: SingleChildScrollView(child: VoiceGuardSettingsSection())),
        overrides: _guardOverrides(voiceprint: _absent),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('voice-guard-voiceprint-row'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('voiceprint-enroll-page')), findsOneWidget);
    expect(find.text('先下载「声纹模型」再来录入'), findsOneWidget);
    expect(find.byKey(const ValueKey('voiceprint-enroll-mic')), findsNothing);
  });

  testWidgets('recording 3 sentences saves the averaged template and shows 已录入', (tester) async {
    usePhoneView(tester);
    final bridge = FakeVoiceBridge()..recording = silentWav(3.5);
    final seen = <String>[];
    final embeddings = <Float32List>[
      Float32List.fromList([1, 2, 3, 4]),
      Float32List.fromList([3, 4, 5, 6]),
      Float32List.fromList([5, 6, 7, 8]),
    ];
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: SingleChildScrollView(child: VoiceGuardSettingsSection())),
        overrides: [
          ..._guardOverrides(
            embedder: (path, wav) {
              seen.add(path);
              return embeddings[seen.length - 1];
            },
          ),
          voiceBridgeProvider.overrideWithValue(bridge),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('voice-guard-voiceprint-row'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();

    final mic = find.byKey(const ValueKey('voiceprint-enroll-mic'));
    final save = find.byKey(const ValueKey('voiceprint-enroll-save'));
    expect(tester.widget<ButtonStyleButton>(save).onPressed, isNull);

    for (var i = 1; i <= 3; i++) {
      await tester.ensureVisible(mic);
      await tester.tap(mic);
      await tester.pumpAndSettle();
      expect(find.text('正在录第 $i 句…'), findsOneWidget);
      // The same button stops the sentence.
      await tester.tap(mic);
      await tester.pumpAndSettle();
      expect(find.text('已录 $i 句'), findsOneWidget);
    }
    expect(bridge.calls.where((c) => c == 'recorder:5').length, 3);
    expect(bridge.calls.where((c) => c == 'stop').length, 3);
    expect(seen, ['/fake/voiceprint.onnx', '/fake/voiceprint.onnx', '/fake/voiceprint.onnx']);

    expect(tester.widget<ButtonStyleButton>(save).onPressed, isNotNull);
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    // Back on the settings section: the row now reads 已录入 and the template
    // is the element-wise mean (3, 4, 5, 6), persisted on this phone.
    expect(find.text('已录入'), findsOneWidget);
    final container = ProviderScope.containerOf(tester.element(row));
    expect(container.read(voiceprintTemplateProvider)!.toList(), [3, 4, 5, 6]);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('speech_voice_guard_template_v1'), isNotNull);
  });

  testWidgets('a sentence shorter than 3 s is rejected', (tester) async {
    usePhoneView(tester);
    final bridge = FakeVoiceBridge()..recording = silentWav(1.0);
    await tester.pumpWidget(
      testApp(
        const VoiceprintEnrollPage(),
        overrides: [..._guardOverrides(), voiceBridgeProvider.overrideWithValue(bridge)],
      ),
    );
    await tester.pumpAndSettle();

    final mic = find.byKey(const ValueKey('voiceprint-enroll-mic'));
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(mic);
    await tester.pumpAndSettle();

    expect(find.text('说得太短了，每句至少 3 秒'), findsOneWidget);
    expect(find.text('已录 0 句'), findsOneWidget);
  });

  testWidgets('an enrolled voiceprint can be cleared from the enrollment page', (tester) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({
      'speech_voice_guard_template_v1': base64Encode(Uint8List.fromList([0, 0, 128, 63])),
    });
    await tester.pumpWidget(
      testApp(
        const VoiceprintEnrollPage(),
        overrides: [
          ..._guardOverrides(),
          voiceBridgeProvider.overrideWithValue(FakeVoiceBridge()),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已录入'), findsOneWidget);

    final clear = find.byKey(const ValueKey('voiceprint-enroll-clear'));
    await tester.scrollUntilVisible(clear, 200);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('已录入'), findsNothing);
    expect(find.text('还没录入声纹'), findsOneWidget);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceprintEnrollPage)));
    expect(container.read(voiceprintTemplateProvider), isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('speech_voice_guard_template_v1'), isNull);
  });

  testWidgets('permission denied asks for the microphone instead of recording', (tester) async {
    usePhoneView(tester);
    final bridge = FakeVoiceBridge(permission: VoicePermission.denied);
    await tester.pumpWidget(
      testApp(
        const VoiceprintEnrollPage(),
        overrides: [..._guardOverrides(), voiceBridgeProvider.overrideWithValue(bridge)],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('voiceprint-enroll-mic')));
    await tester.pumpAndSettle();
    expect(find.text('需要麦克风权限才能录入'), findsOneWidget);
    expect(bridge.calls.where((c) => c.startsWith('recorder')), isEmpty);
  });
}
