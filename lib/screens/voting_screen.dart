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

    if (widget.players.isEmpty || widget.passAndPlayRoles == null) return;

    // Pass & Play sequential secret ballot
    final safeIndex = _voterIndex.clamp(0, widget.players.length - 1);
    final voter = widget.players[safeIndex];
    _localVotes[voter.id] = target;
    if (safeIndex < widget.players.length - 1) {
      setState(() {
        _voterIndex = safeIndex + 1;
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

  Future<void> _confirmForceEndVoting() async {
    final session = widget.session;
    if (session == null || !session.isHost) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: CartoonTheme.cream,
        title: const Text('End Voting Early?', style: TextStyle(fontWeight: FontWeight.w900)),
        content: Text(
          'Tally the ${session.votesReceived} vote${session.votesReceived == 1 ? '' : 's'} received so far and show results now?',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: CartoonTheme.coralButton),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('END VOTING'),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) {
      await session.forceEndVoting();
    }
  }

  Future<bool> _confirmLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: CartoonTheme.cream,
        title: const Text('Leave Round?', style: TextStyle(fontWeight: FontWeight.w900)),
        content: const Text(
          'Voting is still in progress. Return to the lobby?',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('STAY'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: CartoonTheme.coralButton),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('LEAVE'),
          ),
        ],
      ),
    );
    return leave == true;
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final isMultiplayer = session != null;
    final players = session?.players ?? widget.players;
    final alreadyVoted = isMultiplayer && session.hasSubmittedVote;
    final safeIndex = players.isEmpty ? 0 : _voterIndex.clamp(0, players.length - 1);
    final currentVoter = isMultiplayer
        ? session.localPlayer
        : (players.isEmpty
            ? Player(id: 'local', name: 'Player', avatar: '😎')
            : players[safeIndex]);
    final pendingIds = isMultiplayer && session.isHost
        ? session.pendingVoterIds
        : const <String>{};
    final pendingPlayers = players.where((p) => pendingIds.contains(p.id)).toList();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        final leave = await _confirmLeave();
        if (leave && mounted) {
          navigator.pop();
        }
      },
      child: Scaffold(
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
                    maxLines: 2,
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
                          : (session.votesReceived / session.totalVoters).clamp(0.0, 1.0),
                      backgroundColor: CartoonTheme.purpleSoft,
                      valueColor: const AlwaysStoppedAnimation(CartoonTheme.purple),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                if (alreadyVoted)
                  Expanded(
                    child: Center(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            CartoonCard(
                              color: CartoonTheme.mintSoft,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text('✅', style: TextStyle(fontSize: 56)),
                                  const SizedBox(height: 10),
                                  const Text(
                                    'VOTE LOCKED IN!',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
                                  ),
                                  const SizedBox(height: 6),
                                  const Text(
                                    'Waiting for the remaining players to vote...',
                                    textAlign: TextAlign.center,
                                  ),
                                  if (pendingPlayers.isNotEmpty) ...[
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      alignment: WrapAlignment.center,
                                      children: pendingPlayers
                                          .map(
                                            (p) => BadgePill(
                                              label: p.connected
                                                  ? '${p.avatar} ${p.name}'
                                                  : '${p.avatar} ${p.name} (OFFLINE)',
                                              color: p.connected
                                                  ? CartoonTheme.surface
                                                  : CartoonTheme.coralSoft,
                                              textColor: p.connected
                                                  ? CartoonTheme.ink
                                                  : CartoonTheme.coralInk,
                                            ),
                                          )
                                          .toList(),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (session.isHost) ...[
                              const SizedBox(height: 16),
                              GameButton(
                                label: 'END VOTING NOW',
                                icon: Icons.gavel_rounded,
                                color: CartoonTheme.coralButton,
                                onTap: _confirmForceEndVoting,
                              ),
                            ],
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
                            child: Semantics(
                              button: true,
                              selected: selected,
                              label: 'Vote for ${p.name}',
                              child: InkWell(
                                borderRadius: BorderRadius.circular(22),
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
                                        color: selected ? CartoonTheme.purpleInk : CartoonTheme.mutedInk,
                                        size: 26,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        }),
                        if (widget.config.allowSkipVote)
                          Semantics(
                            button: true,
                            selected: _selected == GameEngine.skipVoteId,
                            label: 'Skip vote',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(22),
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
                                          ? CartoonTheme.orangeInk
                                          : CartoonTheme.mutedInk,
                                      size: 26,
                                    ),
                                  ],
                                ),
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
                    color: CartoonTheme.coralButton,
                    onTap: _selected == null ? null : _submitVote,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
