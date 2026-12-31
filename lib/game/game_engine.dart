import 'dart:math';

import '../models/game_config.dart';
import '../models/player.dart';

class RoleCard {
  const RoleCard({
    required this.isImposter,
    required this.word,
    required this.clue,
    required this.category,
    this.hint = '',
  });

  final bool isImposter;
  final String word;
  final String clue;
  final String category;
  final String hint;

  Map<String, dynamic> toJson() => {
        'isImposter': isImposter,
        'word': word,
        'clue': clue,
        'category': category,
        'hint': hint,
      };

  factory RoleCard.fromJson(Map<String, dynamic> json) => RoleCard(
        isImposter: json['isImposter'] as bool,
        word: json['word'] as String? ?? '',
        clue: json['clue'] as String? ?? '',
        category: json['category'] as String? ?? 'Everyday',
        hint: json['hint'] as String? ?? '',
      );
}

enum Winner { crew, imposters, tie }

class VoteOutcome {
  const VoteOutcome({
    required this.tally,
    required this.eliminatedId,
    required this.imposterIds,
    required this.secretWord,
    required this.winner,
    required this.isTie,
    required this.skipped,
  });

  final Map<String, int> tally;
  final String? eliminatedId;
  final Set<String> imposterIds;
  final String secretWord;
  final Winner winner;
  final bool isTie;
  final bool skipped;

  Map<String, dynamic> toJson() => {
        'tally': tally,
        'eliminatedId': eliminatedId,
        'imposterIds': imposterIds.toList(),
        'secretWord': secretWord,
        'winner': winner.name,
        'isTie': isTie,
        'skipped': skipped,
      };

  factory VoteOutcome.fromJson(Map<String, dynamic> json) => VoteOutcome(
        tally: (json['tally'] as Map<String, dynamic>).map(
          (k, v) => MapEntry(k, (v as num).toInt()),
        ),
        eliminatedId: json['eliminatedId'] as String?,
        imposterIds: ((json['imposterIds'] as List<dynamic>?) ?? [])
            .map((e) => e as String)
            .toSet(),
        secretWord: json['secretWord'] as String? ?? '',
        winner: Winner.values.firstWhere(
          (w) => w.name == json['winner'],
          orElse: () => Winner.tie,
        ),
        isTie: json['isTie'] as bool? ?? false,
        skipped: json['skipped'] as bool? ?? false,
      );
}

class _WordEntry {
  const _WordEntry(this.word, this.hint);
  final String word;
  final String hint;
}

class GameEngine {
  static const skipVoteId = '__skip__';

