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

  factory Player.fromJson(Map<String, dynamic> json) => Player(
        id: json['id'] as String,
        name: json['name'] as String,
        avatar: json['avatar'] as String? ?? '😎',
        isHost: json['isHost'] as bool? ?? false,
        connected: json['connected'] as bool? ?? true,
        ready: json['ready'] as bool? ?? false,
        hasVoted: json['hasVoted'] as bool? ?? false,
      );
}
