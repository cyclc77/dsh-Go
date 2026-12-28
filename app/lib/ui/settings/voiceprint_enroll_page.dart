// 设置 › 语音 › 人声门槛 › 我的声纹: enroll the voiceprint template.
//
// 3–5 utterances of 3–5 seconds each, recorded through the existing
// `dsh/voice` recorder (16 kHz mono PCM16 WAV), embedded by the voiceprint
// model and averaged into one template kept on this phone only.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../speech/call/voice_guard.dart';
import '../../speech/call/voice_guard_engine.dart';
import '../../state/voice_guard_state.dart';
import '../../state/voice_state.dart';
import '../../voice/voice_bridge.dart';
import '../common/app_dialog.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

/// The most sentences one enrollment takes.
const voiceprintEnrollMaxSamples = 5;

/// The fewest sentences a template needs.
const voiceprintEnrollMinSamples = 3;

/// The shortest accepted utterance; shorter ones are not what the gate sees.
const voiceprintEnrollMinSeconds = 3.0;

/// Recording cap for one sentence.
const voiceprintEnrollMaxSeconds = 5;

/// Turns one recorded WAV into a voiceprint embedding. The real one runs the
/// voiceprint model; tests swap in a deterministic function.
typedef VoiceprintEmbedder = Float32List? Function(String modelPath, Uint8List wav);

final voiceprintEmbedderProvider = Provider<VoiceprintEmbedder>((ref) => voiceGuardVoiceprintEmbedding);

/// How long one sentence was, from the canonical WAV, or null when unreadable.
double? voiceprintWavSeconds(Uint8List wav) {
  final samples = voiceGuardSamples(wav);
  if (samples == null) return null;
  return samples.length / 16000.0;
}

class VoiceprintEnrollPage extends ConsumerStatefulWidget {
  const VoiceprintEnrollPage({super.key});

  @override
  ConsumerState<VoiceprintEnrollPage> createState() => _VoiceprintEnrollPageState();
}

class _VoiceprintEnrollPageState extends ConsumerState<VoiceprintEnrollPage> {
  final _samples = <Float32List>[];
  StreamSubscription<VoiceEvent>? _events;
  bool _recording = false;
  bool _finishing = false;
  bool _saving = false;
  String? _notice;

  @override
  void dispose() {
    unawaited(_events?.cancel());
    if (_recording) unawaited(ref.read(voiceBridgeProvider).cancel());
    super.dispose();
  }

  String? get _modelPath => ref.read(voiceGuardVoiceprintModelProvider).path;

  Future<void> _listenForLimit() async {
    await _events?.cancel();
    _events = ref.read(voiceBridgeProvider).events.listen((event) {
      if (event is VoiceLimit && _recording && mounted) {
        unawaited(_finish(automatic: true));
      } else if (event is VoiceError && _recording && mounted) {
        setState(() {
          _recording = false;
          _notice = context.l10n.voiceprintEnrollFailed;
        });
      }
    });
  }

  Future<void> _start() async {
    if (_recording || _finishing) return;
    final l10n = context.l10n;
    final bridge = ref.read(voiceBridgeProvider);
    if (_modelPath == null) {
      setState(() => _notice = l10n.voiceprintEnrollNeedModel);
      return;
    }
    final permission = await bridge.requestPermission();
    if (!mounted) return;
    if (permission != VoicePermission.granted) {
      setState(() => _notice = l10n.voiceprintEnrollNeedPermission);
      return;
    }
    await _listenForLimit();
    try {
      await bridge.startRecorder(maxSeconds: voiceprintEnrollMaxSeconds, communication: true);
    } on Object {
      if (mounted) setState(() => _notice = l10n.voiceprintEnrollFailed);
      return;
    }
    if (!mounted) return;
    setState(() {
      _recording = true;
      _notice = null;
    });
  }