  static const _wordBank = <String, List<_WordEntry>>{
    'Everyday': [
      _WordEntry('Umbrella', 'Rain'),
      _WordEntry('Pancake', 'Breakfast'),
      _WordEntry('Bicycle', 'Pedals'),
      _WordEntry('Toothbrush', 'Morning'),
      _WordEntry('Backpack', 'School'),
      _WordEntry('Popcorn', 'Movie'),
      _WordEntry('Headphones', 'Music'),
      _WordEntry('Sunglasses', 'Summer'),
      _WordEntry('Elevator', 'Floors'),
      _WordEntry('Hammock', 'Relax'),
      _WordEntry('Candle', 'Wax'),
      _WordEntry('Compass', 'North'),
      _WordEntry('Flashlight', 'Dark'),
      _WordEntry('Keychain', 'Pocket'),
      _WordEntry('Pillow', 'Sleep'),
      _WordEntry('Teapot', 'Brew'),
    ],
    'Places': [
      _WordEntry('Airport', 'Runway'),
      _WordEntry('Beach', 'Sand'),
      _WordEntry('Museum', 'Exhibit'),
      _WordEntry('Hospital', 'Nurse'),
      _WordEntry('Cinema', 'Screen'),
      _WordEntry('Library', 'Quiet'),
      _WordEntry('Bakery', 'Oven'),
      _WordEntry('Aquarium', 'Glass'),
      _WordEntry('Volcano', 'Lava'),
      _WordEntry('Lighthouse', 'Coast'),
      _WordEntry('Arcade', 'Tokens'),
      _WordEntry('Carnival', 'Rides'),
      _WordEntry('Subway', 'Underground'),
      _WordEntry('Treehouse', 'Branch'),
      _WordEntry('Planetarium', 'Stars'),
      _WordEntry('Observatory', 'Telescope'),
    ],
    'Food': [
      _WordEntry('Mango', 'Tropical'),
      _WordEntry('Pizza', 'Slice'),
      _WordEntry('Noodles', 'Slurp'),
      _WordEntry('Samosa', 'Triangle'),
      _WordEntry('Chocolate', 'Sweet'),
      _WordEntry('Burger', 'Bun'),
      _WordEntry('Waffle', 'Grid'),
      _WordEntry('Sushi', 'Roll'),
      _WordEntry('Taco', 'Shell'),
      _WordEntry('Croissant', 'Flaky'),
      _WordEntry('Gelato', 'Scoop'),
      _WordEntry('Biryani', 'Spices'),
      _WordEntry('Avocado', 'Toast'),
      _WordEntry('Pretzel', 'Twist'),
      _WordEntry('Ramen', 'Broth'),
      _WordEntry('Doughnut', 'Glaze'),
    ],
    'Movies': [
      _WordEntry('Robot', 'Metal'),
      _WordEntry('Detective', 'Clue'),
      _WordEntry('Dragon', 'Fire'),
      _WordEntry('Pirate', 'Ship'),
      _WordEntry('Superhero', 'Cape'),
      _WordEntry('Alien', 'Orbit'),
      _WordEntry('Wizard', 'Wand'),
      _WordEntry('Time Machine', 'Clock'),
      _WordEntry('Spaceship', 'Launch'),
      _WordEntry('Treasure Map', 'Island'),
      _WordEntry('Ninja', 'Shadow'),
      _WordEntry('Vampire', 'Night'),
      _WordEntry('Astronaut', 'Helmet'),
      _WordEntry('Knight', 'Armor'),
      _WordEntry('Submarine', 'Dive'),
      _WordEntry('Dinosaur', 'Fossil'),
    ],
    'Sports': [
      _WordEntry('Cricket', 'Wicket'),
      _WordEntry('Tennis', 'Racket'),
      _WordEntry('Football', 'Goal'),
      _WordEntry('Hockey', 'Stick'),
      _WordEntry('Badminton', 'Net'),
      _WordEntry('Basketball', 'Hoop'),
      _WordEntry('Archery', 'Target'),
      _WordEntry('Surfing', 'Wave'),
      _WordEntry('Skateboard', 'Ramp'),
      _WordEntry('Bowling', 'Pins'),
      _WordEntry('Fencing', 'Foil'),
      _WordEntry('Volleyball', 'Spike'),
      _WordEntry('Marathon', 'Distance'),
      _WordEntry('Snowboard', 'Slope'),
      _WordEntry('Chess', 'Checkmate'),
      _WordEntry('Gymnastics', 'Balance'),
    ],
    'India & Desi': [
      _WordEntry('Chai', 'Kulhad'),
      _WordEntry('Rickshaw', 'Meter'),
      _WordEntry('Diwali', 'Diyas'),
      _WordEntry('Holi', 'Colors'),
      _WordEntry('Taj Mahal', 'Marble'),
      _WordEntry('Pani Puri', 'Crunchy'),
      _WordEntry('Bollywood', 'Dance'),
      _WordEntry('Tabla', 'Beats'),
      _WordEntry('Rangoli', 'Doorstep'),
      _WordEntry('Lassi', 'Thick'),
      _WordEntry('Kurta', 'Festive'),
      _WordEntry('Monsoon', 'Puddles'),
      _WordEntry('Ludo', 'Dice'),
      _WordEntry('Gully Cricket', 'Street'),
      _WordEntry('Namaste', 'Greet'),
      _WordEntry('Jalebi', 'Syrup'),
    ],
    'Animals': [
      _WordEntry('Peacock', 'Feathers'),
      _WordEntry('Tiger', 'Stripes'),
      _WordEntry('Penguin', 'Iceberg'),
      _WordEntry('Dolphin', 'Splash'),
      _WordEntry('Octopus', 'Tentacles'),
      _WordEntry('Chameleon', 'Blend'),
      _WordEntry('Flamingo', 'Pink'),
      _WordEntry('Kangaroo', 'Pouch'),
      _WordEntry('Sloth', 'Slow'),
      _WordEntry('Koala', 'Eucalyptus'),
      _WordEntry('Owl', 'Hoot'),
      _WordEntry('Giraffe', 'Tall'),
      _WordEntry('Panda', 'Bamboo'),
      _WordEntry('Fox', 'Clever'),
      _WordEntry('Jellyfish', 'Glow'),
      _WordEntry('Hedgehog', 'Spikes'),
    ],
    'Party & Fun': [
      _WordEntry('Karaoke', 'Lyrics'),
      _WordEntry('Disco Ball', 'Spin'),
      _WordEntry('Fireworks', 'Sparkle'),
      _WordEntry('Balloon', 'Float'),
      _WordEntry('Confetti', 'Shower'),
      _WordEntry('Pinata', 'Candy'),
      _WordEntry('DJ Booth', 'Remix'),
      _WordEntry('Selfie', 'Pose'),
      _WordEntry('Magic Trick', 'Rabbit'),
      _WordEntry('Limbo', 'Low'),
      _WordEntry('Photobooth', 'Props'),
      _WordEntry('Treasure Hunt', 'Clues'),
      _WordEntry('Bonfire', 'Embers'),
      _WordEntry('Campfire', 'Marshmallows'),
      _WordEntry('Puzzle', 'Pieces'),
      _WordEntry('Board Game', 'Turns'),
    ],
    'Tech & Gaming': [
      _WordEntry('Wi-Fi', 'Signal'),
      _WordEntry('Bluetooth', 'Pair'),
      _WordEntry('Smartwatch', 'Wrist'),
      _WordEntry('Drone', 'Propeller'),
      _WordEntry('Podcast', 'Episode'),
      _WordEntry('Meme', 'Viral'),
      _WordEntry('Charger', 'Cable'),
      _WordEntry('Keyboard', 'Keys'),
      _WordEntry('Controller', 'Buttons'),
      _WordEntry('Firewall', 'Shield'),
      _WordEntry('VR Headset', 'Virtual'),
      _WordEntry('Emoji', 'Reaction'),
      _WordEntry('Playlist', 'Shuffle'),
      _WordEntry('Screenshot', 'Capture'),
      _WordEntry('Battery', 'Percent'),
      _WordEntry('QR Code', 'Scan'),
    ],
  };

