import 'dart:async';

import 'package:geolocator/geolocator.dart';

import '../../core/punch_logic.dart';

/// Foreground-only GPS for a punch, matching the website's acquisition
/// settings in the handoff: high accuracy, 15-second timeout, maximum
/// accepted cached age 30 seconds.
///
/// * Location is collected during the scan only when the lookup
///   `gps_policy` requires it — never in the background.
/// * No fix is ever replaced with (0, 0) or a site coordinate.
/// * Denied / disabled / timeout → the caller explains how to enable it
///   and offers Retry; when GPS is off, null location values are sent.
/// * Device GPS is not proof against spoofing; no attestation, selfie
///   verification or anti-mock-location validation is implemented by
///   these RPCs — the UI must not claim otherwise.
class LocationService {
  static const Duration timeout = Duration(seconds: 15);
  static const Duration maxCachedAge = Duration(seconds: 30);

  /// Returns a fresh-enough fix, or null when no location is available
  /// (GPS off / denied / timed out). Throws [LocationUnavailable] only
  /// for a permission state the UI should explain; a timeout also
  /// returns null so the caller can offer Retry.
  Future<Position?> currentFix({Duration? timeLimit}) async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return null;

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      throw LocationUnavailable(
        permanentlyDenied: permission == LocationPermission.deniedForever,
      );
    }

    try {
      final position = await Geolocator.getCurrentPosition(
        locationSettings: LocationSettings(
          accuracy: LocationAccuracy.best,
          timeLimit: timeLimit ?? timeout,
        ),
      );
      // Reject a stale cached fix (older than 30 s).
      if (gpsFixIsStale(position.timestamp, DateTime.now().toUtc())) {
        return null;
      }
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
