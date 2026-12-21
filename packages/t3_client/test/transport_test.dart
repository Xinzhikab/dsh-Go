import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

void main() {
  test('HTTP is rejected by default; explicit LAN IP opt-in excludes public/name endpoints', () {
    for (final url in ['http://127.0.0.1:3773', 'http://192.168.1.4', 'http://[::1]']) {
      expect(() => T3Client(baseUri: Uri.parse(url)), throwsA(isA<T3Exception>()));
      final client = T3Client(baseUri: Uri.parse(url), allowInsecureLocalNetwork: true);
      unawaited(client.close());
    }
    for (final url in ['http://8.8.8.8', 'http://localhost', 'http://example.com', 'http://169.254.1.1']) {
      expect(() => T3Client(baseUri: Uri.parse(url), allowInsecureLocalNetwork: true),
          throwsA(isA<T3Exception>()));
    }
    for (final url in ['https://user:pass@example.com', 'https://example.com/path', 'https://example.com/?token=secret']) {
      expect(() => T3Client(baseUri: Uri.parse(url)), throwsA(isA<T3Exception>()));
    }
  });

  test('real HTTP transport refuses redirects, including to same origin', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final transport = T3IoTransport();
    final visited = <String>[];
    final serving = server.listen((request) async {
      visited.add(request.uri.path);
      request.response.statusCode = HttpStatus.temporaryRedirect;
      request.response.headers.set('location', '/other');
      await request.response.close();
    });
    try {
      final response = await transport.request('GET', Uri.parse('http://127.0.0.1:${server.port}/start'),
          headers: {'authorization': 'Bearer must-not-follow'});
      expect(response.statusCode, 307);
      expect(visited, ['/start']);
    } finally {
      await transport.close();
      await serving.cancel();
      await server.close(force: true);
    }
  });

  test('real websocket transport exchanges unmodified Effect RPC frames', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final transport = T3IoTransport();
    final finished = Completer<void>();
    WebSocket? hostSocket;
    final serving = server.listen((request) async {
      hostSocket = await WebSocketTransformer.upgrade(request);
      hostSocket!.listen((data) {
        final frame = jsonDecode(data as String) as Map<String, dynamic>;
        if (frame['_tag'] == 'Request') {
          expect(frame['tag'], 'server.probe');
          expect(frame['headers'], isEmpty);
          hostSocket!.add(jsonEncode({
            '_tag': 'Exit', 'requestId': frame['id'],
            'exit': {'_tag': 'Success', 'value': {'serverTime': '2026-01-01T00:00:00Z'}},
          }));
          finished.complete();
        }
      });
    });
    T3Rpc? rpc;
    try {
      final socket = await transport.connect(Uri.parse('ws://127.0.0.1:${server.port}/ws'));
      rpc = T3Rpc(socket);
      expect(await rpc.call('server.probe', {}), {'serverTime': '2026-01-01T00:00:00Z'});
      await finished.future;
    } finally {
      await rpc?.close();
      await hostSocket?.close();
      await transport.close();
      await serving.cancel();
      await server.close(force: true);
    }
  });

  test('websocket upgrade does not follow a ticket-bearing redirect', () async {
    final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final transport = T3IoTransport();
    var targetVisits = 0;
    final targetServing = target.listen((request) async {
      targetVisits++;
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    });
    final originServing = origin.listen((request) async {
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set('location',
          'http://127.0.0.1:${target.port}/ws?wsTicket=must-not-follow');
      await request.response.close();
    });
    try {
      await expectLater(transport.connect(Uri.parse(
          'ws://127.0.0.1:${origin.port}/ws?wsTicket=must-not-follow')), throwsA(anything));
      expect(targetVisits, 0);
    } finally {
      await transport.close();
      await originServing.cancel();
      await targetServing.cancel();
      await origin.close(force: true);
      await target.close(force: true);
    }
  });
}
