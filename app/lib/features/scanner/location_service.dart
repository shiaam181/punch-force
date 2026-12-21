import 'dart:async';

import 'package:geolocator/geolocator.dart';

import '../../core/punch_logic.dart';

/// Foreground-only GPS for a punch:
///
/// * Reuses a fresh in-memory or OS-cached fix (<= 30 s) in 0 ms before
///   requesting a new reading.
/// * Geofenced calls use fused [LocationAccuracy.high] (8 s timeout) and only
///   reuse high-accuracy cached fixes.
/// * Best-effort calls (punch-anywhere tagging) use [LocationAccuracy.medium]
///   (3 s timeout) and never block/fail a punch on denial or timeout.
/// * Location is collected only in the foreground — never in the background.
/// * No fix is ever replaced with (0, 0) or a site coordinate.
class LocationService {
  static const Duration timeout = Duration(seconds: 4);
  static const Duration bestEffortTimeout = Duration(milliseconds: 1500);
  static const Duration maxCachedAge = Duration(seconds: 30);

  Position? _lastFix;
  bool _lastFixHighAccuracy = false;
  bool _askedBestEffortPermission = false;

  void clearCache() {
    _lastFix = null;
    _lastFixHighAccuracy = false;
  }

  bool _isFresh(Position? pos) =>
      pos != null && !gpsFixIsStale(pos.timestamp, DateTime.now().toUtc());

  /// Returns an already-cached fresh fix (<= 30 s old) synchronously in 0 ms,
  /// or null if no fresh fix is currently warmed up.
  Position? get cachedFreshFix => _isFresh(_lastFix) ? _lastFix : null;

  /// Quietly warms up the foreground GPS cache when permission is already
  /// granted. Never shows a permission dialog and never throws.
  Future<void> warmUp() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;
      final permission = await Geolocator.checkPermission();
      if (permission != LocationPermission.always &&
          permission != LocationPermission.whileInUse) {
        return;
      }
      final lastKnown = await Geolocator.getLastKnownPosition();
      if (_isFresh(lastKnown) && !_isFresh(_lastFix)) {
        _lastFix = lastKnown;
        _lastFixHighAccuracy = false;
      }
      final fresh = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 5),
        ),
      );
      _lastFix = fresh;
      _lastFixHighAccuracy = true;
    } catch (_) {
      // Best-effort warm-up only.
    }
  }

  /// Returns a fresh-enough fix, or null when no location is available
  /// (GPS off / denied / timed out). When [bestEffort] is false, throws
  /// [LocationUnavailable] for denied permission so the UI can explain it.
  Future<Position?> currentFix({
    Duration? timeLimit,
    bool bestEffort = false,
  }) async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return null;

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      if (!bestEffort || !_askedBestEffortPermission) {
        if (bestEffort) _askedBestEffortPermission = true;
        permission = await Geolocator.requestPermission();
      }
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      if (bestEffort) return null;
      throw LocationUnavailable(
        permanentlyDenied: permission == LocationPermission.deniedForever,
      );
    }

    // 1. Instant in-memory fix (0 ms).
    if (_isFresh(_lastFix) && (bestEffort || _lastFixHighAccuracy)) {
      return _lastFix;
    }

    // 2. Fast OS last-known fix (~1–5 ms). For geofenced sites only reuse it
    // if accuracy is already reasonable (<= 100 m). Never overwrite a fresh
    // high-accuracy cached fix with a coarse best-effort fix.
    try {
      final lastKnown = await Geolocator.getLastKnownPosition();
      if (_isFresh(lastKnown) &&
          (bestEffort || (lastKnown!.accuracy <= 100))) {
        final shouldCache = !_isFresh(_lastFix) ||
            !_lastFixHighAccuracy ||
            lastKnown!.accuracy <= 100;
        if (shouldCache) {
          _lastFix = lastKnown;
          _lastFixHighAccuracy = !bestEffort && lastKnown!.accuracy <= 100;
        }
        return lastKnown;
      }
    } catch (_) {
      // Ignore and fall back to getCurrentPosition.
    }

    // 3. Fresh fused reading with a short timeout.
    try {
      final position = await Geolocator.getCurrentPosition(
        locationSettings: LocationSettings(
          accuracy: bestEffort ? LocationAccuracy.medium : LocationAccuracy.high,
          timeLimit: timeLimit ?? (bestEffort ? bestEffortTimeout : timeout),
        ),
      );
      if (!_isFresh(position)) {
        return null;
      }
      _lastFix = position;
      _lastFixHighAccuracy = !bestEffort;
      return position;
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }
}

class LocationUnavailable implements Exception {
  const LocationUnavailable({required this.permanentlyDenied});
  final bool permanentlyDenied;
}
