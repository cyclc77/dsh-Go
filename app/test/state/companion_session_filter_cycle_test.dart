import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'read_list_refresh_test.dart';

/// The session list listens to [companionSessionFilterProvider] to hide her
/// room from the drawer, while [CompanionSessions] reads the session list to
/// create that room. If the filter watches the bindings again, the session
/// list and the bindings form a dependency cycle and the first message in a
/// fresh install fails with a Riverpod CircularDependencyError.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('creating the companion room does not close a provider cycle', () async {
    final host = ListHost('A');
    host.carrier.handlers['session/create'] = (_) => {'sessionId': 'companion-room', 'agentPreset': companionPresetId};
    host.carrier.handlers['session/agent-presets'] = (_) => <Object?>[];
    final container = ProviderContainer(overrides: listOverrides(host));
    addTearDown(() async {
      container.dispose();
      await host.client.close();
    });

    // The drawer builds the session list first; that build subscribes to the
    // companion filter, which is where the cycle used to be entered.
    await container.read(sessionsProvider.future);
    expect(container.read(companionSessionFilterProvider)(HostRef.local, 'none'), isFalse);

    // Then the companion opens her room: CompanionSessions reads the session
    // list to create it.
    final binding = await container.read(companionSessionsProvider.notifier).ensure();
    expect(binding.sessionId, 'companion-room');
    expect(container.read(companionSessionFilterProvider)(HostRef.local, 'companion-room'), isTrue);
  });
}
