import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/game/game_engine.dart';
import 'package:imposter_offline/models/game_config.dart';
import 'package:imposter_offline/models/player.dart';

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
}
