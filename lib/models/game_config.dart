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
    final cat = json['category'] as String? ?? 'Everyday';
    final cats = (json['categories'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList() ??
        [cat];
    final custom = (json['customWords'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList() ??
        const [];
    return GameConfig(
      maxPlayers: (json['maxPlayers'] as num?)?.toInt() ?? 20,
      imposters: (json['imposters'] as num?)?.toInt() ?? 1,
      category: cat,
      categories: cats,
      customWords: custom,
      hintsForImposter: json['hintsForImposter'] as bool? ?? true,
      timeLimitEnabled: json['timeLimitEnabled'] as bool? ?? true,
      randomImposters: json['randomImposters'] as bool? ?? false,
      discussionSeconds: (json['discussionSeconds'] as num?)?.toInt() ?? 180,
      allowSkipVote: json['allowSkipVote'] as bool? ?? true,
    );
  }
}
