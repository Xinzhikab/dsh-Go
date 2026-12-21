import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

class T3HttpResponse {
  const T3HttpResponse(this.statusCode, this.body, {this.headers = const {}});
  final int statusCode;
  final String body;
  final Map<String, String> headers;
}

abstract interface class T3Socket {
  Stream<Object?> get messages;
  void send(String text);
  Future<void> close();
}

abstract interface class T3Transport {
  Future<T3HttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body});
  Future<T3Socket> connect(Uri uri);
  Future<void> close();
}

class T3IoTransport implements T3Transport {
  T3IoTransport({this.timeout = const Duration(seconds: 15)});
  final Duration timeout;
  final HttpClient _http = HttpClient();

  @override
  Future<T3HttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body}) async {
    HttpClientRequest? pending;
    var expired = false;
    try {
      return await (() async {
        final request = await _http.openUrl(method, uri);
        pending = request;
        if (expired) {
          request.abort();
          throw TimeoutException('T3 request timed out.');
        }
        // Credentials never follow a redirect, including same-origin redirects.
        request.followRedirects = false;
        headers.forEach((key, value) => request.headers.set(key, value));
        if (body != null) request.add(utf8.encode(body));
        final response = await request.close();
        final text = await utf8.decoder.bind(response).join();
        final responseHeaders = <String, String>{};
        response.headers.forEach((key, values) {
          responseHeaders[key.toLowerCase()] = values.join(', ');
        });
        return T3HttpResponse(response.statusCode, text, headers: responseHeaders);
      })().timeout(timeout);
    } on TimeoutException {
      expired = true;
      pending?.abort();
      rethrow;
    }
  }

  @override
  Future<T3Socket> connect(Uri uri) async {
    var expired = false;
    final opening = WebSocket.connect(uri.toString(),
        customClient: _NoRedirectUpgradeClient(_http));
    opening.then((socket) {
      if (expired) unawaited(socket.close());
    }, onError: (Object _) {});
    try {
      return _IoSocket(await opening.timeout(timeout));
    } on TimeoutException {
      expired = true;
      rethrow;
    }
  }

  @override
  Future<void> close() async => _http.close(force: true);
}

// WebSocket.connect owns the standard handshake but does not disable HTTP
// redirects. Set the request policy before it can send a one-time ticket.
class _NoRedirectUpgradeClient implements HttpClient {
  _NoRedirectUpgradeClient(this.delegate);
  final HttpClient delegate;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await delegate.openUrl(method, url);
    request.followRedirects = false;
    return request;
  }

  @override
  void close({bool force = false}) => delegate.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _IoSocket implements T3Socket {
  _IoSocket(this.socket);
  final WebSocket socket;
  @override
  Stream<Object?> get messages => socket;
  @override
  void send(String text) => socket.add(text);
  @override
  Future<void> close() async {
    await socket.close();
  }
}

/// No DNS-name exception: LAN HTTP is an explicit, unencrypted IP-only opt-in.
void validateT3BaseUri(Uri uri, {required bool allowInsecureLocalNetwork}) {
  if (!uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      (uri.scheme != 'https' && uri.scheme != 'http')) {
    throw const T3Exception('invalid_endpoint',
        'Use an HTTP(S) environment origin without credentials, query or path.');
  }
  if (uri.scheme == 'https') return;
  final ip = InternetAddress.tryParse(uri.host.replaceAll(RegExp(r'[\[\]]'), ''));
  var local = ip?.isLoopback == true;
  if (ip?.type == InternetAddressType.IPv4) {
    final b = ip!.rawAddress;
    local = local || b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168);
  } else if (ip?.type == InternetAddressType.IPv6) {
    local = local || (ip!.rawAddress[0] & 0xfe) == 0xfc;
  }
  if (!allowInsecureLocalNetwork || !local) {
    throw const T3Exception('insecure_endpoint',
        'HTTPS is required. Unencrypted local IP connections need explicit consent.');
  }
}
