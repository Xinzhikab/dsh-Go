import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:t3_client/t3_client.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/t3_text.dart';
import '../../state/t3_connect_state.dart';
import '../shell/page_frame.dart';
import 't3_environment_page.dart';

class T3ConnectPage extends ConsumerStatefulWidget {
  const T3ConnectPage({super.key, this.fromEnvironmentPage = false});

  final bool fromEnvironmentPage;

  @override
  ConsumerState<T3ConnectPage> createState() => _T3ConnectPageState();
}

class _T3ConnectPageState extends ConsumerState<T3ConnectPage> {
  @override
  void initState() {
    super.initState();
    unawaited(ref.read(t3ConnectProvider.notifier).ready);
  }

  Future<void> _open(String value) async {
    final uri = Uri.tryParse(value);
    if (uri == null || !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(T3Text(context).failure)));
    }
  }

  Future<void> _connect(CloudEnvironment environment) async {
    final connected = await ref.read(t3ConnectProvider.notifier).connect(environment);
    if (!mounted || !connected) return;
    Navigator.of(context).pop();
    // The cloud page can be opened from the manual environment form during
    // onboarding. Once the cloud environment is selected, remove that draft
    // form too so RootGate observes the selected environment immediately.
    if (mounted && widget.fromEnvironmentPage && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = T3Text(context);
    final state = ref.watch(t3ConnectProvider);
    final controller = ref.read(t3ConnectProvider.notifier);
    return AppPage.list(title: text.connectCloud, children: [
      Padding(padding: const EdgeInsets.fromLTRB(24, 8, 24, 20), child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (state.phase == T3ConnectPhase.loading) const LinearProgressIndicator(),
          if (state.phase == T3ConnectPhase.signedOut) ...[
            Text(text.cloudLoginHelp),
            const SizedBox(height: 16),
            FilledButton.icon(onPressed: controller.signIn, icon: const Icon(Icons.login), label: Text(text.cloudLogin)),
            if (state.errorCode != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(
              '${text.failure} · ${state.errorCode}', style: TextStyle(color: Theme.of(context).colorScheme.error))),
          ],
          if (state.phase == T3ConnectPhase.authorizing) ...[
            Text(text.cloudSigningIn),
            if (state.authorization case final authorization?) ...[
              const SizedBox(height: 16),
              SelectableText('${text.cloudUserCode}: ${authorization.userCode}', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(authorization.verificationUri),
              const SizedBox(height: 12),
              FilledButton.icon(onPressed: () => _open(authorization.verificationUriComplete ?? authorization.verificationUri),
                icon: const Icon(Icons.open_in_browser), label: Text(text.cloudOpenBrowser)),
            ],
            const SizedBox(height: 12),
            OutlinedButton(onPressed: controller.cancelAuthorization, child: Text(text.cloudCancel)),
          ],
          if (state.phase == T3ConnectPhase.signedIn) ...[
            Row(children: [
              Expanded(child: Text(state.token?.displayName ?? text.cloudSignedIn, style: Theme.of(context).textTheme.titleMedium)),
              TextButton(onPressed: () => controller.signOut(), child: Text(text.cloudSignOut)),
            ]),
            const SizedBox(height: 8),
            if (state.refreshing) const LinearProgressIndicator(),
            if (state.environments.isEmpty && !state.refreshing) Text(text.cloudEnvironments),
            for (final environment in state.environments)
              Card(child: ListTile(
                title: Text(environment.label),
                subtitle: Text(text.cloudStatus(state.statuses[environment.environmentId] ?? 'unknown')),
                trailing: FilledButton(onPressed: state.connectingId == null ? () => _connect(environment) : null,
                  child: Text(text.cloudConnect)),
              )),
            if (state.errorCode != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(
              '${text.failure} · ${state.errorCode}', style: TextStyle(color: Theme.of(context).colorScheme.error))),
            const SizedBox(height: 8),
            OutlinedButton.icon(onPressed: controller.refreshEnvironments, icon: const Icon(Icons.refresh), label: Text(text.reconnect)),
          ],
        ],
      )),
    ]);
  }
}
