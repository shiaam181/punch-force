import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:in_app_update/in_app_update.dart';

/// Checks Google Play for newer releases and launches the official Play Store
/// immediate update popup (falling back to flexible update if immediate is not
/// allowed). Safe to call on offline, debug, or sideloaded devices — errors
/// are ignored so scanning is never blocked.
class AppUpdateService {
  AppUpdateService({
    Future<AppUpdateInfo> Function()? checkForUpdate,
    Future<AppUpdateResult> Function()? performImmediateUpdate,
    Future<AppUpdateResult> Function()? startFlexibleUpdate,
    Future<void> Function()? completeFlexibleUpdate,
    bool Function()? isAndroid,
    DateTime Function()? now,
    this.checkInterval = const Duration(minutes: 30),
  })  : _checkForUpdate = checkForUpdate ?? InAppUpdate.checkForUpdate,
        _performImmediateUpdate =
            performImmediateUpdate ?? InAppUpdate.performImmediateUpdate,
        _startFlexibleUpdate =
            startFlexibleUpdate ?? InAppUpdate.startFlexibleUpdate,
        _completeFlexibleUpdate =
            completeFlexibleUpdate ?? InAppUpdate.completeFlexibleUpdate,
        _isAndroid =
            isAndroid ?? (() => !kIsWeb && defaultTargetPlatform == TargetPlatform.android),
        _now = now ?? DateTime.now;

  final Future<AppUpdateInfo> Function() _checkForUpdate;
  final Future<AppUpdateResult> Function() _performImmediateUpdate;
  final Future<AppUpdateResult> Function() _startFlexibleUpdate;
  final Future<void> Function() _completeFlexibleUpdate;
  final bool Function() _isAndroid;
  final DateTime Function() _now;
  final Duration checkInterval;

  bool _checking = false;
  DateTime? _lastCheckedAt;

  /// Checks Google Play for an available update and launches the update UI if
  /// one exists. Pass [force] = true to bypass the [checkInterval] throttle.
  Future<void> checkAndPrompt({bool force = false}) async {
    if (!_isAndroid() || _checking) return;

    final currentTime = _now();
    if (!force &&
        _lastCheckedAt != null &&
        currentTime.difference(_lastCheckedAt!) < checkInterval) {
      return;
    }

    _checking = true;
    try {
      final info = await _checkForUpdate();
      _lastCheckedAt = _now();

      final shouldImmediate = info.updateAvailability ==
              UpdateAvailability.developerTriggeredUpdateInProgress ||
          (info.updateAvailability == UpdateAvailability.updateAvailable &&
              info.immediateUpdateAllowed);

      if (shouldImmediate) {
        await _performImmediateUpdate();
        return;
      }

      if (info.updateAvailability == UpdateAvailability.updateAvailable &&
          info.flexibleUpdateAllowed) {
        final result = await _startFlexibleUpdate();
        if (result == AppUpdateResult.success) {
          await _completeFlexibleUpdate();
        }
      }
    } catch (e) {
      // Expected on debug/sideloaded builds, emulators without Play, or offline.
      debugPrint('In-app update check skipped: $e');
    } finally {
      _checking = false;
    }
  }
}
