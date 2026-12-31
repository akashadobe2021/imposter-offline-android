import 'dart:async';

import 'package:flutter/material.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/session_controller.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'role_screen.dart';

class ResultsScreen extends StatelessWidget {
  const ResultsScreen({
    super.key,
    required this.players,
    required this.outcome,
    this.config = const GameConfig(),
    this.session,
  });

  final List<Player> players;
  final VoteOutcome outcome;
  final GameConfig config;
  final SessionController? session;

  @override
  Widget build(BuildContext context) {
    final crewWon = outcome.winner == Winner.crew;
    final eliminated = outcome.eliminatedId == null
        ? null
        : players.where((p) => p.id == outcome.eliminatedId).firstOrNull;
    final imposters = players
        .where((p) => outcome.imposterIds.contains(p.id))
        .toList();

    final maxVotes = outcome.tally.values.isEmpty
        ? 1
        : outcome.tally.values.reduce((a, b) => a > b ? a : b);

    final settings = AppSettings.instance;
    final board = settings.sortedScoreboard();

    return Scaffold(
      appBar: AppBar(title: const Text('Round Results'), automaticallyImplyLeading: false),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            CartoonCard(
              color: crewWon ? CartoonTheme.mintSoft : CartoonTheme.coralSoft,
              child: Column(
                children: [
                  Text(crewWon ? '🎉' : '🕵️', style: const TextStyle(fontSize: 64)),
                  const SizedBox(height: 8),
                  Text(
                    crewWon ? 'CREW WINS!' : 'IMPOSTERS WIN!',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    outcome.isTie
                        ? 'The vote was tied — no one was eliminated.'
                        : outcome.skipped
                            ? 'The group skipped the vote.'
                            : '${eliminated?.name ?? "Unknown"} was voted out!',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            CartoonCard(
              color: CartoonTheme.purpleSoft,
              child: Column(
                children: [
                  const Text(
                    'SECRET WORD',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, letterSpacing: 1.0),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    outcome.secretWord.toUpperCase(),
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w900,
                      color: CartoonTheme.purple,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'IMPOSTER(S)',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, letterSpacing: 1.0),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.center,
                    children: imposters
                        .map((p) => BadgePill(
                              label: '${p.avatar} ${p.name}',
                              color: CartoonTheme.coralSoft,
                            ))
                        .toList(),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            CartoonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'VOTE BREAKDOWN',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1.0, color: CartoonTheme.mutedInk),
                  ),
                  const SizedBox(height: 12),
                  if (outcome.tally.isEmpty)
                    const Text('No votes were cast.')
                  else
                    ...outcome.tally.entries.map((entry) {
                      final label = entry.key == GameEngine.skipVoteId
                          ? '⏭️ Skip'
                          : () {
                              final p = players.where((pl) => pl.id == entry.key).firstOrNull;
                              return p == null ? entry.key : '${p.avatar} ${p.name}';
                            }();
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    label,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.w800),
                                  ),
                                ),
                                Text('${entry.value} vote${entry.value == 1 ? '' : 's'}',
                                    style: const TextStyle(fontWeight: FontWeight.w900)),
                              ],
                            ),
                            const SizedBox(height: 4),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: LinearProgressIndicator(
                                minHeight: 10,
                                value: entry.value / maxVotes,
                                backgroundColor: CartoonTheme.purpleSoft,
                                valueColor: AlwaysStoppedAnimation(
                                  outcome.imposterIds.contains(entry.key)
                                      ? CartoonTheme.coral
                                      : CartoonTheme.purple,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                ],
              ),
            ),
            if (board.isNotEmpty) ...[
              const SizedBox(height: 16),
              CartoonCard(
                color: CartoonTheme.yellowSoft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'SCOREBOARD',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1.0, color: CartoonTheme.ink),
                        ),
                        BadgePill(
                          label: 'ROUND ${settings.roundsPlayed}',
                          color: CartoonTheme.surface,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    ...board.take(6).toList().asMap().entries.map((entry) {
                      final rank = entry.key + 1;
                      final name = entry.value.key;
                      final pts = entry.value.value;
                      final avatar = settings.avatarsByPlayer[name] ?? '😎';
                      final medal = rank == 1
                          ? '🥇'
                          : rank == 2
                              ? '🥈'
                              : rank == 3
                                  ? '🥉'
                                  : '#$rank';
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 30,
                              child: Text(medal, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                            ),
                            Text(avatar, style: const TextStyle(fontSize: 20)),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                name,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w900),
                              ),
                            ),
                            BadgePill(
                              label: '$pts pt${pts == 1 ? '' : 's'}',
                              color: CartoonTheme.surface,
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 20),
            if (session == null) ...[
              GameButton(
                label: 'PLAY NEXT ROUND',
                icon: Icons.replay_rounded,
                color: CartoonTheme.mint,
                textColor: CartoonTheme.ink,
                onTap: () {
                  final nextRoles = GameEngine().deal(players, config);
                  Navigator.pushReplacement(
                    context,
                    MaterialPageRoute(
                      builder: (_) => RoleScreen(
                        players: players,
                        config: config,
                        passAndPlayRoles: nextRoles,
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 12),
            ] else if (session!.isHost) ...[
              GameButton(
                label: 'PLAY AGAIN (SAME LOBBY)',
                icon: Icons.replay_rounded,
                color: CartoonTheme.mint,
                textColor: CartoonTheme.ink,
                onTap: () {
                  unawaited(session!.returnToLobby());
                  Navigator.pop(context);
                },
              ),
              const SizedBox(height: 12),
            ],
            GameButton(
              label: 'BACK TO HOME',
              icon: Icons.home_rounded,
              color: CartoonTheme.purple,
              onTap: () => Navigator.popUntil(context, (r) => r.isFirst),
            ),
          ],
        ),
      ),
    );
  }
}
