import 'dart:async';
import 'dart:convert';

import 'models.dart';
import 'transport.dart';

const _deviceGrant = 'urn:ietf:params:oauth:grant-type:device_code';

/// Public (non-secret) OAuth settings shipped by the official T3 Code build.
class CloudOAuthConfig {
  const CloudOAuthConfig({
    required this.tokenEndpoint,
    required this.deviceAuthorizationEndpoint,
    required this.revocationEndpoint,
    required this.userInfoEndpoint,
    required this.clientId,
    this.scopes = const ['openid', 'profile', 'email', 'offline_access'],
  });

  factory CloudOAuthConfig.production() => const CloudOAuthConfig(
        tokenEndpoint: 'https://clerk.t3.codes/oauth/token',
        deviceAuthorizationEndpoint:
            'https://clerk.t3.codes/oauth/device_authorization',
        revocationEndpoint: 'https://clerk.t3.codes/oauth/token/revoke',
        userInfoEndpoint: 'https://clerk.t3.codes/oauth/userinfo',
        clientId: 'hzxSgY2cH10sDU2r',
      );

  final String tokenEndpoint;
  final String deviceAuthorizationEndpoint;
  final String revocationEndpoint;
  final String userInfoEndpoint;
  final String clientId;
  final List<String> scopes;
}

class CloudToken {
  CloudToken({
    required this.accessToken,
    required this.expiresAt,
    this.refreshToken,
    this.accountId,
    this.displayName,
  });

  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;
  final String? accountId;
  final String? displayName;

  bool get isExpired => !DateTime.now().toUtc().isBefore(expiresAt.toUtc());

  /// Persist only in the platform secure credential store.
  T3Json toJson() => {
        'accessToken': accessToken,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        if (refreshToken != null) 'refreshToken': refreshToken,
        if (accountId != null) 'accountId': accountId,
        if (displayName != null) 'displayName': displayName,
      };

  factory CloudToken.fromJson(T3Json json) => CloudToken(
        accessToken: t3String(json, 'accessToken'),
        expiresAt: DateTime.parse(t3String(json, 'expiresAt')).toUtc(),
        refreshToken: json['refreshToken'] as String?,
        accountId: json['accountId'] as String?,
        displayName: json['displayName'] as String?,
      );

  @override
  String toString() => 'CloudToken([redacted])';
}

