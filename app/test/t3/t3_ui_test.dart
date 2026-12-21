import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/t3_hosts_state.dart';
import 'package:dsh_app/state/t3_workspace_state.dart';
import 'package:dsh_app/ui/t3/t3_environment_page.dart';
import 'package:dsh_app/ui/t3/t3_shell.dart';
import 'package:dsh_app/ui/t3/t3_transcript.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:dsh_app/ui/web/mode_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Hosts extends T3HostsController {
  @override
  T3HostsState build() {
    ready = Future.value();
    return T3HostsState(loaded: true, selectedId: 't3', environments: [
      T3Environment(id: 't3', name: 'My T3', baseUri: Uri.parse('https://t3.example.com'), environmentId: 'environment'),
    ]);
  }
}

class _Workspace extends T3WorkspaceController {
  @override
  T3WorkspaceState build() => const T3WorkspaceState(phase: T3Phase.disconnected);
}

Widget _app(Widget child) => MaterialApp(locale: const Locale('en'), localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales, theme: buildLightTheme(), home: child);

void main() {
  testWidgets('selected T3 replaces native and web DSH homes', (tester) async {
    await tester.pumpWidget(ProviderScope(overrides: [t3HostsProvider.overrideWith(_Hosts.new), t3WorkspaceProvider.overrideWith(_Workspace.new)],
      child: _app(const ModeHome(native: Text('DSH native'), web: _web))));
    await tester.pump();
    expect(find.byType(T3Shell), findsOneWidget);
    expect(find.text('DSH native'), findsNothing);
    expect(find.text('DSH web'), findsNothing);
    expect(find.text('My T3 · T3'), findsOneWidget);
  });

  testWidgets('pairing credential is obscured and cloud limitations are visible', (tester) async {
    await tester.pumpWidget(ProviderScope(overrides: [t3HostsProvider.overrideWith(_Hosts.new)], child: _app(const T3EnvironmentPage())));
    await tester.pump();
    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields.length, 3);
    expect(fields.last.obscureText, isTrue);
    expect(find.textContaining('T3 Connect cloud sign-in'), findsOneWidget);
  });

  testWidgets('approval only exposes server options, and read-only cannot approve', (tester) async {
    var responses = 0;
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 1, 'projection': {
      'thread': {'id': 'original', 'title': 'Original T3 thread'}, 'messages': [],
      'runtimeRequests': [{'id': 'request', 'status': 'pending', 'responseCapability': {'type': 'live'}}],
      'turnItems': [{'id': 'item', 'type': 'approval_request', 'requestId': 'request', 'prompt': 'Run this command?',
        'options': [{'decision': 'decline', 'label': 'Host says no'}]}],
    }});
    await tester.pumpWidget(_app(Scaffold(body: T3Transcript(detail: detail, loadingHistory: false, enabled: false,
      onHistory: () {}, onRespond: (_, _) async { responses++; return true; }))));
    expect(find.text('Host says no'), findsOneWidget);
    expect(find.text('Accept'), findsNothing);
    await tester.tap(find.text('Host says no'));
    expect(responses, 0);
  });

  testWidgets('an authoritative empty visible timeline never resurrects rolled-back messages', (tester) async {
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 1, 'projection': {
      'thread': {'id': 'original', 'title': 'Original T3 thread'},
      'messages': [{'id': 'hidden', 'text': 'Rolled-back content', 'createdAt': '2026-01-01'}],
      'turnItems': [], 'visibleTurnItems': [],
    }});
    await tester.pumpWidget(_app(Scaffold(body: T3Transcript(detail: detail, loadingHistory: false, enabled: false,
      onHistory: () {}, onRespond: (_, _) async => true))));
    expect(find.text('Rolled-back content'), findsNothing);
  });
}

Widget _web(dynamic _) => const Text('DSH web');
