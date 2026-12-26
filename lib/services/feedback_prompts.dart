import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:vybe/constants/version.dart';

/// A local reminder, independent of account data, listening history and stats.
/// Only Home claims an impression. A rebuild must never show a second prompt.
class FeedbackPrompts extends ChangeNotifier {
  FeedbackPrompts(
    this._box, {
    this.version = appVersion,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static final instance = FeedbackPrompts(Hive.box('userNoBackup'));
  static const _key = 'feedbackPromptsV1';
  final Box _box;
  final String version;
  final DateTime Function() _now;
  bool _visible = false;
  int _revision = 0;

  Map get _state {
    final value = _box.get(_key);
    return value is Map ? value : const {};
  }

  bool get enabled => _state['enabled'] != false;
  bool get visible => _visible && enabled;
  bool get updated => _state['updated'] == true;

  /// Called before the backup service updates lastInstalledAppVersion.
  Future<void> noteVersion(String? previousVersion) async {
    final state = _state;
    if (state['version'] == version) return;
    final old = state['version'] ?? previousVersion;
    final upgrade = old != null && old != version;
    await _box.put(_key, {
      ...state,
      'version': version,
      'updated': upgrade,
      'eligibleAt': _now().toUtc().add(Duration(days: upgrade ? 1 : 7)),
    });
  }

  Future<void> visitHome() async {
    if (_visible || !enabled) return;
    final state = _state;
    final now = _now().toUtc();
    final eligible = state['eligibleAt'];
    final next = state['next'];
    if (state['version'] != version ||
        eligible is! DateTime ||
        now.isBefore(eligible) ||
        (next is DateTime && now.isBefore(next))) {
      return;
    }
    // Even an ignored card gets a quiet period, including across rapid updates.
    final revision = ++_revision;
    await _box.put(_key, {...state, 'next': now.add(const Duration(days: 30))});
    if (!enabled || revision != _revision) return;
    _visible = true;
    notifyListeners();
  }

  void dismiss() {
    _revision++;
    if (!_visible) return;
    _visible = false;
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    await _box.put(_key, {..._state, 'enabled': value});
    _revision++;
    _visible = false;
    notifyListeners();
  }

  Future<void> submitted() async {
    dismiss();
    await _box.put(_key, {
      ..._state,
      'next': _now().toUtc().add(const Duration(days: 30)),
    });
  }
}