class CloudDeviceAuthorization {
  const CloudDeviceAuthorization({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.expiresAt,
    required this.interval,
    this.verificationUriComplete,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUri;
  final String? verificationUriComplete;
  final DateTime expiresAt;
  final Duration interval;

  @override
  String toString() => 'CloudDeviceAuthorization([redacted])';
}

class CloudAuthorizationCancelled implements Exception {
  const CloudAuthorizationCancelled();

  @override
  String toString() => 'CloudAuthorizationCancelled';
}

class CloudAuthorizationCancellation {
  bool _cancelled = false;
  final Completer<void> _signal = Completer<void>();
  bool get isCancelled => _cancelled;
  void cancel() {
    _cancelled = true;
    if (!_signal.isCompleted) _signal.complete();
  }
}

typedef CloudAuthCancellation = CloudAuthorizationCancellation;

class CloudAuthClient {
  CloudAuthClient({
    CloudOAuthConfig? config,
    T3Transport? transport,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
    this.requestTimeout = const Duration(seconds: 10),
  })  : config = config ?? CloudOAuthConfig.production(),
        _transport = transport ?? T3IoTransport(),
        _now = now ?? (() => DateTime.now().toUtc()),
        _sleep = sleep ?? ((duration) => Future<void>.delayed(duration));

  final CloudOAuthConfig config;
  final T3Transport _transport;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;
  final Duration requestTimeout;
  bool _closed = false;

  Future<CloudDeviceAuthorization> beginDeviceAuthorization() async {
    final response = await _postForm(config.deviceAuthorizationEndpoint, {
      'client_id': config.clientId,
      'scope': config.scopes.join(' '),
    });
    final value = _jsonObject(response.body, response.statusCode);
    final deviceCode = _required(value, 'device_code');
    final userCode = _required(value, 'user_code');
    final verificationUri = _required(value, 'verification_uri');
    _secureUri(verificationUri);
    final complete = value['verification_uri_complete'];
    if (complete != null) {
      if (complete is! String) throw _invalidResponse();
      _secureUri(complete);
    }
    final expiresIn = _positiveSeconds(value['expires_in']);
    final interval = _positiveSeconds(value['interval'], fallback: 5);
    return CloudDeviceAuthorization(
      deviceCode: deviceCode,
      userCode: userCode,
      verificationUri: verificationUri,
      verificationUriComplete: complete as String?,
      expiresAt: _now().add(Duration(seconds: expiresIn)),
      interval: Duration(seconds: interval),
    );
  }

  Future<CloudToken> pollDeviceAuthorization(
    CloudDeviceAuthorization authorization, {
    CloudAuthorizationCancellation? cancellation,
  }) async {
    var interval = authorization.interval;
    while (true) {
      if (cancellation?.isCancelled == true) {
        throw const CloudAuthorizationCancelled();
      }
      final remaining = authorization.expiresAt.difference(_now());
      if (remaining <= Duration.zero) {
        throw const T3Exception('authorization_expired', 'Cloud authorization expired.');
      }
      await Future.any([
        _sleep(interval < remaining ? interval : remaining),
        if (cancellation != null) cancellation._signal.future,
      ]);
      if (cancellation?.isCancelled == true) {
        throw const CloudAuthorizationCancelled();
      }
      if (!_now().isBefore(authorization.expiresAt)) {
        throw const T3Exception('authorization_expired', 'Cloud authorization expired.');
      }
      _CloudResponse response;
      try {
        response = await _postForm(config.tokenEndpoint, {
          'grant_type': _deviceGrant,
          'device_code': authorization.deviceCode,
          'client_id': config.clientId,
        }, allowError: true);
      } on T3Exception catch (error) {
        if (error.code != 'cloud_network_error') rethrow;
        interval += const Duration(seconds: 5);
        continue;
      }
      if (cancellation?.isCancelled == true) {
        throw const CloudAuthorizationCancelled();
      }
      if (response.statusCode >= 500) {
        interval += const Duration(seconds: 5);
        continue;
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        final token = await identify(_tokenFromResponse(response.body, response.statusCode));
        if (cancellation?.isCancelled == true) {
          throw const CloudAuthorizationCancelled();
        }
        return token;
      }
      final code = _errorCode(response.body);
      switch (code) {
        case 'authorization_pending':
          continue;
        case 'slow_down':
          interval += const Duration(seconds: 5);
          continue;
        case 'expired_token':
          throw const T3Exception('authorization_expired', 'Cloud authorization expired.');
        case 'access_denied':
          throw const T3Exception('authorization_denied', 'Cloud authorization was denied.');
        default:
          throw T3Exception('authorization_failed', 'Cloud authorization failed.',
              statusCode: response.statusCode);
      }
    }
  }

  Future<CloudToken> refresh(CloudToken token) async {
    final refreshToken = token.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      throw const T3Exception('refresh_unavailable', 'No cloud refresh credential is available.');
    }
    final response = await _postForm(config.tokenEndpoint, {
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': config.clientId,
    }, allowError: true);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final permanent = response.statusCode >= 400 && response.statusCode < 500 &&
          response.statusCode != 408 && response.statusCode != 429;
      throw T3Exception(permanent ? 'cloud_login_required' : 'cloud_refresh_failed',
          permanent ? 'Sign in to T3 Connect again.' : 'Could not refresh T3 Connect.',
          statusCode: response.statusCode);
    }
    final refreshed = _tokenFromResponse(response.body, response.statusCode);
    return identify(CloudToken(
      accessToken: refreshed.accessToken,
      refreshToken: refreshed.refreshToken ?? refreshToken,
      expiresAt: refreshed.expiresAt,
      accountId: token.accountId,
      displayName: token.displayName,
    ));
  }

  Future<void> revoke(CloudToken token) async {
    final value = token.refreshToken?.isNotEmpty == true
        ? token.refreshToken!
        : token.accessToken;
    await _postForm(config.revocationEndpoint, {
      'token': value,
      'client_id': config.clientId,
      if (token.refreshToken?.isNotEmpty == true) 'token_type_hint': 'refresh_token',
    });
  }

