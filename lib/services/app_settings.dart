import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../game/game_engine.dart';
import '../models/player.dart';

/// Holds app-wide preferences (sound/haptics toggle) and cross-round scoreboard
/// stats for the active play session.
class AppSettings extends ChangeNotifier {
  AppSettings._();
  static final AppSettings instance = AppSettings._();

  static const MethodChannel _hapticsChannel = MethodChannel('imposter/haptics');

  bool _soundAndHaptics = true;
  int _roundsPlayed = 0;
  final Map<String, int> _scoresById = {};
  final Map<String, String> _namesById = {};
  final Map<String, String> _avatarsById = {};

  bool get soundAndHaptics => _soundAndHaptics;
  int get roundsPlayed => _roundsPlayed;

  /// Builds unique display labels keyed from player IDs so duplicate names never
  /// merge scores and renamed players retain their accumulated points.
  Map<String, String> _displayNamesById() {
    final nameCounts = <String, int>{};
    for (final name in _namesById.values) {
      nameCounts.update(name, (v) => v + 1, ifAbsent: () => 1);
    }
    final seenCounts = <String, int>{};
    final sortedIds = _namesById.keys.toList()..sort();
    final labels = <String, String>{};
    for (final id in sortedIds) {
      final base = _namesById[id] ?? 'Player';
      if ((nameCounts[base] ?? 0) <= 1) {
        labels[id] = base;
      } else {
        final idx = (seenCounts[base] ?? 0) + 1;
        seenCounts[base] = idx;
        labels[id] = idx == 1 ? base : '$base ($idx)';
      }
    }
    return labels;
  }

  Map<String, int> get scoresByPlayer {
    final labels = _displayNamesById();
    return Map.unmodifiable({
      for (final entry in _scoresById.entries)
        (labels[entry.key] ?? entry.key): entry.value,
    });
  }

  Map<String, String> get avatarsByPlayer {
    final labels = _displayNamesById();
    return Map.unmodifiable({
      for (final entry in _avatarsById.entries)
        (labels[entry.key] ?? entry.key): entry.value,
    });
  }

  set soundAndHaptics(bool value) {
    if (_soundAndHaptics == value) return;
    _soundAndHaptics = value;
    notifyListeners();
    if (value) playToggle();
  }

  Future<void> _vibrate(String type, Future<void> Function() fallback) async {
    if (!_soundAndHaptics) return;
    try {
      final handled = await _hapticsChannel.invokeMethod<bool>('vibrate', {'type': type});
      if (handled == true) return;
    } on MissingPluginException {
      // Fallback to Flutter HapticFeedback (non-Android / tests).
    } on PlatformException {
      // Fallback below.
    }
    await fallback();
  }

  /// Subtle detent for slider steps, candidate picks, and emoji picks.
  void playTick() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('tick', HapticFeedback.selectionClick));
  }

  /// Crisp click for switches, radio/chip toggles, and dropdowns.
  void playToggle() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('click', HapticFeedback.lightImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Standard tactile click for buttons and navigation actions.
  void playTap() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('click', HapticFeedback.lightImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Stronger tap for role reveals and key state transitions.
  void playReveal() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('heavy', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Celebratory heavy pulse for game start, hotspot ready, and round results.
  void playSuccess() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('heavy', HapticFeedback.heavyImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Crisp double-pulse when a QR code scans successfully.
  void playScan() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('scan', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Friendly double-tap when a new player joins the lobby.
  void playJoin() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('join', HapticFeedback.mediumImpact));
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  /// Warning pattern for invalid QR codes, errors, or disconnects.
  void playError() {
    if (!_soundAndHaptics) return;
    unawaited(_vibrate('error', HapticFeedback.vibrate));
    unawaited(SystemSound.play(SystemSoundType.alert));
  }

  void playAlert() => playError();

  /// Awards points after each round:
  ///   - Crew win: +1 point to every non-imposter
  ///   - Imposter win (wrong vote, tie, or skip): +2 points to every imposter
  void recordRound({
    required List<Player> players,
    required VoteOutcome outcome,
  }) {
    _roundsPlayed++;
    for (final player in players) {
      _namesById[player.id] = player.name;
      _avatarsById[player.id] = player.avatar;
      _scoresById.putIfAbsent(player.id, () => 0);
      final isImposter = outcome.imposterIds.contains(player.id);
      if (outcome.winner == Winner.crew && !isImposter) {
        _scoresById[player.id] = (_scoresById[player.id] ?? 0) + 1;
      } else if (outcome.winner == Winner.imposters && isImposter) {
        _scoresById[player.id] = (_scoresById[player.id] ?? 0) + 2;
      }
    }
    notifyListeners();
  }

  List<MapEntry<String, int>> sortedScoreboard() {
    final entries = scoresByPlayer.entries.toList()
      ..sort((a, b) {
        final diff = b.value.compareTo(a.value);
        return diff != 0 ? diff : a.key.compareTo(b.key);
      });
    return entries;
  }

  void resetScores() {
    _roundsPlayed = 0;
    _scoresById.clear();
    _namesById.clear();
    _avatarsById.clear();
    notifyListeners();
  }
}
