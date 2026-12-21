typedef T3Json = Map<String, dynamic>;

T3Json t3Map(Object? value) => Map<String, dynamic>.from(value as Map);
List<T3Json> t3Rows(Object? value) => [for (final row in value as List? ?? const []) t3Map(row)];

List<T3Json> _put(List<T3Json> rows, T3Json row) => [
  for (final existing in rows) if (existing['id'] == row['id']) row else existing,
  if (!rows.any((existing) => existing['id'] == row['id'])) row,
];

List<T3Json> _mergeVisible(List<T3Json> older, List<T3Json> current) {
  String key(T3Json row) => '${row['sourceThreadId']}/${row['sourceItemId']}';
  final rows = {for (final row in older) key(row): row, for (final row in current) key(row): row}.values.toList();
  rows.sort((a, b) => (a['position'] as int).compareTo(b['position'] as int));
  return rows;
}

class T3Catalog {
  const T3Catalog({this.sequence = 0, this.projects = const [], this.threads = const []});
  final int sequence;
  final List<T3Json> projects;
  final List<T3Json> threads;

  factory T3Catalog.snapshot(T3Json snapshot) => T3Catalog(
    sequence: snapshot['snapshotSequence'] as int,
    projects: t3Rows(snapshot['projects']),
    threads: [...t3Rows(snapshot['threads']), ...t3Rows(snapshot['archivedThreads'])],
  );

  T3Catalog apply(T3Json item) {
    if (item['kind'] == 'snapshot') {
      if (item.containsKey('resolvedRepositoryIdentityRoots')) {
        var merged = this.projects;
        for (final project in t3Rows(t3Map(item['snapshot'])['projects'])) { merged = _put(merged, project); }
        return T3Catalog(sequence: sequence, projects: merged, threads: this.threads);
      }
      final next = T3Catalog.snapshot(t3Map(item['snapshot']));
      return next.sequence >= sequence ? next : this;
    }
    final next = item['sequence'] as int?;
    if (next == null || next <= sequence) return this;
    var projects = this.projects;
    var threads = this.threads;
    switch (item['kind']) {
      case 'project.updated':
        projects = _put(projects, t3Map(item['project']));
      case 'project.removed':
        projects = [for (final row in projects) if (row['id'] != item['projectId']) row];
      case 'thread.updated':
        threads = _put(threads, t3Map(item['thread']));
      case 'thread.patched':
        threads = [for (final row in threads) if (row['id'] == item['threadId']) {...row, ...t3Map(item['patch'])} else row];
      case 'thread.removed':
        threads = [for (final row in threads) if (row['id'] != item['threadId']) row];
    }
    return T3Catalog(sequence: next, projects: projects, threads: threads);
  }
}

class T3ThreadDetail {
  const T3ThreadDetail({required this.sequence, required this.projection, this.cursor, this.hasMore = false});
  final int sequence;
  final T3Json projection;
  final String? cursor;
  final bool hasMore;

  factory T3ThreadDetail.snapshot(T3Json snapshot) => T3ThreadDetail(
    sequence: snapshot['snapshotSequence'] as int,
    projection: t3Map(snapshot['projection']),
    cursor: snapshot['historyCursor'] as String?,
    hasMore: snapshot['hasMoreHistory'] == true,
  );

  T3Json get thread => t3Map(projection['thread']);
  List<T3Json> get messages => t3Rows(projection['messages'])..sort((a, b) => (a['createdAt'] as String).compareTo(b['createdAt'] as String));
  List<T3Json> get items => projection.containsKey('visibleTurnItems')
    ? [for (final row in t3Rows(projection['visibleTurnItems'])) t3Map(row['item'])]
    : t3Rows(projection['turnItems']);
  List<T3Json> get pendingRequests => t3Rows(projection['runtimeRequests']).where((row) => row['status'] == 'pending').toList();

  String? get activeRunId {
    final runs = t3Rows(projection['runs']);
    for (final run in runs.reversed) {
      if (const ['preparing', 'running', 'starting', 'waiting'].contains(run['status'])) return run['id'] as String;
    }
    return null;
  }

