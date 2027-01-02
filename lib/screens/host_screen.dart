import 'dart:async';

import 'package:flutter/material.dart';
import '../game/game_engine.dart';
import '../models/game_config.dart';
import '../models/player.dart';
import '../network/native_transport_channel.dart';
import '../network/room_invite.dart';
import '../network/security.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';
import '../widgets/cartoon_card.dart';
import '../widgets/game_button.dart';
import 'lobby_screen.dart';

class HostScreen extends StatefulWidget {
  const HostScreen({
    super.key,
    required this.hostName,
    required this.hostAvatar,
  });

  final String hostName;
  final String hostAvatar;

  @override
  State<HostScreen> createState() => _HostScreenState();
}

class _HostScreenState extends State<HostScreen> {
  int _players = 6;
  int _imposters = 1;
  int _discussionSeconds = 180;
  final Set<String> _selectedCategories = {'Everyday'};
  final List<String> _customWords = [];
  bool _hintsForImposter = true;
  bool _timeLimitEnabled = true;
  bool _randomImposters = false;
  String _transport = 'auto';
  bool _allowSkipVote = true;

  late final String _room = RoomInvite.newCode();
  late final String _secret = RoomInvite.newSecret();
  DeviceCapabilities _caps = DeviceCapabilities.unknown;

  @override
  void initState() {
    super.initState();
    _loadCapabilities();
  }

  Future<void> _loadCapabilities() async {
    final caps = await NativeTransportChannel.queryCapabilities();
    if (mounted) {
      setState(() => _caps = caps);
    }
  }

