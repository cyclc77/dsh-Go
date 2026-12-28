// 环境声标签筛选: voiceGuardPickAmbient 的纯函数测试。
// 不需要模型或真机——只验筛选规则本身。

import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_app/speech/call/voice_guard_engine.dart';

void main() {
  // 模拟 YAMNet class map 的一小段子集（index → name）。
  const names = [
    'Speech', // 0
    'Music', // 1
    'Conversation', // 2
    'Dog', // 3
    'Silence', // 4
    'Sound effect', // 5
    'Male speech, man speaking', // 6
    'Vehicle', // 7
    'Narration, monologue', // 8
    'Babbling', // 9
  ];

  group('voiceGuardPickAmbient', () {
    test('人声主导时返回空——对方在说话不报环境声', () {
      final tags = [
        const VoiceGuardEnvTag(0, 0.85), // Speech
        const VoiceGuardEnvTag(1, 0.45), // Music
        const VoiceGuardEnvTag(7, 0.35), // Vehicle
      ];
      expect(voiceGuardPickAmbient(tags, names), isEmpty);
    });

    test('人声 top-1 但分数低于 0.5 时仍报环境声', () {
      final tags = [
        const VoiceGuardEnvTag(0, 0.45), // Speech 但不够强
        const VoiceGuardEnvTag(1, 0.60), // Music
        const VoiceGuardEnvTag(3, 0.50), // Dog
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Music', 'Dog']);
    });

    test('非人声主导时挑出前 2 个非人声标签', () {
      final tags = [
        const VoiceGuardEnvTag(1, 0.70), // Music
        const VoiceGuardEnvTag(3, 0.55), // Dog
        const VoiceGuardEnvTag(7, 0.45), // Vehicle
        const VoiceGuardEnvTag(0, 0.30), // Speech 低分
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Music', 'Dog']);
    });

    test('过滤泛类 Silence 和 Sound effect', () {
      final tags = [
        const VoiceGuardEnvTag(4, 0.80), // Silence
        const VoiceGuardEnvTag(5, 0.60), // Sound effect
        const VoiceGuardEnvTag(3, 0.50), // Dog
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Dog']);
    });

    test('过滤所有人声相关类', () {
      // top-1 非人声（Music），但后续标签全是人声变体——应只留 Music。
      final tags = [
        const VoiceGuardEnvTag(1, 0.70), // Music
        const VoiceGuardEnvTag(6, 0.60), // Male speech
        const VoiceGuardEnvTag(8, 0.55), // Narration
        const VoiceGuardEnvTag(9, 0.50), // Babbling
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Music']);
    });

    test('低于阈值 0.4 的标签被丢弃', () {
      final tags = [
        const VoiceGuardEnvTag(1, 0.35), // Music 低于阈值
        const VoiceGuardEnvTag(3, 0.30), // Dog 低于阈值
      ];
      expect(voiceGuardPickAmbient(tags, names), isEmpty);
    });

    test('去重：同名标签只出现一次', () {
      final tags = [
        const VoiceGuardEnvTag(1, 0.70), // Music
        const VoiceGuardEnvTag(1, 0.65), // Music 重复
        const VoiceGuardEnvTag(3, 0.50), // Dog
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Music', 'Dog']);
    });

    test('空输入返回空', () {
      expect(voiceGuardPickAmbient([], names), isEmpty);
      expect(voiceGuardPickAmbient([const VoiceGuardEnvTag(1, 0.8)], []), isEmpty);
    });

    test('自定义阈值和上限', () {
      final tags = [
        const VoiceGuardEnvTag(1, 0.70), // Music
        const VoiceGuardEnvTag(3, 0.55), // Dog
        const VoiceGuardEnvTag(7, 0.45), // Vehicle
      ];
      final picked = voiceGuardPickAmbient(tags, names, threshold: 0.5, limit: 1);
      expect(picked, ['Music']);
    });

    test('index 越界安全跳过', () {
      final tags = [
        const VoiceGuardEnvTag(99, 0.80), // 越界
        const VoiceGuardEnvTag(1, 0.60), // Music
      ];
      final picked = voiceGuardPickAmbient(tags, names);
      expect(picked, ['Music']);
    });
  });
}