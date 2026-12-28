// 设置 › 语音 › 人声门槛: the two switches, the voiceprint row and the two
// model cards (download / status / why it isn't usable).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../speech/speech_settings.dart';
import '../../state/voice_guard_state.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';
import 'voiceprint_enroll_page.dart';

String _guardSize(int bytes) => bytes >= 1000000
    ? '${(bytes / 1000000).toStringAsFixed(1)} MB'
    : '${(bytes / 1000).round()} KB';

class VoiceGuardSettingsSection extends ConsumerWidget {
  const VoiceGuardSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final call = ref.watch(callSettingsProvider);
    final settings = ref.read(callSettingsProvider.notifier);
    final voiceprint = ref.watch(voiceGuardVoiceprintModelProvider);
    final antiSpoof = ref.watch(voiceGuardAntiSpoofModelProvider);
    final envSound = ref.watch(voiceGuardEnvSoundModelProvider);
    final template = ref.watch(voiceprintTemplateProvider);

    return SettingsSection(
      title: l10n.voiceGuardSection,
      footer: Text(l10n.voiceGuardFooter),
      children: [
        SettingsSwitchTile(
          key: const ValueKey('voice-guard-voiceprint-switch'),
          title: l10n.voiceGuardVoiceprintSwitch,
          subtitle: !voiceprint.ready
              ? l10n.voiceGuardVoiceprintNeedModel
              : template == null
              ? l10n.voiceGuardVoiceprintNotEnrolled
              : l10n.voiceGuardVoiceprintSwitchHint,
          value: call.voiceGuard,
          onChanged: voiceprint.ready
              ? (on) => unawaited(settings.edit((saved) => saved.copyWith(voiceGuard: on)))
              : null,
        ),
        SettingsTile(
          key: const ValueKey('voice-guard-voiceprint-row'),
          title: l10n.voiceGuardVoiceprintRow,
          value: Text(template == null ? l10n.voiceGuardVoiceprintNotEnrolled : l10n.voiceGuardVoiceprintEnrolled),
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute<void>(builder: (_) => const VoiceprintEnrollPage())),
        ),
        if (call.voiceGuard && voiceprint.ready)
          SettingsSegmentTile<VoiceprintLevel>(
            key: const ValueKey('voice-guard-voiceprint-level'),
            title: l10n.voiceGuardVoiceprintLevel,
            subtitle: l10n.voiceGuardVoiceprintLevelHint,
            segments: [
              PillSegment(VoiceprintLevel.loose, l10n.voiceGuardVoiceprintLevelLoose),
              PillSegment(VoiceprintLevel.standard, l10n.voiceGuardVoiceprintLevelStandard),
              PillSegment(VoiceprintLevel.strict, l10n.voiceGuardVoiceprintLevelStrict),
            ],
            selected: call.voiceprintLevel,
            onChanged: (level) => unawaited(settings.edit((saved) => saved.copyWith(voiceprintLevel: level))),
          ),
        SettingsSwitchTile(
          key: const ValueKey('voice-guard-antispoof-switch'),
          title: l10n.voiceGuardAntiSpoofSwitch,
          subtitle: antiSpoof.ready ? l10n.voiceGuardAntiSpoofSwitchHint : l10n.voiceGuardAntiSpoofNeedModel,
          value: call.antiSpoof,
          onChanged: antiSpoof.ready
              ? (on) => unawaited(settings.edit((saved) => saved.copyWith(antiSpoof: on)))
              : null,
        ),
        _VoiceGuardModelCard(
          key: const ValueKey('voice-guard-voiceprint-model'),
          name: l10n.voiceGuardVoiceprintModelName,
          purpose: l10n.voiceGuardVoiceprintModelPurpose,
          state: voiceprint,
          onDownload: () => unawaited(ref.read(voiceGuardVoiceprintModelProvider.notifier).download()),
          onCancel: () => unawaited(ref.read(voiceGuardVoiceprintModelProvider.notifier).cancel()),
          onDelete: () => unawaited(ref.read(voiceGuardVoiceprintModelProvider.notifier).delete()),
        ),
        _VoiceGuardModelCard(
          key: const ValueKey('voice-guard-antispoof-model'),
          name: l10n.voiceGuardAntiSpoofModelName,
          purpose: l10n.voiceGuardAntiSpoofModelPurpose,
          state: antiSpoof,
          onDownload: () => unawaited(ref.read(voiceGuardAntiSpoofModelProvider.notifier).download()),
          onCancel: () => unawaited(ref.read(voiceGuardAntiSpoofModelProvider.notifier).cancel()),
          onDelete: () => unawaited(ref.read(voiceGuardAntiSpoofModelProvider.notifier).delete()),
        ),
        _VoiceGuardModelCard(
          key: const ValueKey('voice-guard-env-model'),
          name: l10n.voiceGuardEnvModelName,
          purpose: l10n.voiceGuardEnvModelPurpose,
          state: envSound,
          onDownload: () => unawaited(ref.read(voiceGuardEnvSoundModelProvider.notifier).download()),
          onCancel: () => unawaited(ref.read(voiceGuardEnvSoundModelProvider.notifier).cancel()),
          onDelete: () => unawaited(ref.read(voiceGuardEnvSoundModelProvider.notifier).delete()),
        ),
      ],
    );
  }
}