  void _openCustomWordsDialog() {
    AppSettings.instance.playTap();
    showDialog<void>(
      context: context,
      builder: (ctx) => _CustomWordsDialog(
        words: _customWords,
        onChanged: () => setState(() {}),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final invite = RoomInvite(
      roomCode: _room,
      hostName: widget.hostName,
      transport: _transport,
      secret: _secret,
      peerHint: widget.hostName,
    );

    return Scaffold(
      appBar: AppBar(title: const Text('Host a Game')),
      body: SafeArea(
        top: false,
        child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
        children: [
          CartoonCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'GAME RULES',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1.0, color: CartoonTheme.mutedInk),
                ),
                const SizedBox(height: 10),
                _sliderLabel('Total players', '$_players'),
                Slider(
                  value: _players.toDouble(),
                  min: 3,
                  max: 20,
                  divisions: 17,
                  label: '$_players',
                  onChanged: (v) {
                    final next = v.round();
                    if (next != _players) {
                      AppSettings.instance.playTick();
                    }
                    setState(() {
                      _players = next;
                      if (_imposters >= _players) _imposters = _players - 1;
                    });
                  },
                ),
                _sliderLabel('Imposters', _randomImposters ? 'RANDOM' : '$_imposters'),
                Slider(
                  value: _imposters.toDouble(),
                  min: 1,
                  max: (_players - 1).toDouble(),
                  divisions: _players > 2 ? _players - 2 : 1,
                  label: '$_imposters',
                  onChanged: _randomImposters
                      ? null
                      : (v) {
                          final next = v.round();
                          if (next != _imposters) {
                            AppSettings.instance.playTick();
                          }
                          setState(() => _imposters = next);
                        },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Random imposter mode', style: TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: const Text('Could be 0, normal, or all imposters!'),
                  value: _randomImposters,
                  onChanged: (v) {
                    AppSettings.instance.playToggle();
                    setState(() => _randomImposters = v);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Hints for imposter', style: TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: const Text('Give the imposter a 1-word clue'),
                  value: _hintsForImposter,
                  onChanged: (v) {
                    AppSettings.instance.playToggle();
                    setState(() => _hintsForImposter = v);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Time limit', style: TextStyle(fontWeight: FontWeight.w800)),
                  value: _timeLimitEnabled,
                  onChanged: (v) {
                    AppSettings.instance.playToggle();
                    setState(() => _timeLimitEnabled = v);
                  },
                ),
                if (_timeLimitEnabled) ...[
                  _sliderLabel('Duration', '${_discussionSeconds ~/ 60} min ${_discussionSeconds % 60 == 0 ? '' : '${_discussionSeconds % 60}s'}'.trim()),
                  Slider(
                    value: _discussionSeconds.toDouble(),
                    min: 60,
                    max: 300,
                    divisions: 8,
                    label: '${_discussionSeconds}s',
                    onChanged: (v) {
                      final next = v.round();
                      if (next != _discussionSeconds) {
                        AppSettings.instance.playTick();
                      }
                      setState(() => _discussionSeconds = next);
                    },
                  ),
                ],
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Flexible(
                      child: Text(
                        'Categories',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        AppSettings.instance.playToggle();
                        setState(() {
                          if (_selectedCategories.length == GameEngine.categories.length) {
                            _selectedCategories
                              ..clear()
                              ..add('Everyday');
                          } else {
                            _selectedCategories.addAll(GameEngine.categories.keys);
                          }
                        });
                      },
                      child: Text(
                        _selectedCategories.length == GameEngine.categories.length
                            ? 'RESET'
                            : 'SELECT ALL',
                        style: const TextStyle(fontWeight: FontWeight.w900),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ...GameEngine.categories.keys.map((cat) {
                      final active = _selectedCategories.contains(cat);
                      return FilterChip(
                        label: Text(cat, style: const TextStyle(fontWeight: FontWeight.w800)),
                        selected: active,
                        selectedColor: CartoonTheme.yellowSoft,
                        onSelected: (selected) {
                          AppSettings.instance.playTick();
                          setState(() {
                            if (selected) {
                              _selectedCategories.add(cat);
                            } else if (_selectedCategories.length > 1) {
                              _selectedCategories.remove(cat);
                            }
                          });
                        },
                      );
                    }),
                    ActionChip(
                      avatar: const Icon(Icons.edit_note_rounded, size: 18),
                      label: Text(
                        _customWords.isEmpty
                            ? 'Custom Words'
                            : 'Custom (${_customWords.length})',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      onPressed: _openCustomWordsDialog,
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                const Text('Wireless transport', style: TextStyle(fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  initialValue: _transport,
                  isExpanded: true,
                  items: const [
                    DropdownMenuItem(
                      value: 'wifi_direct',
                      child: Text('Wi-Fi Direct (Primary)', overflow: TextOverflow.ellipsis),
                    ),
                    DropdownMenuItem(
                      value: 'bluetooth',
                      child: Text('Bluetooth Fallback', overflow: TextOverflow.ellipsis),
                    ),
                    DropdownMenuItem(
                      value: 'auto',
                      child: Text('Auto (Wi-Fi Direct + BT)', overflow: TextOverflow.ellipsis),
                    ),
                  ],
                  onChanged: (v) {
                    AppSettings.instance.playToggle();
                    setState(() => _transport = v ?? _transport);
                  },
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    _radioPillButton(
                      label: _caps.wifiEnabled
                          ? 'WI-FI ON'
                          : (_caps.wifiDirectAvailable ? 'TAP: TURN ON WI-FI' : 'WI-FI DIRECT N/A'),
                      color: _caps.wifiEnabled
                          ? CartoonTheme.mintSoft
                          : (_caps.wifiDirectAvailable ? CartoonTheme.yellowSoft : CartoonTheme.coralSoft),
                      icon: Icons.wifi_tethering_rounded,
                      onTap: () async {
                        AppSettings.instance.playTap();
                        await NativeTransportChannel.openWifiPanel();
                        await Future<void>.delayed(const Duration(seconds: 1));
                        unawaited(_loadCapabilities());
                      },
                    ),
                    _radioPillButton(
                      label: _caps.bluetoothEnabled
                          ? 'BT ON'
                          : (_caps.bluetoothAvailable ? 'TAP: TURN ON BT' : 'BT N/A'),
                      color: _caps.bluetoothEnabled ? CartoonTheme.skySoft : CartoonTheme.yellowSoft,
                      icon: Icons.bluetooth_rounded,
                      onTap: () async {
                        AppSettings.instance.playTap();
                        await NativeTransportChannel.ensureBluetoothEnabled(discoverable: true);
                        await Future<void>.delayed(const Duration(seconds: 1));
                        unawaited(_loadCapabilities());
                      },
                    ),
                    if (_caps.sdkInt > 0 && _caps.sdkInt <= 32 && !_caps.locationEnabled)
                      _radioPillButton(
                        label: 'TAP: TURN ON LOCATION',
                        color: CartoonTheme.orangeSoft,
                        icon: Icons.location_on_rounded,
                        onTap: () async {
                          AppSettings.instance.playTap();
                          await NativeTransportChannel.openLocationSettings();
                          await Future<void>.delayed(const Duration(seconds: 1));
                          unawaited(_loadCapabilities());
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Allow skip vote', style: TextStyle(fontWeight: FontWeight.w800)),
                  value: _allowSkipVote,
                  onChanged: (v) {
                    AppSettings.instance.playToggle();
                    setState(() => _allowSkipVote = v);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          CartoonCard(
            color: CartoonTheme.mintSoft,
            child: Column(
              children: [
                const Icon(Icons.wifi_tethering_rounded, size: 38, color: CartoonTheme.ink),
                const SizedBox(height: 8),
                const Text(
                  'INSTANT QR HOTSPOT',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: 1.0),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Tap Open Lobby & Host below. Your phone automatically creates a live Wi-Fi QR code so friends just scan once and join straight into your lobby!',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                Text(
                  'ROOM  $_room',
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 3,
                  ),
                ),
                const SizedBox(height: 6),
                BadgePill(
                  label: 'KEY ${MessageSigner.fingerprint(_secret)}',
                  color: CartoonTheme.purpleSoft,
                  icon: Icons.shield_rounded,
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          GameButton(
            label: 'OPEN LOBBY & HOST',
            icon: Icons.play_arrow_rounded,
            color: CartoonTheme.purple,
            onTap: () {
              final cats = _selectedCategories.toList();
              final config = GameConfig(
                maxPlayers: _players,
                imposters: _imposters,
                category: cats.first,
                categories: cats,
                customWords: List.of(_customWords),
                hintsForImposter: _hintsForImposter,
                timeLimitEnabled: _timeLimitEnabled,
                randomImposters: _randomImposters,
                discussionSeconds: _discussionSeconds,
                allowSkipVote: _allowSkipVote,
              );
              final hostPlayer = Player(
                id: 'host-${MessageSigner.randomToken(byteLength: 4)}',
                name: widget.hostName,
                avatar: widget.hostAvatar,
                isHost: true,
                ready: true,
              );
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => LobbyScreen(
                    config: config,
                    invite: invite,
                    localPlayer: hostPlayer,
                    isHost: true,
                  ),
                ),
              );
            },
          ),
        ],
      ),
      ),
    );
  }

  Widget _radioPillButton({
    required String label,
    required Color color,
    required IconData icon,
    required VoidCallback onTap,
  }) =>
      Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              child: BadgePill(
                label: label,
                color: color,
                icon: icon,
              ),
            ),
          ),
        ),
      );

  Widget _sliderLabel(String title, String value) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
          const SizedBox(width: 8),
          BadgePill(label: value, color: CartoonTheme.yellowSoft),
        ],
      );
}

class _CustomWordsDialog extends StatefulWidget {
  const _CustomWordsDialog({
    required this.words,
    required this.onChanged,
  });

  final List<String> words;
  final VoidCallback onChanged;

  @override
  State<_CustomWordsDialog> createState() => _CustomWordsDialogState();
}

class _CustomWordsDialogState extends State<_CustomWordsDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _addWord() {
    final w = _controller.text.trim();
    if (w.isEmpty) return;
    final duplicate = widget.words.any((existing) => existing.toLowerCase() == w.toLowerCase());
    if (duplicate) {
      AppSettings.instance.playError();
      setState(() => _error = '"$w" is already added.');
      return;
    }
    AppSettings.instance.playTap();
    setState(() {
      widget.words.add(w);
      _controller.clear();
      _error = null;
    });
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final needsMore = widget.words.isNotEmpty && widget.words.length < 3;
    return AlertDialog(
      backgroundColor: CartoonTheme.cream,
      title: const Text('Custom Words', style: TextStyle(fontWeight: FontWeight.w900)),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Add at least 3 words to mix your own category into the game.',
                style: TextStyle(fontSize: 12, color: CartoonTheme.mutedInk),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      maxLength: 24,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _addWord(),
                      decoration: const InputDecoration(
                        hintText: 'Add a secret word',
                        counterText: '',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: 'Add word',
                    onPressed: _addWord,
                    icon: const Icon(Icons.add_rounded),
                  ),
                ],
              ),
              if (_error != null) ...[
                const SizedBox(height: 6),
                Text(
                  _error!,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: CartoonTheme.coralInk,
                  ),
                ),
              ] else if (needsMore) ...[
                const SizedBox(height: 6),
                Text(
                  'Add ${3 - widget.words.length} more word${3 - widget.words.length == 1 ? '' : 's'} to include custom words.',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: CartoonTheme.orangeInk,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: widget.words
                    .asMap()
                    .entries
                    .map((entry) => Chip(
                          label: Text(entry.value, style: const TextStyle(fontWeight: FontWeight.w800)),
                          onDeleted: () {
                            AppSettings.instance.playTick();
                            setState(() {
                              widget.words.removeAt(entry.key);
                              _error = null;
                            });
                            widget.onChanged();
                          },
                        ))
                    .toList(),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            AppSettings.instance.playTap();
            Navigator.pop(context);
          },
          child: const Text('DONE'),
        ),
      ],
    );
  }
}
