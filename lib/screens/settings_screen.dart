import 'package:flutter/material.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final AppSettings _settings = AppSettings.instance;

  @override
  void initState() {
    super.initState();
    _settings.addListener(_refresh);
  }

  @override
  void dispose() {
    _settings.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final board = _settings.sortedScoreboard();

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 28),
          children: [
            CartoonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'PREFERENCES',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1.0,
                      color: CartoonTheme.mutedInk,
                    ),
                  ),
                  const SizedBox(height: 6),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(Icons.volume_up_rounded, color: CartoonTheme.purple),
                    title: const Text('Sound & Haptics', style: TextStyle(fontWeight: FontWeight.w900)),
                    subtitle: const Text('Button clicks, reveals, and round feedback'),
                    value: _settings.soundAndHaptics,
                    onChanged: (v) => _settings.soundAndHaptics = v,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            CartoonCard(
              color: CartoonTheme.yellowSoft,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.leaderboard_rounded, color: CartoonTheme.ink),
                      SizedBox(width: 8),
                      Text(
                        'SCOREBOARD',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900, letterSpacing: 0.8),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Rounds played this session: ${_settings.roundsPlayed}',
                    style: const TextStyle(fontWeight: FontWeight.w700, color: CartoonTheme.mutedInk),
                  ),
                  const SizedBox(height: 10),
                  if (board.isEmpty)
                    const Text(
                      'Play a round to start tracking points! (Crew +1, Imposter +2)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                    )
                  else ...[
                    ...board.take(6).toList().asMap().entries.map((entry) {
                      final rank = entry.key + 1;
                      final name = entry.value.key;
                      final pts = entry.value.value;
                      final avatar = _settings.avatarsByPlayer[name] ?? '😎';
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
                            ConstrainedBox(
                              constraints: const BoxConstraints(minWidth: 32),
                              child: Text(medal, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
                            ),
                            Text(avatar, style: const TextStyle(fontSize: 20)),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(name, style: const TextStyle(fontWeight: FontWeight.w900)),
                            ),
                            const SizedBox(width: 8),
                            BadgePill(label: '$pts pt${pts == 1 ? '' : 's'}', color: CartoonTheme.surface),
                          ],
                        ),
                      );
                    }),
                    if (board.length > 6) ...[
                      const SizedBox(height: 4),
                      Text(
                        '+${board.length - 6} more player${board.length - 6 == 1 ? '' : 's'}',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: CartoonTheme.mutedInk),
                      ),
                    ],
                    const SizedBox(height: 10),
                    GameButton(
                      label: 'RESET SCORES',
                      icon: Icons.restart_alt_rounded,
                      color: CartoonTheme.coralButton,
                      height: 48,
                      onTap: () async {
                        final messenger = ScaffoldMessenger.of(context);
                        final confirm = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            backgroundColor: CartoonTheme.cream,
                            title: const Text('Reset Scores?', style: TextStyle(fontWeight: FontWeight.w900)),
                            content: const Text(
                              'This clears all scores and rounds played for the current session.',
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('CANCEL'),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(backgroundColor: CartoonTheme.coralButton),
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('RESET'),
                              ),
                            ],
                          ),
                        );
                        if (confirm == true && mounted) {
                          _settings.resetScores();
                          messenger.showSnackBar(
                            const SnackBar(content: Text('Scoreboard cleared!')),
                          );
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            const CartoonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'HOW TO PLAY',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1.0,
                      color: CartoonTheme.mutedInk,
                    ),
                  ),
                  SizedBox(height: 10),
                  _RuleRow(step: '1', text: 'Everyone gets the same secret word — except the Imposter.'),
                  SizedBox(height: 8),
                  _RuleRow(step: '2', text: 'Take turns saying exactly ONE clue word out loud.'),
                  SizedBox(height: 8),
                  _RuleRow(step: '3', text: 'Spot who is bluffing and vote them out together.'),
                  SizedBox(height: 8),
                  _RuleRow(step: '4', text: 'Catch the Imposter (+1 Crew) or survive as Imposter (+2)!'),
                ],
              ),
            ),
            const SizedBox(height: 16),
            CartoonCard(
              color: CartoonTheme.purpleSoft,
              child: Column(
                children: [
                  const Text(
                    'ABOUT THE DEVELOPER',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1.0,
                      color: CartoonTheme.mutedInk,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    width: 82,
                    height: 82,
                    decoration: BoxDecoration(
                      color: CartoonTheme.yellow,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: CartoonTheme.ink, width: 3),
                      boxShadow: const [
                        BoxShadow(color: CartoonTheme.ink, offset: Offset(0, 4)),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(21),
                      child: Image.asset(
                        'assets/icon/app_icon.png',
                        fit: BoxFit.cover,
                        semanticLabel: 'Imposter Party app icon',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Imposter Party',
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 4),
                  const BadgePill(
                    label: 'VERSION 1.1.3',
                    color: CartoonTheme.surface,
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'Developed by',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: CartoonTheme.mutedInk,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Akash Jangra',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w900,
                      color: CartoonTheme.purpleInk,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.center,
                    children: [
                      BadgePill(
                        label: 'MADE WITH ❤️ IN INDIA',
                        color: CartoonTheme.orangeSoft,
                      ),
                      BadgePill(
                        label: 'OFFLINE MULTIPLAYER',
                        color: CartoonTheme.mintSoft,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RuleRow extends StatelessWidget {
  const _RuleRow({required this.step, required this.text});
  final String step;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: CartoonTheme.yellow,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: CartoonTheme.ink, width: 1.8),
          ),
          child: Text(step, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w900)),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text, style: const TextStyle(fontWeight: FontWeight.w700)),
        ),
      ],
    );
  }
}
