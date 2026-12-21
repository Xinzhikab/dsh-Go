class T3Environment {
  const T3Environment({
    required this.id,
    required this.name,
    required this.baseUri,
    required this.environmentId,
    this.allowInsecureLocalNetwork = false,
    this.cloudAccountId,
    this.providerKind,
    this.wsBaseUri,
    this.linkedAt,
  });

  final String id;
  final String name;
  final Uri baseUri;
  final String environmentId;
  final bool allowInsecureLocalNetwork;
  /// Non-null only for environments discovered through T3 Connect.
  final String? cloudAccountId;
  final String? providerKind;
  final Uri? wsBaseUri;
  final DateTime? linkedAt;

  bool get isCloud => cloudAccountId != null;

  String get secretKey => 't3.environment.$id.token';
  String get pendingWriteKey => 't3.environment.$id.pending-write';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'baseUri': baseUri.toString(),
    'environmentId': environmentId,
    'allowInsecureLocalNetwork': allowInsecureLocalNetwork,
    if (cloudAccountId != null) 'cloudAccountId': cloudAccountId,
    if (providerKind != null) 'providerKind': providerKind,
    if (wsBaseUri != null) 'wsBaseUri': wsBaseUri.toString(),
    if (linkedAt != null) 'linkedAt': linkedAt!.toUtc().toIso8601String(),
  };

  factory T3Environment.fromJson(Map<String, dynamic> json) => T3Environment(
    id: json['id'] as String,
    name: json['name'] as String,
    baseUri: Uri.parse(json['baseUri'] as String),
    environmentId: json['environmentId'] as String,
    allowInsecureLocalNetwork: json['allowInsecureLocalNetwork'] == true,
    cloudAccountId: json['cloudAccountId'] as String?,
    providerKind: json['providerKind'] as String?,
    wsBaseUri: json['wsBaseUri'] is String ? Uri.parse(json['wsBaseUri'] as String) : null,
    linkedAt: json['linkedAt'] is String ? DateTime.tryParse(json['linkedAt'] as String) : null,
  );
}