  T3ThreadDetail history(T3Json page) {
    var messages = t3Rows(page['messages']);
    // History is older than live updates; the current record wins on overlap.
    for (final row in t3Rows(projection['messages'])) { messages = _put(messages, row); }
    final visible = _mergeVisible(t3Rows(page['items']), t3Rows(projection['visibleTurnItems']));
    return T3ThreadDetail(
      sequence: sequence,
      projection: {...projection, 'messages': messages, 'visibleTurnItems': visible},
      cursor: page['nextCursor'] as String?,
      hasMore: page['hasMoreHistory'] == true,
    );
  }

  T3ThreadDetail apply(T3Json item) {
    if (item['kind'] == 'snapshot') {
      final next = T3ThreadDetail.snapshot(item);
      return next.sequence >= sequence ? next : this;
    }
    final next = item['sequence'] as int?;
    if (next == null || next <= sequence) return this;
    final projection = {...this.projection};
    if (item['kind'] == 'event') {
      final event = t3Map(item['event']);
      final type = event['type'] as String;
      final payload = event['payload'] is Map ? t3Map(event['payload']) : <String, dynamic>{};
      if (type == 'run.updated' && payload['status'] == 'rolled_back') throw StateError('t3-snapshot-required');
      final collection = switch (type) {
        'message.updated' => 'messages',
        'turn-item.updated' => 'turnItems',
        'runtime-request.updated' => 'runtimeRequests',
        'run.updated' || 'run.created' => 'runs',
        'node.updated' => 'nodes',
        'plan.updated' => 'plans',
        _ => null,
      };
      if (collection != null) {
        projection[collection] = _put(t3Rows(projection[collection]), payload);
        if (collection == 'turnItems') {
          final visible = t3Rows(projection['visibleTurnItems']);
          final found = visible.any((row) => row['sourceThreadId'] == thread['id'] && row['sourceItemId'] == payload['id']);
          projection['visibleTurnItems'] = [
            for (final row in visible)
              if (row['sourceThreadId'] == thread['id'] && row['sourceItemId'] == payload['id']) {...row, 'item': payload} else row,
            if (!found) {'position': visible.isEmpty ? 0 : (visible.last['position'] as int) + 1,
              'visibility': 'local', 'sourceThreadId': thread['id'], 'sourceItemId': payload['id'], 'item': payload},
          ];
        }
      } else if (type.startsWith('thread.') && payload['id'] == thread['id']) {
        projection['thread'] = payload;
      }
    } else if (item['kind'] == 'text-delta') {
      final collection = switch (item['target']) { 'message' => 'messages', 'turn-item' => 'turnItems', 'plan' => 'plans', _ => null };
      if (collection != null) {
        projection[collection] = _delta(t3Rows(projection[collection]), item['id'] as String, item);
      }
      final mirror = item['mirrorItemId'] as String?;
      if (mirror != null) projection['turnItems'] = _delta(t3Rows(projection['turnItems']), mirror, item);
      final targetId = item['target'] == 'turn-item' ? item['id'] : mirror;
      if (targetId != null) {
        projection['visibleTurnItems'] = [
          for (final row in t3Rows(projection['visibleTurnItems']))
            if (row['sourceThreadId'] == thread['id'] && row['sourceItemId'] == targetId)
              {...row, 'item': _append(t3Map(row['item']), item)} else row,
        ];
      }
    }
    return T3ThreadDetail(sequence: next, projection: projection, cursor: cursor, hasMore: hasMore);
  }

  static List<T3Json> _delta(List<T3Json> rows, String id, T3Json item) {
    if (!rows.any((row) => row['id'] == id)) throw StateError('t3-delta-target-missing');
    return [for (final row in rows) if (row['id'] == id) _append(row, item) else row];
  }

  static T3Json _append(T3Json row, T3Json item) {
    final key = row['type'] == 'proposed_plan' || row['kind'] == 'proposed_plan' ? 'markdown' : 'text';
    final text = row[key] as String? ?? '';
    if (text.length != item['offset']) throw StateError('t3-delta-offset-mismatch');
    return {...row, key: '$text${item['chunk']}', if (item['done'] == true) 'streaming': false};
  }
}
