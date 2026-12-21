import 'package:flutter/services.dart';
import 'package:t3_client/t3_client.dart';

/// Dart boundary for the official Clerk Android SDK session.
///
/// The SDK owns its session and refresh credentials; Dart only receives a
/// short-lived relay template token through the method channel.
class NativeClerkAuthClient extends CloudAuthClient {
  NativeClerkAuthClient({MethodChannel? channel}) : _channel = channel ?? const MethodChannel(_channelName);

  static const _channelName = 'dsh/t3-connect-clerk';
  static const _allowedErrors = <String>{
    'unsupported', 'not_configured', 'not_signed_in', 'cancelled', 'native_error',
  };
  final MethodChannel _channel;

  Future<T3CloudAccount?> currentAccount() async {
    final value = await _invoke('status');
    if (value == null) return null;
    final account = value['account'];
    if (account == null) return null;
    if (account is! Map) throw const T3Exception('native_error', 'Invalid Clerk account.');
    final id = account['id'];
    if (id is! String || id.isEmpty) throw const T3Exception('native_error', 'Invalid Clerk account.');
    final display = account['displayName'];
    return T3CloudAccount(id, display is String ? display : null);
  }

  Future<CloudToken> freshToken() async {
    final value = await _invoke('getToken', arguments: const {'template': 't3-relay'});
    if (value == null) throw const T3Exception('not_signed_in', 'Cloud sign-in is required.');
    final accessToken = value['accessToken'];
    final expiresAt = value['expiresAt'];
    final accountId = value['accountId'];
    if (accessToken is! String || accessToken.isEmpty ||
        expiresAt is! String || accountId is! String || accountId.isEmpty) {
      throw const T3Exception('native_error', 'Invalid Clerk token.');
    }
    final parsedExpiry = DateTime.tryParse(expiresAt)?.toUtc();
    if (parsedExpiry == null) throw const T3Exception('native_error', 'Invalid Clerk token.');
    final display = value['displayName'];
    return CloudToken(
      accessToken: accessToken,
      expiresAt: parsedExpiry,
      accountId: accountId,
      displayName: display is String ? display : null,
    );
  }

  Future<CloudToken> signInNative() async {
    final value = await _invoke('signIn');
    if (value != null && value['accessToken'] is String) {
      return _tokenFromValue(value);
    }
    return freshToken();
  }

  Future<void> signOutNative() => _invoke('signOut').then((_) {});

  CloudToken _tokenFromValue(Map<String, dynamic> value) {
    final accessToken = value['accessToken'];
    final expiresAt = value['expiresAt'];
    final accountId = value['accountId'];
    if (accessToken is! String || accessToken.isEmpty || expiresAt is! String ||
        accountId is! String || accountId.isEmpty) {
      throw const T3Exception('native_error', 'Invalid Clerk token.');
    }
    final expiry = DateTime.tryParse(expiresAt)?.toUtc();
    if (expiry == null) throw const T3Exception('native_error', 'Invalid Clerk token.');
    final display = value['displayName'];
    return CloudToken(accessToken: accessToken, expiresAt: expiry, accountId: accountId,
      displayName: display is String ? display : null);
  }

  Future<Map<String, dynamic>?> _invoke(String method, {Map<String, dynamic>? arguments}) async {
    try {
      final result = await _channel.invokeMethod<dynamic>(method, arguments);
      if (result == null) return null;
      if (result is! Map) throw const T3Exception('native_error', 'Invalid Clerk response.');
      return Map<String, dynamic>.from(result);
    } on PlatformException catch (error) {
      final code = _allowedErrors.contains(error.code) ? error.code : 'native_error';
      throw T3Exception(code, 'Cloud sign-in failed.');
    } on MissingPluginException {
      throw const T3Exception('unsupported', 'Cloud sign-in is unavailable on this platform.');
    }
  }
}

class T3CloudAccount {
  const T3CloudAccount(this.id, this.displayName);
  final String id;
  final String? displayName;
}
