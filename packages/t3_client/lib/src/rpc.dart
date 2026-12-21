import 'dart:async';
import 'dart:convert';

import 'models.dart';
import 'transport.dart';

/// Effect RpcSerialization.layerJson, not JSON-RPC 2.0. No request is replayed.
class T3Rpc {
  T3Rpc(this._socket,
      {this.requestTimeout = const Duration(seconds: 15),
      this.pingInterval = const Duration(seconds: 5),
      this.pingTimeout = const Duration(seconds: 15)}) {
    _clock.start();
    _reader = _socket.messages.listen(_receive,
        onError: (Object _, StackTrace __) => _failAll(_disconnected),
        onDone: () => _failAll(_disconnected));
    _heartbeat = Timer.periodic(pingInterval, (_) => _tick());
  }

  final T3Socket _socket;
  final Duration requestTimeout;
  final Duration pingInterval;
  final Duration pingTimeout;
  final Map<String, _Pending> _pending = {};
  final Stopwatch _clock = Stopwatch();
  late final StreamSubscription<Object?> _reader;
  late final Timer _heartbeat;
  Duration _lastInbound = Duration.zero;
  Duration? _firstPing;
  int _nextId = 0;
  bool _closed = false;

  static const _disconnected =
      T3Exception('disconnected', 'The T3 connection ended.');

  bool get isConnected => !_closed;

  Future<T3Json> call(String method, T3Json payload,
      {bool mutation = false}) {
    if (_closed) return Future.error(_disconnected);
    final id = '${++_nextId}';
    final done = Completer<T3Json>();
    final pending = _Pending(mutation: mutation, result: done);
    _pending[id] = pending;
    pending.timer = Timer(requestTimeout, () {
      if (_pending.remove(id) == null) return;
      _interrupt(id);
      done.completeError(mutation
          ? const T3OutcomeUnknownException()
          : const T3Exception('timeout', 'T3 did not answer the request in time.'));
    });
    _request(id, method, payload);
    return done.future;
  }

  /// A single-listener stream. Canceling stops observation, never the host run.
  Stream<T3Json> subscribe(String method, T3Json payload) {
    final id = '${++_nextId}';
    late final StreamController<T3Json> controller;
    controller = StreamController<T3Json>(
      onListen: () {
        if (_closed) {
          controller.addError(_disconnected);
          unawaited(controller.close());
          return;
        }
        _pending[id] = _Pending(mutation: false, stream: controller);
        _request(id, method, payload);
      },
      onCancel: () {
        final pending = _pending.remove(id);
        pending?.timer?.cancel();
        if (pending != null) _interrupt(id);
      },
    );
    return controller.stream;
  }

  void _request(String id, String method, T3Json payload) => _send({
        '_tag': 'Request',
        'id': id,
        'tag': method,
        'payload': payload,
        'headers': <List<String>>[],
      });

  void _interrupt(String id) =>
      _send({'_tag': 'Interrupt', 'requestId': id});

  void _send(T3Json frame) {
    if (_closed) return;
    try {
      _socket.send(jsonEncode(frame));
    } catch (_) {
      _failAll(_disconnected);
    }
  }

  void _receive(Object? data) {
    if (_closed) return;
    try {
      final text = data is String ? data : utf8.decode((data as List).cast<int>());
      final decoded = jsonDecode(text);
      _lastInbound = _clock.elapsed;
      _firstPing = null;
      for (final frame in decoded is List ? decoded : [decoded]) {
        _frame(t3Object(frame));
        if (_closed) break;
      }
    } catch (_) {
      _failAll(const T3Exception('invalid_rpc_frame', 'T3 sent an invalid RPC frame.'));
    }
  }