  static Map<String, List<String>> get categories => _wordBank.map(
        (key, value) => MapEntry(key, value.map((e) => e.word).toList()),
      );

  static const avatars = <String>[
    '🦊',
    '🐸',
    '🐼',
    '🐯',
    '🐧',
    '🦄',
    '🐨',
    '🐙',
    '🦁',
    '🐝',
    '🦋',
    '🐢',
    '🦉',
    '🐬',
    '🦖',
    '🐱',
    '🐶',
    '🐵',
    '🐰',
    '🐻',
  ];

  static const _spyAdjectives = <String>[
    'Shadow',
    'Clever',
    'Stealth',
    'Agent',
    'Cosmic',
    'Turbo',
    'Sneaky',
    'Golden',
    'Mystic',
    'Swift',
    'Lucky',
    'Breezy',
    'Bold',
    'Chill',
    'Hyper',
    'Funky',
  ];

  static const _avatarAnimals = <({String name, String emoji})>[
    (name: 'Fox', emoji: '🦊'),
    (name: 'Frog', emoji: '🐸'),
    (name: 'Panda', emoji: '🐼'),
    (name: 'Tiger', emoji: '🐯'),
    (name: 'Penguin', emoji: '🐧'),
    (name: 'Unicorn', emoji: '🦄'),
    (name: 'Koala', emoji: '🐨'),
    (name: 'Octopus', emoji: '🐙'),
    (name: 'Lion', emoji: '🦁'),
    (name: 'Bee', emoji: '🐝'),
    (name: 'Butterfly', emoji: '🦋'),
    (name: 'Turtle', emoji: '🐢'),
    (name: 'Owl', emoji: '🦉'),
    (name: 'Dolphin', emoji: '🐬'),
    (name: 'Dino', emoji: '🦖'),
    (name: 'Cat', emoji: '🐱'),
    (name: 'Pup', emoji: '🐶'),
    (name: 'Monkey', emoji: '🐵'),
    (name: 'Bunny', emoji: '🐰'),
    (name: 'Bear', emoji: '🐻'),
  ];

  /// Generates a fun, distinct default player badge (e.g. "Clever Owl 42" + 🦉)
  /// so different phones don't all default to the same name and icon.
  static ({String name, String avatar}) randomPlayerIdentity({Random? random}) {
    final rng = random ?? Random();
    final adj = _spyAdjectives[rng.nextInt(_spyAdjectives.length)];
    final animal = _avatarAnimals[rng.nextInt(_avatarAnimals.length)];
    final numTag = 10 + rng.nextInt(90);
    return (name: '$adj ${animal.name} $numTag', avatar: animal.emoji);
  }