  /// The authenticated userinfo response supplies account association, not an
  /// unverified decoded JWT payload. It never authorizes an environment session.
  Future<CloudToken> identify(CloudToken token) async {
    final response = await _request('GET', _secureUri(config.userInfoEndpoint),
        headers: {'accept': 'application/json',
          'authorization': 'Bearer ${token.accessToken}'});
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw T3Exception('cloud_identity_failed', 'Could not read the T3 Connect account.',
          statusCode: response.statusCode);
    }
    final value = _jsonObject(response.body, response.statusCode);
    final accountId = _required(value, 'sub');
    if (token.accountId != null && token.accountId != accountId) {
      throw const T3Exception('cloud_account_mismatch', 'The cloud credential belongs to a different account.');
    }
    final display = value['email'] ?? value['name'] ?? value['preferred_username'];
    return CloudToken(accessToken: token.accessToken,
        refreshToken: token.refreshToken, expiresAt: token.expiresAt,
        accountId: accountId, displayName: display is String ? display : null);
  }

  Future<T3HttpResponse> _request(String method, Uri uri,
      {required Map<String, String> headers, String? body}) async {
    if (_closed) throw const T3Exception('closed', 'The cloud client is closed.');
    try {
      return await _transport.request(method, uri, headers: headers, body: body)
          .timeout(requestTimeout);
    } catch (_) {
      throw const T3Exception('cloud_network_error', 'Could not reach T3 Connect.');
    }
  }

  Future<void> close() async {
    _closed = true;
    await _transport.close();
  }

  Future<_CloudResponse> _postForm(String endpoint, Map<String, String> fields,
      {bool allowError = false}) async {
    final uri = _secureUri(endpoint);
    final body = fields.entries
        .map((entry) =>
            '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}')
        .join('&');
    final response = await _request('POST', uri, headers: const {
      'accept': 'application/json',
      'content-type': 'application/x-www-form-urlencoded',
    }, body: body);
    if (!allowError && (response.statusCode < 200 || response.statusCode >= 300)) {
      throw T3Exception('cloud_http_error', 'Cloud authentication request failed.',
          statusCode: response.statusCode);
    }
    return _CloudResponse(response.statusCode, response.body);
  }

  CloudToken _tokenFromResponse(String body, int statusCode) {
    final decoded = _jsonObject(body, statusCode);
    final accessToken = decoded['access_token'];
    final expiresIn = decoded['expires_in'];
    final refreshToken = decoded['refresh_token'];
    if (decoded['token_type'] != 'Bearer' ||
        accessToken is! String || accessToken.isEmpty ||
        expiresIn is! num || !expiresIn.isFinite || expiresIn <= 0 ||
        (refreshToken != null && refreshToken is! String)) {
      throw T3Exception('invalid_response', 'Cloud authentication returned an invalid token.',
          statusCode: statusCode);
    }
    return CloudToken(
      accessToken: accessToken,
      refreshToken: refreshToken as String?,
      expiresAt: _now().add(Duration(milliseconds: (expiresIn * 1000).floor())),
    );
  }
}

Uri _secureUri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'https' || !uri.hasAuthority ||
      uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasFragment) {
    throw const T3Exception('invalid_endpoint', 'Cloud authentication requires a credential-free HTTPS URL.');
  }
  return uri;
}

T3Exception _invalidResponse() =>
    const T3Exception('invalid_response', 'Cloud authentication returned an invalid response.');

class _CloudResponse {
  const _CloudResponse(this.statusCode, this.body);
  final int statusCode;
  final String body;
}

String _required(dynamic value, String key) {
  final result = value[key];
  if (result is! String || result.isEmpty) {
    throw const T3Exception('invalid_response', 'Cloud authentication omitted a required field.');
  }
  return result;
}

Map<String, dynamic> _jsonObject(String body, int statusCode) {
  try {
    final value = jsonDecode(body);
    if (value is Map<String, dynamic>) return value;
  } catch (_) {
    // Keep response bodies out of the public error.
  }
  throw T3Exception('invalid_response', 'Cloud authentication returned an invalid response.',
      statusCode: statusCode);
}

int _positiveSeconds(dynamic value, {int? fallback}) {
  if (value is num && value.isFinite && value > 0) return value.ceil();
  if (value == null && fallback != null) return fallback;
  throw const T3Exception('invalid_response', 'Cloud authentication returned an invalid duration.');
}

String? _errorCode(String body) {
  try {
    final value = jsonDecode(body);
    return value is Map<String, dynamic> && value['error'] is String ? value['error'] as String : null;
  } catch (_) {
    return null;
  }
}