  void _frame(T3Json frame) {
    final tag = frame['_tag'];
    if (tag == 'Pong') return;
    if (tag == 'Defect') {
      _failAll(const T3Exception('server_defect', 'T3 reported a transport defect.'));
      return;
    }
    if (tag == 'ClientProtocolError') {
      final ids = frame['requestIds'];
      if (ids == null) {
        _failAll(const T3Exception('rpc_protocol', 'T3 reported a protocol error.'));
      } else {
        for (final id in ids as List) {
          _failOne('$id', const T3Exception('rpc_protocol', 'T3 rejected the RPC envelope.'),
              uncertain: true);
        }
      }
      return;
    }
    if (tag != 'Chunk' && tag != 'Exit') {
      throw const T3Exception('unsupported_rpc_frame', 'Unsupported RPC frame.');
    }
    final id = '${frame['requestId']}';
    final pending = _pending[id];
    // A canceled subscription may already have an in-flight chunk.
    if (pending == null) return;
    if (tag == 'Chunk') {
      if (pending.stream == null) {
        throw const T3Exception('invalid_rpc_frame', 'A unary RPC returned a chunk.');
      }
      for (final value in frame['values'] as List) {
        pending.stream!.add(t3Object(value));
      }
      _send({'_tag': 'Ack', 'requestId': id});
      return;
    }
    final exit = t3Object(frame['exit']);
    if (exit['_tag'] == 'Success') {
      final value = pending.result == null ? null : t3Object(exit['value']);
      _pending.remove(id);
      pending.timer?.cancel();
      if (pending.result != null) {
        pending.result!.complete(value!);
      } else {
        unawaited(pending.stream!.close());
      }
      return;
    }
    if (exit['_tag'] != 'Failure') {
      throw const T3Exception('invalid_rpc_frame', 'T3 sent an invalid RPC exit.');
    }
    // Effect 4 encodes Cause as an array of Fail / Die / Interrupt reasons.
    final causes = exit['cause'] as List;
    for (final reason in causes) {
      final cause = t3Object(reason);
      if (cause['_tag'] == 'Fail') {
        final error = t3Object(cause['error']);
        final code = t3ErrorCode(error, fallback: 'rpc_rejected');
        // T3 ThreadMessageIntake documents generic dispatch errors after commits.
        // Only the authorization middleware proves the write was not admitted.
        _failOne(id, T3Exception(code, 'T3 rejected the operation.'),
            uncertain: pending.mutation && error['_tag'] != 'EnvironmentAuthorizationError');
        return;
      }
    }
    _failOne(id, const T3Exception('rpc_failed', 'The T3 operation did not complete.'),
        uncertain: true);
  }

  void _failOne(String id, T3Exception error, {bool uncertain = false}) {
    final pending = _pending.remove(id);
    if (pending == null) return;
    pending.timer?.cancel();
    final failure = uncertain && pending.mutation
        ? const T3OutcomeUnknownException()
        : error;
    if (pending.result != null) {
      pending.result!.completeError(failure);
    } else {
      pending.stream!.addError(failure);
      unawaited(pending.stream!.close());
    }
  }

  void _failAll(T3Exception error) {
    if (_closed) return;
    _closed = true;
    _heartbeat.cancel();
    for (final id in _pending.keys.toList()) {
      _failOne(id, error, uncertain: true);
    }
    unawaited(_socket.close());
  }

  void _tick() {
    if (_closed) return;
    final now = _clock.elapsed;
    final ping = _firstPing;
    // A suspended timer must first send a probe before declaring the socket dead.
    if (ping != null && now - _lastInbound >= pingTimeout && now - ping >= pingInterval) {
      _failAll(const T3Exception('heartbeat_timeout', 'T3 stopped answering heartbeats.'));
      return;
    }
    if (now - _lastInbound >= pingInterval) {
      _firstPing ??= now;
      _send({'_tag': 'Ping'});
    }
  }

  Future<void> close() async {
    if (!_closed) {
      for (final entry in _pending.entries.toList()) {
        if (entry.value.stream != null) _interrupt(entry.key);
      }
      _failAll(_disconnected);
    }
    await _reader.cancel();
  }
}

class _Pending {
  _Pending({required this.mutation, this.result, this.stream});
  final bool mutation;
  final Completer<T3Json>? result;
  final StreamController<T3Json>? stream;
  Timer? timer;
}