  Future<void> _finish({bool automatic = false}) async {
    if (!_recording || _finishing) return;
    _finishing = true;
    final l10n = context.l10n;
    final bridge = ref.read(voiceBridgeProvider);
    try {
      final wav = await bridge.stop();
      final subscription = _events;
      _events = null;
      unawaited(subscription?.cancel());
      final path = _modelPath;
      if (wav == null || wav.isEmpty || path == null) {
        if (mounted) setState(() => _notice = l10n.voiceprintEnrollFailed);
        return;
      }
      if (!automatic && (voiceprintWavSeconds(wav) ?? 0) < voiceprintEnrollMinSeconds) {
        if (mounted) setState(() => _notice = l10n.voiceprintEnrollTooShort);
        return;
      }
      final embedding = ref.read(voiceprintEmbedderProvider)(path, wav);
      if (embedding == null) {
        if (mounted) setState(() => _notice = l10n.voiceprintEnrollFailed);
        return;
      }
      _samples.add(embedding);
      if (mounted) setState(() => _notice = null);
    } on Object {
      if (mounted) setState(() => _notice = l10n.voiceprintEnrollFailed);
    } finally {
      _finishing = false;
      if (mounted) setState(() => _recording = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final l10n = context.l10n;
    if (_samples.length < voiceprintEnrollMinSamples) {
      setState(() => _notice = l10n.voiceprintEnrollMinSamples);
      return;
    }
    final template = voiceGuardAverageEmbeddings(_samples);
    if (template == null) {
      setState(() => _notice = l10n.voiceprintEnrollFailed);
      return;
    }
    setState(() => _saving = true);
    try {
      await ref.read(voiceprintTemplateProvider.notifier).save(template);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l10n.voiceprintEnrollSaved)));
      Navigator.of(context).pop();
    } on Object {
      if (mounted) setState(() => _notice = l10n.voiceprintEnrollFailed);
    } finally {
      _saving = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _clear() async {
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.voiceprintEnrollClear),
        content: Text(l10n.voiceGuardVoiceprintNotEnrolled),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l10n.commonDelete)),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(voiceprintTemplateProvider.notifier).clear();
    if (!mounted) return;
    setState(() {
      _samples.clear();
      _notice = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final template = ref.watch(voiceprintTemplateProvider);
    final path = ref.watch(voiceGuardVoiceprintModelProvider).path;
    final enrolled = template != null;
    final count = _samples.length;
    final canMic = path != null && !_finishing && (_recording || count < voiceprintEnrollMaxSamples);
    final canSave = count >= voiceprintEnrollMinSamples && count <= voiceprintEnrollMaxSamples && !_saving;

    return AppPage.list(
      key: const ValueKey('voiceprint-enroll-page'),
      title: l10n.voiceprintEnrollTitle,
      children: [
        SettingsSection(
          children: [
            SettingsTile(
              key: const ValueKey('voiceprint-enroll-status-row'),
              title: l10n.voiceGuardVoiceprintRow,
              value: Text(enrolled ? l10n.voiceGuardVoiceprintEnrolled : l10n.voiceGuardVoiceprintNotEnrolled),
            ),
            if (path == null)
              SettingsTile(title: l10n.voiceprintEnrollNeedModel),
          ],
        ),
        if (path != null)
          SettingsSection(
            title: l10n.voiceprintEnrollTitle,
            footer: Text(l10n.voiceprintEnrollHint),
            children: [
              Padding(
                padding: const EdgeInsets.all(SettingsMetrics.inset),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          l10n.voiceprintEnrollRecorded(count),
                          key: const ValueKey('voiceprint-enroll-count'),
                          style: settingsTitleStyle(context)?.copyWith(color: theme.colorScheme.onSurface),
                        ),
                        if (_recording)
                          Text(
                            l10n.voiceprintEnrollRecording(count + 1),
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      l10n.voiceprintEnrollGuide,
                      style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      key: const ValueKey('voiceprint-enroll-mic'),
                      onPressed: !canMic
                          ? null
                          : () {
                              if (_recording) {
                                unawaited(_finish());
                              } else {
                                unawaited(_start());
                              }
                            },
                      child: Text(
                        _recording
                            ? l10n.voiceprintEnrollStop
                            : l10n.voiceprintEnrollSpeak(count + 1),
                      ),
                    ),
                    if (_notice case final notice?) ...[
                      const SizedBox(height: 10),
                      Text(notice, key: const ValueKey('voiceprint-enroll-notice'), style: TextStyle(color: colors.danger)),
                    ],
                    const SizedBox(height: 16),
                    FilledButton.tonal(
                      key: const ValueKey('voiceprint-enroll-save'),
                      onPressed: canSave ? () => unawaited(_save()) : null,
                      child: Text(l10n.voiceprintEnrollSave),
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (enrolled)
          SettingsSection(
            children: [
              SettingsTile(
                key: const ValueKey('voiceprint-enroll-clear'),
                title: l10n.voiceprintEnrollClear,
                danger: true,
                onTap: () => unawaited(_clear()),
              ),
            ],
          ),
      ],
    );
  }
}
