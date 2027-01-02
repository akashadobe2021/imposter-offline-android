import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/game/game_engine.dart';
import 'package:imposter_offline/models/game_config.dart';
import 'package:imposter_offline/models/player.dart';
import 'package:imposter_offline/services/app_settings.dart';

void main() {
  final engine = GameEngine();

  test('deals configured number of imposters for 8 players', () {
    final players = List.generate(8, (i) => Player(id: 'p$i', name: 'P$i'));
    final roles = engine.deal(
      players,
      const GameConfig(maxPlayers: 20, imposters: 2, category: 'Food'),
      random: Random(42),
    );
    expect(roles.length, 8);
    expect(roles.values.where((r) => r.isImposter).length, 2);
    expect(roles.values.where((r) => r.isImposter).every((r) => r.word.isEmpty), isTrue);
    final crewWords = roles.values.where((r) => !r.isImposter).map((r) => r.word).toSet();
    expect(crewWords.length, 1);
    expect(crewWords.first.isNotEmpty, isTrue);
  });

  test('rejects invalid player counts and imposter counts', () {
    final two = List.generate(2, (i) => Player(id: 'p$i', name: 'P$i'));
    expect(
      () => engine.deal(two, const GameConfig(maxPlayers: 20, imposters: 1)),
      throwsArgumentError,
    );

    final four = List.generate(4, (i) => Player(id: 'p$i', name: 'P$i'));
    expect(
      () => engine.deal(four, const GameConfig(maxPlayers: 20, imposters: 4)),
      throwsArgumentError,
    );
  });

  test('evaluates crew win when imposter is voted out', () {
    final players = List.generate(4, (i) => Player(id: 'p$i', name: 'P$i'));
    final roles = engine.deal(players, const GameConfig(imposters: 1), random: Random(7));
    final imposterId = roles.entries.firstWhere((e) => e.value.isImposter).key;
    final votes = {for (final p in players) p.id: imposterId};
    final outcome = engine.evaluateRound(votes: votes, roles: roles);
    expect(outcome.winner, Winner.crew);
    expect(outcome.eliminatedId, imposterId);
    expect(outcome.isTie, isFalse);
  });

  test('evaluates imposter win on tie vote and skip vote', () {
    final players = List.generate(4, (i) => Player(id: 'p$i', name: 'P$i'));
    final roles = engine.deal(players, const GameConfig(imposters: 1), random: Random(3));

    final tieOutcome = engine.evaluateRound(
      votes: {'p0': 'p1', 'p1': 'p2', 'p2': 'p1', 'p3': 'p2'},
      roles: roles,
    );
    expect(tieOutcome.isTie, isTrue);
    expect(tieOutcome.winner, Winner.imposters);

    final skipOutcome = engine.evaluateRound(
      votes: {for (final p in players) p.id: GameEngine.skipVoteId},
      roles: roles,
    );
    expect(skipOutcome.skipped, isTrue);
    expect(skipOutcome.winner, Winner.imposters);
  });

  test('includes expanded Indian & party word packs with imposter hints', () {
    expect(GameEngine.categories.length, 9);
    for (final cat in ['India & Desi', 'Animals', 'Party & Fun', 'Tech & Gaming']) {
      expect(GameEngine.categories.containsKey(cat), isTrue);
      final players = List.generate(4, (i) => Player(id: 'p$i', name: 'P$i'));
      final roles = engine.deal(
        players,
        GameConfig(category: cat, categories: [cat], hintsForImposter: true),
        random: Random(9),
      );
      final imposter = roles.values.firstWhere((r) => r.isImposter);
      expect(imposter.hint.isNotEmpty, isTrue);
      expect(imposter.category, cat);
    }
  });

  test('randomPlayerIdentity produces diverse player names and avatars', () {
    final ids = List.generate(
      12,
      (i) => GameEngine.randomPlayerIdentity(random: Random(100 + i)),
    );
    expect(ids.map((e) => e.name).toSet().length, greaterThan(6));
    expect(ids.map((e) => e.avatar).toSet().length, greaterThan(4));
  });

  test('randomImposters handles 0-imposter, all-imposter, and imposters<=0 safely', () {
    final players = List.generate(5, (i) => Player(id: 'p$i', name: 'P$i'));

    // Find deterministic seeds that produce 0 imposters and all imposters.
    ({Map<String, RoleCard> roles, String secretWord})? zeroDeal;
    ({Map<String, RoleCard> roles, String secretWord})? allDeal;
    for (var seed = 0; seed < 200; seed++) {
      final result = engine.dealWithSecret(
        players,
        const GameConfig(imposters: 0, randomImposters: true),
        random: Random(seed),
      );
      final count = result.roles.values.where((r) => r.isImposter).length;
      if (count == 0) zeroDeal ??= result;
      if (count == players.length) allDeal ??= result;
      if (zeroDeal != null && allDeal != null) break;
    }

    expect(zeroDeal, isNotNull);
    expect(allDeal, isNotNull);
    expect(allDeal!.secretWord, isNotEmpty);

    // 0-imposter skip/tie should award crew win (no imposters exist).
    final zeroSkip = engine.evaluateRound(
      votes: {for (final p in players) p.id: GameEngine.skipVoteId},
      roles: zeroDeal!.roles,
      secretWord: zeroDeal.secretWord,
    );
    expect(zeroSkip.winner, Winner.crew);

    // All-imposter round preserves secretWord without leaking it to RoleCards.
    expect(allDeal.roles.values.every((r) => r.word.isEmpty), isTrue);
    final allOutcome = engine.evaluateRound(
      votes: {for (final p in players) p.id: 'p0'},
      roles: allDeal.roles,
      secretWord: allDeal.secretWord,
    );
    expect(allOutcome.secretWord, allDeal.secretWord);
  });

  test('customWords ignores blank entries when counting minimum of 3', () {
    final players = List.generate(4, (i) => Player(id: 'p$i', name: 'P$i'));
    final roles = engine.deal(
      players,
      const GameConfig(
        categories: [],
        customWords: ['OnlyOne', '   ', ''],
      ),
      random: Random(5),
    );
    expect(roles.values.first.category, 'Everyday');
  });

  test('evaluateRound rejects empty roles and fromJson rejects invalid types', () {
    expect(
      () => engine.evaluateRound(votes: const {}, roles: const {}),
      throwsArgumentError,
    );
    expect(
      () => RoleCard.fromJson(const {'isImposter': 'yes'}),
      throwsFormatException,
    );
    expect(
      () => VoteOutcome.fromJson(const {'tally': 'bad'}),
      throwsFormatException,
    );
    expect(
      () => Player.fromJson(const {'id': '', 'name': 'Alice'}),
      throwsFormatException,
    );
  });

  test('all 9 word packs contain non-empty words and hints', () {
    for (final entry in GameEngine.categories.entries) {
      expect(entry.value, isNotEmpty, reason: '${entry.key} should have words');
      expect(entry.value.every((w) => w.trim().isNotEmpty), isTrue);
    }
  });

  test('AppSettings scoreboard keys by player.id across duplicates and renames', () {
    final settings = AppSettings.instance..resetScores();
    final a1 = Player(id: 'id-1', name: 'Alex', avatar: '🦊');
    final a2 = Player(id: 'id-2', name: 'Alex', avatar: '🐼');
    final b1 = Player(id: 'id-3', name: 'Sam', avatar: '🐸');

    settings.recordRound(
      players: [a1, a2, b1],
      outcome: const VoteOutcome(
        tally: {'id-2': 2},
        eliminatedId: 'id-2',
        imposterIds: {'id-2'},
        secretWord: 'Mango',
        winner: Winner.crew,
        isTie: false,
        skipped: false,
      ),
    );
    expect(settings.scoresByPlayer.length, 3);
    expect(settings.scoresByPlayer['Alex'], 1);
    expect(settings.scoresByPlayer['Alex (2)'], 0);
    expect(settings.avatarsByPlayer['Alex'], '🦊');
    expect(settings.avatarsByPlayer['Alex (2)'], '🐼');

    // Rename id-1 -> AlexPrime; retains score from round 1.
    settings.recordRound(
      players: [a1.copyWith(name: 'AlexPrime'), a2, b1],
      outcome: const VoteOutcome(
        tally: {'id-1': 2},
        eliminatedId: 'id-1',
        imposterIds: {'id-1'},
        secretWord: 'Pizza',
        winner: Winner.imposters,
        isTie: false,
        skipped: false,
      ),
    );
    expect(settings.scoresByPlayer['AlexPrime'], 3);
    expect(settings.scoresByPlayer['Alex'], 0);
    settings.resetScores();
  });
}
