import 'dart:async';

import 'package:flutter/material.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/protocol.dart';
import '../network/session_controller.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'results_screen.dart';

class VotingScreen extends StatefulWidget {
  const VotingScreen({
    super.key,
    required this.players,
    required this.config,
    this.passAndPlayRoles,
    this.session,
    this.hostPeerId,
  });

  final List<Player> players;
  final GameConfig config;
  final Map<String, RoleCard>? passAndPlayRoles;
  final SessionController? session;
  final String? hostPeerId;

  @override
  State<VotingScreen> createState() => _VotingScreenState();
}

class _VotingScreenState extends State<VotingScreen> {
  String? _selected;
  int _voterIndex = 0;
  final Map<String, String> _localVotes = {};
  bool _navigated = false;

  @override
  void initState() {
    super.initState();
    widget.session?.addListener(_onSessionChanged);
  }

  @override
  void dispose() {
    widget.session?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = widget.session!;
    if (session.phase == GamePhase.results &&
        session.lastOutcome != null &&
        !_navigated) {
      _navigated = true;
      AppSettings.instance.recordRound(
        players: session.players,
        outcome: session.lastOutcome!,
      );
      AppSettings.instance.playSuccess();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ResultsScreen(
            players: session.players,
            outcome: session.lastOutcome!,
            config: widget.config,
            session: session,
          ),
        ),
      );
      return;
    }
    setState(() {});
  }

  void _submitVote() {
    final target = _selected;
    if (target == null) return;

    if (widget.session != null) {
      unawaited(widget.session!.submitVote(target, hostPeerId: widget.hostPeerId));
      return;
    }

    // Pass & Play sequential secret ballot
    final voter = widget.players[_voterIndex];
    _localVotes[voter.id] = target;
    if (_voterIndex < widget.players.length - 1) {
      setState(() {
        _voterIndex++;
        _selected = null;
      });
    } else {
      final outcome = GameEngine().evaluateRound(
        votes: _localVotes,
        roles: widget.passAndPlayRoles!,
      );
      AppSettings.instance.recordRound(
        players: widget.players,
        outcome: outcome,
      );
      AppSettings.instance.playSuccess();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ResultsScreen(
            players: widget.players,
            outcome: outcome,
            config: widget.config,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final isMultiplayer = session != null;
    final players = session?.players ?? widget.players;
    final alreadyVoted = isMultiplayer && session.hasSubmittedVote;
    final currentVoter = isMultiplayer ? session.localPlayer : players[_voterIndex];

    return Scaffold(
      appBar: AppBar(title: const Text('Cast Your Vote')),
      body: SafeArea(
        top: false,
        child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'WHO IS THE IMPOSTER?',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 6),
            Center(
              child: BadgePill(
                label: isMultiplayer
                    ? '${session.votesReceived}/${session.totalVoters} VOTES RECEIVED'
                    : '${currentVoter.avatar} ${currentVoter.name}\'S SECRET BALLOT',
                color: CartoonTheme.yellowSoft,
              ),
            ),
            if (isMultiplayer) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  minHeight: 10,
                  value: session.totalVoters == 0
                      ? 0
                      : session.votesReceived / session.totalVoters,
                  backgroundColor: CartoonTheme.purpleSoft,
                  valueColor: const AlwaysStoppedAnimation(CartoonTheme.purple),
                ),
              ),
            ],
            const SizedBox(height: 14),
            if (alreadyVoted)
              const Expanded(
                child: Center(
                  child: CartoonCard(
                    color: CartoonTheme.mintSoft,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('✅', style: TextStyle(fontSize: 56)),
                        SizedBox(height: 10),
                        Text(
                          'VOTE LOCKED IN!',
                          style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Waiting for the remaining players to vote...',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              Expanded(
                child: ListView(
                  children: [
                    ...players.map((p) {
                      final selected = _selected == p.id;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: GestureDetector(
                          onTap: () {
                            if (_selected != p.id) {
                              AppSettings.instance.playTick();
                            }
                            setState(() => _selected = p.id);
                          },
                          child: CartoonCard(
                            color: selected ? CartoonTheme.purpleSoft : CartoonTheme.surface,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                            child: Row(
                              children: [
                                Text(p.avatar, style: const TextStyle(fontSize: 28)),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    p.name,
                                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                                  ),
                                ),
                                Icon(
                                  selected
                                      ? Icons.check_circle_rounded
                                      : Icons.circle_outlined,
                                  color: selected ? CartoonTheme.purple : CartoonTheme.mutedInk,
                                  size: 26,
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                    if (widget.config.allowSkipVote)
                      GestureDetector(
                        onTap: () {
                          if (_selected != GameEngine.skipVoteId) {
                            AppSettings.instance.playTick();
                          }
                          setState(() => _selected = GameEngine.skipVoteId);
                        },
                        child: CartoonCard(
                          color: _selected == GameEngine.skipVoteId
                              ? CartoonTheme.yellowSoft
                              : CartoonTheme.surface,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          child: Row(
                            children: [
                              const Text('⏭️', style: TextStyle(fontSize: 24)),
                              const SizedBox(width: 12),
                              const Expanded(
                                child: Text(
                                  'Skip vote',
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                                ),
                              ),
                              Icon(
                                _selected == GameEngine.skipVoteId
                                    ? Icons.check_circle_rounded
                                    : Icons.circle_outlined,
                                color: _selected == GameEngine.skipVoteId
                                    ? CartoonTheme.orange
                                    : CartoonTheme.mutedInk,
                                size: 26,
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            if (!alreadyVoted)
              GameButton(
                label: 'SUBMIT SECRET VOTE',
                icon: Icons.lock_rounded,
                color: CartoonTheme.coral,
                onTap: _selected == null ? null : _submitVote,
              ),
          ],
        ),
      ),
      ),
    );
  }
}
