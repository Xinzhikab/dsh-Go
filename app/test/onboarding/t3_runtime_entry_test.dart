// T3 must remain reachable without unpacking the local runtime, including a
// failed install and a resumed setup whose bundled manifest is missing.
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/onboarding_state.dart';
import 'package:dsh_app/state/t3_hosts_state.dart';
import 'package:dsh_app/ui/onboarding/runtime_setup_page.dart';
import 'package:dsh_app/ui/onboarding/slim_step.dart';
import 'package:dsh_app/ui/t3/t3_environment_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'parallel_setup_support.dart';

final _environment = T3Environment(
  id: 'saved-t3',
  name: 'Saved T3',
  baseUri: Uri.parse('https://t3.example.com'),
  environmentId: 'environment',
);

class _Hosts extends T3HostsController {
  @override
  T3HostsState build() {
    ready = Future.value();
    return T3HostsState(loaded: true, environments: [_environment]);
  }
}

Finder get _t3 => find.widgetWithText(TextButton, '连接 T3 环境');

void main() {
  setUp(useSavedHost);

  for (final scenario in [
    (name: 'runtime error', status: failedStatus, step: null),
    (
      name: 'manifest error',
      status: const RuntimeStatus(phase: RuntimePhase.error, error: 'manifest: missing'),
      step: null,
    ),
    (
      name: 'not installed without manifest',
      status: const RuntimeStatus(phase: RuntimePhase.notInstalled),
      step: null,
    ),
    (
      name: 'upgrade without manifest',
      status: const RuntimeStatus(phase: RuntimePhase.notInstalled, installedVersion: 'old-runtime'),
      step: null,
    ),
    (
      name: 'finishing after runtime error',
      status: failedStatus,
      step: SetupStep.finishing,
    ),
    (
      name: 'finishing without manifest',
      status: const RuntimeStatus(phase: RuntimePhase.notInstalled),
      step: SetupStep.finishing,
    ),
  ]) {
    testWidgets('${scenario.name}: T3 opens and completes setup without installing or starting DSH', (tester) async {
      final rig = await pumpGate(
        tester,
        runtime: LocalRuntimeState(loaded: true, status: scenario.status),
        prefs: OnboardingPrefs(
          loaded: true,
          welcomeSeen: true,
          officialChannelsSeen: true,
          setupStep: scenario.step,
        ),
        overrides: [t3HostsProvider.overrideWith(_Hosts.new)],
      );
      expect(find.byType(RuntimeSetupPage), findsOneWidget);
      expect(rig.runtime.calls, isEmpty);
      expect(_t3, findsOneWidget);
      await tester.ensureVisible(_t3);
      await tester.tap(_t3);
      await frames(tester);
      expect(find.byType(T3EnvironmentPage), findsOneWidget);
      expect(rig.runtime.calls, isEmpty);

      // Pairing has its own tests; emulate its successful selection and pop.
      await rig.container.read(t3HostsProvider.notifier).select(_environment.id);
      Navigator.of(tester.element(find.byType(T3EnvironmentPage))).pop();
      await frames(tester);
      expect(find.text('home'), findsOneWidget);
      expect(rig.prefs.localDeclined, isTrue);
      expect(rig.prefs.setupStep, isNull);
      expect(rig.runtime.calls, isEmpty);
      expect(rig.engineStarts, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('cancelling T3 returns to runtime failure with retry intact', (tester) async {
    final rig = await pumpGate(
      tester,
      runtime: const LocalRuntimeState(loaded: true, status: failedStatus),
      overrides: [t3HostsProvider.overrideWith(_Hosts.new)],
    );
    await tester.ensureVisible(_t3);
    await tester.tap(_t3);
    await frames(tester);
    await tester.binding.handlePopRoute();
    await frames(tester);
    expect(find.byType(RuntimeSetupPage), findsOneWidget);
    expect(rig.prefs.localDeclined, isFalse);
    expect(rig.runtime.calls, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '重试'));
    await frames(tester);
    expect(rig.runtime.calls, ['install']);
  });

  testWidgets('bundled local choice still installs once and keeps the complete setup flow', (tester) async {
    final rig = await pumpGate(tester, overrides: [t3HostsProvider.overrideWith(_Hosts.new)]);
    expect(_t3, findsOneWidget);
    expect(rig.runtime.calls, isEmpty);
    await chooseThisPhone(tester, atSlim: true);
    expect(find.byType(SlimStepPage), findsOneWidget);
    expect(rig.prefs.setupStep, SetupStep.slim);
    expect(rig.prefs.localDeclined, isFalse);
    expect(rig.runtime.calls, ['install']);
    expect(rig.container.read(t3HostsProvider).selected, isNull);
  });

  testWidgets('finishing with a bundled manifest still resumes the local install once', (tester) async {
    final rig = await pumpGate(
      tester,
      prefs: const OnboardingPrefs(
        loaded: true,
        welcomeSeen: true,
        officialChannelsSeen: true,
        setupStep: SetupStep.finishing,
      ),
      overrides: [t3HostsProvider.overrideWith(_Hosts.new)],
    );
    expect(find.byType(RuntimeSetupPage), findsOneWidget);
    expect(rig.runtime.calls, ['install']);
    rig.runtime.finish();
    await frames(tester, 20);
    expect(rig.runtime.calls, ['install', 'start']);
    expect(rig.prefs.setupStep, isNull);
  });
}