class _VoiceGuardModelCard extends StatelessWidget {
  const _VoiceGuardModelCard({
    super.key,
    required this.name,
    required this.purpose,
    required this.state,
    required this.onDownload,
    required this.onCancel,
    required this.onDelete,
  });

  final String name;
  final String purpose;
  final VoiceGuardModelState state;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final size = _guardSize(state.totalBytes);
    final (status, statusColor) = switch (state.status) {
      VoiceGuardModelStatus.checking => ('', colors.textTertiary),
      VoiceGuardModelStatus.absent => (l10n.voiceGuardModelAbsent, theme.colorScheme.onSurfaceVariant),
      VoiceGuardModelStatus.downloading => ('${(state.fraction * 100).floor()}%', theme.colorScheme.onSurfaceVariant),
      VoiceGuardModelStatus.verifying => (l10n.voiceGuardModelVerifying, theme.colorScheme.onSurfaceVariant),
      VoiceGuardModelStatus.ready => (l10n.voiceGuardModelReady, colors.success),
      VoiceGuardModelStatus.blocked => (l10n.voiceGuardModelBlocked, colors.danger),
      VoiceGuardModelStatus.failed => (l10n.voiceGuardModelFailed, colors.danger),
    };
    final note = switch (state.status) {
      VoiceGuardModelStatus.absent => l10n.voiceGuardModelAbsentNote(size),
      VoiceGuardModelStatus.downloading => '${_guardSize(state.doneBytes)} / $size',
      VoiceGuardModelStatus.ready => l10n.voiceGuardModelReadyNote(size),
      VoiceGuardModelStatus.failed => l10n.voiceGuardModelFailedNote('${state.error ?? ''}'),
      VoiceGuardModelStatus.blocked => l10n.voiceGuardModelBlockedNote,
      _ => null,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 14, SettingsMetrics.inset, SettingsMetrics.inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(name, style: settingsTitleStyle(context)),
              const SizedBox(width: 12),
              Flexible(
                child: Text(status, textAlign: TextAlign.end, style: theme.textTheme.bodyMedium?.copyWith(color: statusColor)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(purpose, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
          if (note != null) ...[
            const SizedBox(height: 4),
            Text(note, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
          ],
          if (state.busy) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(value: state.status == VoiceGuardModelStatus.downloading ? state.fraction : null, minHeight: 4),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            children: [
              if (state.status == VoiceGuardModelStatus.absent ||
                  state.status == VoiceGuardModelStatus.failed)
                FilledButton(onPressed: onDownload, child: Text(l10n.voiceGuardModelDownload)),
              if (state.busy) OutlinedButton(onPressed: onCancel, child: Text(l10n.voiceGuardModelCancel)),
              if (state.status == VoiceGuardModelStatus.ready) ...[
                OutlinedButton(onPressed: onDownload, child: Text(l10n.voiceGuardModelRedownload)),
                OutlinedButton(onPressed: onDelete, child: Text(l10n.voiceGuardModelDelete)),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
