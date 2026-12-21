import 'dart:convert';

import 'package:flutter/material.dart';

import '../../l10n/t3_text.dart';
import '../../remote/t3/t3_projection.dart';

class T3Transcript extends StatelessWidget {
  const T3Transcript({super.key, required this.detail, required this.loadingHistory, required this.enabled,
    required this.onHistory, required this.onRespond});

  final T3ThreadDetail detail;
  final bool loadingHistory;
  final bool enabled;
  final VoidCallback onHistory;
  final Future<bool> Function(String id, String decision) onRespond;

  @override
  Widget build(BuildContext context) {
    final text = T3Text(context);
    final messages = detail.messages;
    final messageIds = {for (final message in messages) message['id']};
    final items = detail.items;
    final itemMessageIds = {for (final item in items) item['messageId']};
    final rows = !detail.projection.containsKey('visibleTurnItems') && items.isEmpty ? messages : [
      for (final item in items)
        if (messageIds.contains(item['messageId']))
          {...item, ...messages.firstWhere((message) => message['id'] == item['messageId'])}
        else item,
      if (!detail.projection.containsKey('visibleTurnItems'))
        for (final message in messages) if (!itemMessageIds.contains(message['id'])) message,
    ];
    return ListView.builder(
      key: PageStorageKey('t3-transcript-${detail.thread['id']}'),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      itemCount: rows.length + 2,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(detail.thread['title'] as String? ?? detail.thread['id'] as String, style: Theme.of(context).textTheme.titleLarge),
            if (detail.hasMore) Center(child: TextButton(onPressed: loadingHistory ? null : onHistory, child: Text(text.history))),
          ]);
        }
        if (index == rows.length + 1) return const SizedBox(height: 12);
        final row = rows[index - 1];
        if (row['type'] == 'approval_request' || row['type'] == 'user_input_request') {
          final requests = detail.pendingRequests.where((request) => request['id'] == row['requestId']);
          final request = requests.isEmpty ? null : requests.first;
          final live = request != null && t3Map(request['responseCapability'])['type'] == 'live';
          return _RequestCard(key: ValueKey(row['id']), item: row, enabled: enabled && live,
            pending: request != null, onRespond: onRespond);
        }
        final user = row['role'] == 'user' || row['type'] == 'user_message';
        String printable(Object? value) => value is String ? value : const JsonEncoder.withIndent('  ').convert(value);
        final body = switch (row['type']) {
          'command_execution' || 'dynamic_tool' => [if (row['input'] != null) printable(row['input']), if (row['output'] != null) printable(row['output'])].join('\n\n'),
          'error' => row['failure'] is Map ? printable((row['failure'] as Map)['message']) : row['message'],
          _ => row['text'] ?? row['markdown'] ?? row['output'] ?? row['input'] ?? row['prompt'] ?? row['message'],
        };
        final attachments = t3Rows(row['attachments']);
        return Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: DecoratedBox(
          decoration: BoxDecoration(color: user ? Theme.of(context).colorScheme.surfaceContainerHighest : Colors.transparent,
            borderRadius: BorderRadius.circular(16)),
          child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(user ? text.you : row['role'] as String? ?? row['type'] as String? ?? 'T3', style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 4),
            // A text-only renderer deliberately has no DSH tools, links, or plugin execution.
            if (body != null && (body is! String || body.isNotEmpty)) SelectableText(printable(body)),
            for (final attachment in attachments) Text('${attachment['name'] ?? attachment['type'] ?? 'attachment'}'),
            if (body == null) Text('${row['type'] ?? 'item'} · ${row['status'] ?? ''}'),
            if (row['streaming'] == true) Text(text.waiting, style: Theme.of(context).textTheme.labelSmall),
          ])),
        ));
      },
    );
  }
}

class _RequestCard extends StatelessWidget {
  const _RequestCard({super.key, required this.item, required this.enabled, required this.pending, required this.onRespond});
  final T3Json item;
  final bool enabled;
  final bool pending;
  final Future<bool> Function(String, String) onRespond;

  @override
  Widget build(BuildContext context) {
    final text = T3Text(context);
    final options = t3Rows(item['options']);
    final questions = t3Rows(item['questions']);
    return Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(text.approval, style: Theme.of(context).textTheme.titleMedium),
      if (item['prompt'] is String) SelectableText(item['prompt'] as String),
      if (item['reason'] is String) SelectableText(item['reason'] as String),
      for (final question in questions) SelectableText(question['question'] as String),
      if (pending && (options.isEmpty || questions.isNotEmpty)) Text(text.unsupportedRequest),
      if (questions.isEmpty) for (final option in options) ...[
        if (option['warning'] is String) Text(option['warning'] as String),
        OutlinedButton(onPressed: enabled ? () async {
          await onRespond(item['requestId'] as String, option['decision'] as String);
        } : null, child: Text(option['label'] as String)),
      ],
    ])));
  }
}
