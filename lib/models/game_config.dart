class GameConfig {
  const GameConfig({
    this.maxPlayers = 20,
    this.imposters = 1,
    this.category = 'Everyday',
    this.categories = const ['Everyday'],
    this.customWords = const [],
    this.hintsForImposter = true,
    this.timeLimitEnabled = true,
    this.randomImposters = false,
    this.discussionSeconds = 180,
    this.allowSkipVote = true,
  });

  final int maxPlayers;
  final int imposters;
  final String category;
  final List<String> categories;
  final List<String> customWords;
  final bool hintsForImposter;
  final bool timeLimitEnabled;
  final bool randomImposters;
  final int discussionSeconds;
  final bool allowSkipVote;

  List<String> get activeCategories =>
      categories.isNotEmpty ? categories : [category];

  Map<String, dynamic> toJson() => {
        'maxPlayers': maxPlayers,
        'imposters': imposters,
        'category': category,
        'categories': activeCategories,
        'customWords': customWords,
        'hintsForImposter': hintsForImposter,
        'timeLimitEnabled': timeLimitEnabled,
        'randomImposters': randomImposters,
        'discussionSeconds': discussionSeconds,
        'allowSkipVote': allowSkipVote,
      };

  factory GameConfig.fromJson(Map<String, dynamic> json) {
    final rawCat = json['category'];
    final cat = (rawCat is String && rawCat.trim().isNotEmpty) ? rawCat.trim() : 'Everyday';
    final rawCats = json['categories'];
    final cats = rawCats is List
        ? rawCats
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : [cat];
    final rawCustom = json['customWords'];
    final custom = rawCustom is List
        ? rawCustom
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .map((e) => e.length > 40 ? e.substring(0, 40) : e)
            .take(50)
            .toList()
        : const <String>[];
    final rawMaxPlayers = json['maxPlayers'];
    final maxPlayers = (rawMaxPlayers is num ? rawMaxPlayers.toInt() : 20).clamp(3, 20);
    final rawImposters = json['imposters'];
    final imposters = (rawImposters is num ? rawImposters.toInt() : 1).clamp(1, maxPlayers - 1);
    final rawSeconds = json['discussionSeconds'];
    final discussionSeconds = (rawSeconds is num ? rawSeconds.toInt() : 180).clamp(15, 900);
    return GameConfig(
      maxPlayers: maxPlayers,
      imposters: imposters,
      category: cat,
      categories: cats.isNotEmpty ? cats : [cat],
      customWords: custom,
      hintsForImposter: json['hintsForImposter'] is bool ? json['hintsForImposter'] as bool : true,
      timeLimitEnabled: json['timeLimitEnabled'] is bool ? json['timeLimitEnabled'] as bool : true,
      randomImposters: json['randomImposters'] == true,
      discussionSeconds: discussionSeconds,
      allowSkipVote: json['allowSkipVote'] is bool ? json['allowSkipVote'] as bool : true,
    );
  }
}
