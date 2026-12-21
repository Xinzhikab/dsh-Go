import 'package:dsh_app/remote/t3/t3_projection.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _message(String text) => {'id': 'm', 'role': 'assistant', 'text': text, 'createdAt': '2026-01-01', 'streaming': true};

void main() {
  test('catalog deduplicates environment-wide sequence without requiring consecutive numbers', () {
    var catalog = T3Catalog.snapshot({'snapshotSequence': 10, 'projects': [], 'threads': [], 'archivedThreads': []});
    catalog = catalog.apply({'kind': 'thread.updated', 'sequence': 50, 'thread': {'id': 'thread', 'title': 'live'}});
    catalog = catalog.apply({'kind': 'thread.updated', 'sequence': 49, 'thread': {'id': 'thread', 'title': 'stale'}});
    expect(catalog.sequence, 50);
    expect(catalog.threads.single['title'], 'live');
  });

  test('history preserves live records, opaque cursor and fork-visible item order', () {
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 10, 'historyCursor': 'opaque:1', 'hasMoreHistory': true,
      'projection': {'thread': {'id': 'fork'}, 'messages': [_message('live')], 'turnItems': [], 'visibleTurnItems': [
        {'position': 5, 'sourceThreadId': 'fork', 'sourceItemId': 'new', 'item': {'id': 'new', 'type': 'reasoning', 'text': 'new'}},
      ]}});
    final merged = detail.history({'snapshotSequence': 99, 'nextCursor': 'opaque:2', 'hasMoreHistory': true,
      'messages': [_message('old')], 'items': [
        {'position': 1, 'sourceThreadId': 'parent', 'sourceItemId': 'inherited', 'item': {'id': 'inherited', 'type': 'reasoning', 'text': 'inherited'}},
      ]});
    expect(merged.sequence, 10, reason: 'History page must not skip concurrent live events.');
    expect(merged.messages.single['text'], 'live');
    expect(merged.items.map((row) => row['id']), ['inherited', 'new']);
    expect(merged.cursor, 'opaque:2');
  });

  test('repository identity enrichment snapshot never replaces the directory', () {
    final catalog = T3Catalog.snapshot({'snapshotSequence': 10, 'projects': [{'id': 'p', 'title': 'Project'}],
      'threads': [{'id': 't'}], 'archivedThreads': []});
    final next = catalog.apply({'kind': 'snapshot', 'resolvedRepositoryIdentityRoots': ['/repo'],
      'snapshot': {'snapshotSequence': 10, 'projects': [{'id': 'p', 'title': 'Project', 'repositoryIdentity': 'repo'}],
        'threads': [], 'archivedThreads': []}});
    expect(next.threads.single['id'], 't');
    expect(next.projects.single['repositoryIdentity'], 'repo');
    expect(next.sequence, 10);
  });

  test('live turn-item update does not discard fork inherited rows or reorder items', () {
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 10, 'projection': {'thread': {'id': 'fork'}, 'turnItems': [],
      'visibleTurnItems': [
        {'position': 1, 'sourceThreadId': 'parent', 'sourceItemId': 'a', 'item': {'id': 'a', 'text': 'inherited'}},
        {'position': 2, 'sourceThreadId': 'fork', 'sourceItemId': 'b', 'item': {'id': 'b', 'text': 'old'}},
      ]}});
    final next = detail.apply({'kind': 'event', 'sequence': 20, 'event': {'type': 'turn-item.updated', 'payload': {'id': 'b', 'text': 'new'}}});
    expect(next.items.map((row) => row['text']), ['inherited', 'new']);
  });

  test('text deltas require exact offsets and duplicate sequence is harmless', () {
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 10, 'projection': {'thread': {'id': 'thread'}, 'messages': [_message('hi')]}});
    final event = {'kind': 'text-delta', 'sequence': 12, 'target': 'message', 'id': 'm', 'offset': 2, 'chunk': '!'};
    final next = detail.apply(event);
    expect(next.apply(event).messages.single['text'], 'hi!');
    expect(() => next.apply({...event, 'sequence': 15, 'offset': 0}), throwsStateError);
  });

  test('stop targets the observed running turn rather than a later queued input', () {
    final detail = T3ThreadDetail.snapshot({'snapshotSequence': 10, 'projection': {
      'thread': {'id': 'thread'}, 'runs': [
        {'id': 'running', 'status': 'running'},
        {'id': 'queued', 'status': 'queued'},
      ],
    }});
    expect(detail.activeRunId, 'running');
  });
}
