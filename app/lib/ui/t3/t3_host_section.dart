import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/t3_text.dart';
import '../../state/t3_hosts_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import 't3_environment_page.dart';
import 't3_connect_page.dart';

class T3HostSection extends ConsumerWidget {
  const T3HostSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = T3Text(context);
    final hosts = ref.watch(t3HostsProvider);
    return SheetGroup(
      margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
      children: [
        for (final environment in hosts.environments)
          Semantics(selected: hosts.selectedId == environment.id, inMutuallyExclusiveGroup: true,
            child: SettingsTile(icon: AppIcons.computer, tinted: false, title: environment.name,
              subtitle: 'T3 · ${environment.baseUri.origin}',
              trailing: hosts.selectedId == environment.id ? const Icon(AppIcons.selected, size: 20) : null,
              onTap: () async {
                final navigator = Navigator.of(context);
                try {
                  await ref.read(t3HostsProvider.notifier).select(environment.id);
                  if (navigator.mounted) navigator.pop();
                } catch (_) {
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text.failure)));
                }
              })),
        if (hosts.errorCode != null) Padding(padding: const EdgeInsets.all(16), child: Text('${text.failure} · ${hosts.errorCode}')),
        SettingsTile(icon: AppIcons.cloud, tinted: false, title: text.connectCloud,
          subtitle: text.cloudLoginHelp,
          onTap: () {
            final navigator = Navigator.of(context);
            navigator.pop();
            unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const T3ConnectPage())));
          }),
        SettingsTile(icon: AppIcons.add, tinted: false, title: text.add,
          subtitle: text.nativeThreads,
          onTap: () {
            final navigator = Navigator.of(context);
            navigator.pop();
            unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const T3EnvironmentPage())));
          }),
      ],
    );
  }
}