  Map<String, RoleCard> deal(
    List<Player> players,
    GameConfig config, {
    Random? random,
  }) {
    if (players.length < 3 || players.length > config.maxPlayers || players.length > 20) {
      throw ArgumentError('A game needs 3 to ${min(config.maxPlayers, 20)} players.');
    }
    if (!config.randomImposters &&
        (config.imposters < 1 || config.imposters >= players.length)) {
      throw ArgumentError('Imposter count must be at least 1 and fewer than players.');
    }
    final rng = random ?? Random.secure();
    final list = [...players]..shuffle(rng);

    int imposterCount = config.imposters;
    if (config.randomImposters) {
      // Wild mode inspired by imposter.app: 0 imposters, normal, or ALL imposters!
      final roll = rng.nextInt(10);
      if (roll == 0) {
        imposterCount = 0;
      } else if (roll == 9) {
        imposterCount = players.length;
      } else {
        imposterCount = 1 + rng.nextInt(min(config.imposters, players.length - 1));
      }
    }

    final imposterIds = list.take(imposterCount).map((p) => p.id).toSet();

    final pool = <({String category, _WordEntry entry})>[];
    for (final cat in config.activeCategories) {
      final entries = _wordBank[cat];
      if (entries != null) {
        for (final entry in entries) {
          pool.add((category: cat, entry: entry));
        }
      }
    }
    if (config.customWords.length >= 3) {
      for (final word in config.customWords) {
        final cleaned = word.trim();
        if (cleaned.isNotEmpty) {
          pool.add((category: 'Custom', entry: _WordEntry(cleaned, 'Custom word')));
        }
      }
    }
    if (pool.isEmpty) {
      for (final entry in _wordBank['Everyday']!) {
        pool.add((category: 'Everyday', entry: entry));
      }
    }

    final chosen = pool[rng.nextInt(pool.length)];
    final imposterHint = config.hintsForImposter ? chosen.entry.hint : '';

    return {
      for (final player in players)
        player.id: RoleCard(
          isImposter: imposterIds.contains(player.id),
          word: imposterIds.contains(player.id) ? '' : chosen.entry.word,
          clue: imposterIds.contains(player.id)
              ? (config.hintsForImposter
                  ? 'You are the imposter. Use the hint to blend in!'
                  : 'You are the imposter. Listen closely and blend in!')
              : 'Say exactly ONE word related to the secret word.',
          category: chosen.category,
          hint: imposterIds.contains(player.id) ? imposterHint : '',
        ),
    };
  }

  Map<String, int> tallyVotes(Map<String, String> votes) {
    final tally = <String, int>{};
    for (final target in votes.values) {
      tally.update(target, (v) => v + 1, ifAbsent: () => 1);
    }
    return tally;
  }

  String? mostVoted(Map<String, int> tally) {
    if (tally.isEmpty) return null;
    final high = tally.values.reduce(max);
    final winners = tally.entries.where((e) => e.value == high).toList();
    return winners.length == 1 ? winners.first.key : null;
  }

  VoteOutcome evaluateRound({
    required Map<String, String> votes,
    required Map<String, RoleCard> roles,
  }) {
    final tally = tallyVotes(votes);
    final top = mostVoted(tally);
    final imposterIds = roles.entries
        .where((e) => e.value.isImposter)
        .map((e) => e.key)
        .toSet();
    final secretWord = roles.values
        .firstWhere((r) => !r.isImposter, orElse: () => roles.values.first)
        .word;

    if (top == null) {
      return VoteOutcome(
        tally: tally,
        eliminatedId: null,
        imposterIds: imposterIds,
        secretWord: secretWord,
        winner: Winner.imposters,
        isTie: true,
        skipped: false,
      );
    }
    if (top == skipVoteId) {
      return VoteOutcome(
        tally: tally,
        eliminatedId: null,
        imposterIds: imposterIds,
        secretWord: secretWord,
        winner: Winner.imposters,
        isTie: false,
        skipped: true,
      );
    }
    final caughtImposter = imposterIds.contains(top);
    return VoteOutcome(
      tally: tally,
      eliminatedId: top,
      imposterIds: imposterIds,
      secretWord: secretWord,
      winner: caughtImposter ? Winner.crew : Winner.imposters,
      isTie: false,
      skipped: false,
    );
  }
}
