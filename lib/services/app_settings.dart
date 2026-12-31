import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../game/game_engine.dart';
import '../models/player.dart';

/// Holds app-wide preferences (sound/haptics toggle) and cross-round scoreboard
/// stats for the active play session.
class AppSettings extends ChangeNotifier {
  AppSettings._();
  static final AppSettings instance = AppSettings._();

  bool _soundAndHaptics = true;
  int _roundsPlayed = 0;
  final Map<String, int> _scoresByPlayer = {};
  final Map<String, String> _avatarsByPlayer = {};

  bool get soundAndHaptics => _soundAndHaptics;
  int get roundsPlayed => _roundsPlayed;
  Map<String, int> get scoresByPlayer => Map.unmodifiable(_scoresByPlayer);
  Map<String, String> get avatarsByPlayer => Map.unmodifiable(_avatarsByPlayer);

  set soundAndHaptics(bool value) {
    if (_soundAndHaptics == value) return;
    _soundAndHaptics = value;
    notifyListeners();
    if (value) playTap();
  }

  void playTap() {
    if (!_soundAndHaptics) return;
    HapticFeedback.lightImpact();
    SystemSound.play(SystemSoundType.click);
  }

  void playReveal() {
    if (!_soundAndHaptics) return;
    HapticFeedback.mediumImpact();
    SystemSound.play(SystemSoundType.click);
  }

  void playSuccess() {
    if (!_soundAndHaptics) return;
    HapticFeedback.heavyImpact();
    SystemSound.play(SystemSoundType.click);
  }

  void playAlert() {
    if (!_soundAndHaptics) return;
    HapticFeedback.vibrate();
    SystemSound.play(SystemSoundType.alert);
  }

  /// Awards points after each round:
  ///   - Crew win: +1 point to every non-imposter
  ///   - Imposter win (wrong vote, tie, or skip): +2 points to every imposter
  void recordRound({
    required List<Player> players,
    required VoteOutcome outcome,
  }) {
    _roundsPlayed++;
    for (final player in players) {
      _avatarsByPlayer[player.name] = player.avatar;
      _scoresByPlayer.putIfAbsent(player.name, () => 0);
      final isImposter = outcome.imposterIds.contains(player.id);
      if (outcome.winner == Winner.crew && !isImposter) {
        _scoresByPlayer[player.name] = (_scoresByPlayer[player.name] ?? 0) + 1;
      } else if (outcome.winner == Winner.imposters && isImposter) {
        _scoresByPlayer[player.name] = (_scoresByPlayer[player.name] ?? 0) + 2;
      }
    }
    notifyListeners();
  }

  List<MapEntry<String, int>> sortedScoreboard() {
    final entries = _scoresByPlayer.entries.toList()
      ..sort((a, b) {
        final diff = b.value.compareTo(a.value);
        return diff != 0 ? diff : a.key.compareTo(b.key);
      });
    return entries;
  }

  void resetScores() {
    _roundsPlayed = 0;
    _scoresByPlayer.clear();
    _avatarsByPlayer.clear();
    notifyListeners();
  }
}
