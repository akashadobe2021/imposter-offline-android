class Player {
  Player({
    required this.id,
    required this.name,
    this.avatar = '😎',
    this.isHost = false,
    this.connected = true,
    this.ready = false,
    this.hasVoted = false,
  });

  final String id;
  final String name;
  final String avatar;
  final bool isHost;
  bool connected;
  bool ready;
  bool hasVoted;

  Player copyWith({
    String? name,
    String? avatar,
    bool? isHost,
    bool? connected,
    bool? ready,
    bool? hasVoted,
  }) =>
      Player(
        id: id,
        name: name ?? this.name,
        avatar: avatar ?? this.avatar,
        isHost: isHost ?? this.isHost,
        connected: connected ?? this.connected,
        ready: ready ?? this.ready,
        hasVoted: hasVoted ?? this.hasVoted,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'avatar': avatar,
        'isHost': isHost,
        'connected': connected,
        'ready': ready,
        'hasVoted': hasVoted,
      };

  factory Player.fromJson(Map<String, dynamic> json) {
    final rawId = json['id'];
    final rawName = json['name'];
    if (rawId is! String || rawId.trim().isEmpty) {
      throw const FormatException('Player is missing a valid id.');
    }
    if (rawName is! String) {
      throw const FormatException('Player is missing a valid name.');
    }
    final cleanedName = rawName.trim();
    final safeName = cleanedName.isEmpty
        ? 'Player'
        : (cleanedName.length > 40 ? cleanedName.substring(0, 40) : cleanedName);
    final rawAvatar = json['avatar'];
    final safeAvatar = (rawAvatar is String && rawAvatar.isNotEmpty)
        ? (rawAvatar.length > 16 ? rawAvatar.substring(0, 16) : rawAvatar)
        : '😎';
    return Player(
      id: rawId.trim(),
      name: safeName,
      avatar: safeAvatar,
      isHost: json['isHost'] == true,
      connected: json['connected'] != false,
      ready: json['ready'] == true,
      hasVoted: json['hasVoted'] == true,
    );
  }
}
