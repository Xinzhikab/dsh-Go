import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/t3_text.dart';
import '../../state/t3_hosts_state.dart';
import '../../state/t3_workspace_state.dart';
import '../remote/host_switcher.dart';
import '../remote/remote_screen.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 't3_transcript.dart';

/// An alternative home, not a route over a DSH/agent conversation.
class T3Shell extends ConsumerStatefulWidget {
  const T3Shell({super.key});

  @override
  ConsumerState<T3Shell> createState() => _T3ShellState();
}

class _T3ShellState extends ConsumerState<T3Shell> {
  final _scaffold = GlobalKey<ScaffoldState>();
  final _draft = TextEditingController();
  String? _draftThread;
  final _drafts = <String, String>{};

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  void _switchHost() => unawaited(showHostSheet(context, onManage: () {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen()));
  }));

  Future<void> _send() async {
    final text = _draft.text.trim();
    if (text.isEmpty) return;
    final id = ref.read(t3WorkspaceProvider).threadId;
    final original = _draft.text;
    final ok = await ref.read(t3WorkspaceProvider.notifier).send(text);
    if (mounted && ok && ref.read(t3WorkspaceProvider).threadId == id && _draft.text == original) _draft.clear();
  }

  Future<void> _settings() async {
    final environment = ref.read(t3HostsProvider).selected;
    if (environment == null) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _T3ConnectionPage(environment: environment)));
  }

  @override
  Widget build(BuildContext context) {
    final text = T3Text(context);
    final environment = ref.watch(t3HostsProvider.select((state) => state.selected));
    final state = ref.watch(t3WorkspaceProvider);
    final controller = ref.read(t3WorkspaceProvider.notifier);
    if (_draftThread != state.threadId) {
      if (_draftThread != null) _drafts[_draftThread!] = _draft.text;
      _draftThread = state.threadId;
      _draft.text = _drafts[state.threadId] ?? '';
    }
    final enabled = state.phase == T3Phase.live && state.canOperate && !state.writing && !state.writeOutcomeUnknown && state.detail != null;
    return AppBackdrop(child: Scaffold(
      key: _scaffold,
      backgroundColor: Colors.transparent,
      drawer: Drawer(child: SafeArea(child: Column(children: [
        ListTile(title: Text(environment?.name ?? text.environments), subtitle: const Text('T3'),
          trailing: IconButton(tooltip: text.environments, icon: const Icon(AppIcons.swap), onPressed: _switchHost)),
        Expanded(child: _T3Directory(onSelect: (id) {
          Navigator.of(context).pop();
          unawaited(controller.selectThread(id));
        })),
      ]))),
      body: SafeArea(child: Column(children: [
        Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), child: Row(children: [
          IconButton(tooltip: text.projects, icon: const Icon(AppIcons.menu), onPressed: () => _scaffold.currentState?.openDrawer()),
          Expanded(child: TextButton(onPressed: _switchHost, child: Text('${environment?.name ?? 'T3'} · T3', maxLines: 1, overflow: TextOverflow.ellipsis))),
          IconButton(tooltip: text.settings, onPressed: _settings, icon: const Icon(AppIcons.configure)),
        ])),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Row(children: [
          Expanded(child: Text(text.phase(state.phase.name), style: Theme.of(context).textTheme.labelMedium)),
          if (state.phase != T3Phase.connecting)
            TextButton(onPressed: () => unawaited(controller.reconnect()), child: Text(text.reconnect)),
        ])),
        if (state.errorCode != null) Padding(padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
          child: Text('${text.failure} · ${state.errorCode}', style: TextStyle(color: Theme.of(context).colorScheme.error))),
        if (state.writeOutcomeUnknown) Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Column(children: [
          Text(text.unknown),
          TextButton(onPressed: state.phase == T3Phase.live ? controller.acknowledgeUnknown : null, child: Text(text.checked)),
        ])),
        if (state.loadingThread || state.phase == T3Phase.connecting) const LinearProgressIndicator(),
        Expanded(child: state.detail == null
          ? Center(child: Text(text.chooseThread, textAlign: TextAlign.center))
          : T3Transcript(detail: state.detail!, loadingHistory: state.loadingHistory, enabled: enabled,
              onHistory: () => unawaited(controller.loadHistory()),
              onRespond: (id, decision) => controller.respond(id, decision: decision))),
        if (!state.canOperate && state.phase == T3Phase.live) Padding(padding: const EdgeInsets.all(12), child: Text(text.readOnly)),
        if (state.threadId != null) Padding(padding: const EdgeInsets.fromLTRB(16, 8, 12, 12), child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(child: TextField(controller: _draft, minLines: 1, maxLines: 5, decoration: InputDecoration(hintText: text.composer))),
          const SizedBox(width: 8),
          if (state.detail?.activeRunId != null) IconButton(tooltip: text.stop, onPressed: enabled ? () => unawaited(controller.interrupt()) : null, icon: const Icon(AppIcons.stopGenerating)),
          IconButton(tooltip: text.send, onPressed: enabled ? _send : null, icon: const Icon(AppIcons.send)),
        ])),
      ])),
    ));
  }
}

class _T3Directory extends ConsumerWidget {
  const _T3Directory({required this.onSelect});
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(t3WorkspaceProvider);
    final text = T3Text(context);
    final projectIds = {for (final project in state.catalog.projects) project['id']};
    Widget thread(T3Json row) => ListTile(
      key: ValueKey('t3-thread-${row['id']}'), selected: row['id'] == state.threadId,
      title: Text(row['title'] as String? ?? row['id'] as String),
      subtitle: Text('${row['status'] ?? 'idle'}${row['archivedAt'] == null ? '' : ' · ${text.archive}'}'),
      onTap: state.phase == T3Phase.live ? () => onSelect(row['id'] as String) : null,
    );
    return ListView(children: [
      for (final project in state.catalog.projects) ExpansionTile(
        key: PageStorageKey('t3-project-${project['id']}'), initiallyExpanded: true,
        title: Text(project['title'] as String? ?? project['workspaceRoot'] as String? ?? project['id'] as String),
        subtitle: project['workspaceRoot'] is String ? Text(project['workspaceRoot'] as String, maxLines: 1, overflow: TextOverflow.ellipsis) : null,
        children: [for (final row in state.catalog.threads) if (row['projectId'] == project['id']) thread(row)],
      ),
      for (final row in state.catalog.threads) if (!projectIds.contains(row['projectId'])) thread(row),
      if (state.catalog.threads.isEmpty) Padding(padding: const EdgeInsets.all(24), child: Text(text.noThreads)),
    ]);
  }
}

class _T3ConnectionPage extends ConsumerWidget {
  const _T3ConnectionPage({required this.environment});
  final T3Environment environment;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = T3Text(context);
    return AppPage.list(title: text.settings, children: [Padding(padding: const EdgeInsets.symmetric(horizontal: 24), child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [Text(environment.name), SelectableText(environment.baseUri.origin), SelectableText(environment.environmentId),
        const SizedBox(height: 20), Text(text.removeHelp), const SizedBox(height: 12),
        OutlinedButton(onPressed: () async {
          final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
            title: Text(text.remove), content: Text(text.removeHelp), actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: Text(text.cancel)),
              TextButton(onPressed: () => Navigator.pop(context, true), child: Text(text.remove)),
            ]));
          if (confirmed != true || !context.mounted) return;
          try {
            await ref.read(t3HostsProvider.notifier).remove(environment);
            if (context.mounted) Navigator.pop(context);
          } catch (_) {
            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text.failure)));
          }
        }, child: Text(text.remove)),
      ],
    ))]);
  }
}
