class T3Environment {
  const T3Environment({
    required this.id,
    required this.name,
    required this.baseUri,
    required this.environmentId,
    this.allowInsecureLocalNetwork = false,
  });

  final String id;
  final String name;
  final Uri baseUri;
  final String environmentId;
  final bool allowInsecureLocalNetwork;

  String get secretKey => 't3.environment.$id.token';
  String get pendingWriteKey => 't3.environment.$id.pending-write';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'baseUri': baseUri.toString(),
    'environmentId': environmentId,
    'allowInsecureLocalNetwork': allowInsecureLocalNetwork,
  };

  factory T3Environment.fromJson(Map<String, dynamic> json) => T3Environment(
    id: json['id'] as String,
    name: json['name'] as String,
    baseUri: Uri.parse(json['baseUri'] as String),
    environmentId: json['environmentId'] as String,
    allowInsecureLocalNetwork: json['allowInsecureLocalNetwork'] == true,
  );
}
