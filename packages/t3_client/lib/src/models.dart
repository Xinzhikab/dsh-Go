typedef T3Json = Map<String, dynamic>;

class T3Exception implements Exception {
  const T3Exception(this.code, this.message,
      {this.statusCode, this.outcomeUnknown = false});

  final String code;
  final String message;
  final int? statusCode;
  final bool outcomeUnknown;

  @override
  String toString() => 'T3Exception($code): $message';
}

class T3OutcomeUnknownException extends T3Exception {
  const T3OutcomeUnknownException()
      : super('outcome_unknown',
            'The connection ended before the host confirmed the operation. '
                'Read the thread before deciding whether to send again.',
            outcomeUnknown: true);
}

T3Json t3Object(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const T3Exception('invalid_response', 'Expected an object from T3.');
  }
  return value;
}

String t3String(T3Json value, String key) {
  final item = value[key];
  if (item is! String || item.trim().isEmpty) {
    throw const T3Exception('invalid_response', 'T3 omitted a required string.');
  }
  return item;
}

String t3ErrorCode(T3Json error, {required String fallback}) {
  const known = {
    'invalid_request', 'auth_invalid', 'insufficient_scope',
    'operation_forbidden', 'not_found', 'internal_error',
    'connect_approval_pending', 'EnvironmentAuthorizationError',
    'OrchestrationV2DispatchCommandError', 'OrchestrationDispatchCommandError',
    'KeybindingsConfigError', 'ServerSettingsError',
  };
  // Arbitrary response fields may reflect a request credential. Only display
  // contract-defined codes, never user/proxy-controlled strings or bodies.
  final value = error['code'] ?? error['_tag'];
  return value is String && known.contains(value) ? value : fallback;
}

/// Store this only in the application's credential store, never ordinary logs.
class T3AccessToken {
  T3AccessToken({
    required this.accessToken,
    required this.expiresAt,
    required List<String> scopes,
    List<String>? permissions,
  })  : scopes = List.unmodifiable(scopes),
        permissions = permissions == null ? null : List.unmodifiable(permissions);

  final String accessToken;
  final DateTime expiresAt;
  final List<String> scopes;
  final List<String>? permissions;

  bool get isExpired => !DateTime.now().toUtc().isBefore(expiresAt.toUtc());
  bool allows(String scope) => (permissions ?? scopes).contains(scope);

  T3Json toJson() => {
        'accessToken': accessToken,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'scopes': scopes,
        if (permissions != null) 'permissions': permissions,
      };

  factory T3AccessToken.fromJson(T3Json json) => T3AccessToken(
        accessToken: t3String(json, 'accessToken'),
        expiresAt: DateTime.parse(t3String(json, 'expiresAt')).toUtc(),
        scopes: (json['scopes'] as List).cast<String>(),
        permissions: (json['permissions'] as List?)?.cast<String>(),
      );

  @override
  String toString() => 'T3AccessToken([redacted])';
}
