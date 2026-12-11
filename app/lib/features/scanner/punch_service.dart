import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../core/punch_logic.dart';
import '../../core/secure_storage.dart';
import 'location_service.dart';
import 'scanner_api.dart';

/// Outcome of one complete scan: the lookup display info plus the punch
/// result. The display name/code come from the lookup — a duplicate punch
/// success has fewer fields and must not be asked to supply them.
class PunchOutcome {
  const PunchOutcome({required this.lookup, required this.result});
  final LookupResult lookup;
  final PunchResult result;
}

/// The punch lifecycle (handoff §7) — the heart of the scanner.
///
/// 1. Pause QR detection as soon as a token is accepted (the UI does this
///    via [isBusy]); only one in-flight punch per scanner instance.
/// 2. Lookup, then acquire GPS when the policy requires it, then create
///    ONE UUID and freeze the request payload.
/// 3. Submit and show success ONLY after a valid `ok:true` response with
///    event id + server timestamp.
/// 4. If delivery is uncertain (timeout / connection loss / malformed
///    response), retain the SAME uuid/token/type/payload and retry that
///    write. Never perform a fresh toggle decision for an uncertain write.
/// 5. An already-committed retry returns the original event with
///    `duplicate:true` — no second punch.
/// 6. A genuinely new scan uses a new UUID.
/// 7. Recovery stops on sign-out / account change; a pending request is
///    never replayed as another user.
///
/// The website's current scanner generates a new UUID inside each scan
/// handler and does not retain an uncertain key across a manual rescan.
/// This client deliberately does NOT copy that limitation.
class PunchService {
  PunchService({
    required ScannerApi api,
    required LocationService location,
    required PendingPunchStore pendingStore,
    Uuid? uuid,
  })  : _api = api,
        _location = location,
        _pendingStore = pendingStore,
        _uuid = uuid ?? const Uuid();

  final ScannerApi _api;
  ScannerApi get api => _api;
  final LocationService _location;
  final PendingPunchStore _pendingStore;
  final Uuid _uuid;

  bool _inFlight = false;
  bool get isBusy => _inFlight;

  /// Full scan flow for one accepted QR token. Returns the lookup +
  /// punch result on success. Throws [LookupFailure] / [PunchFailure]
  /// for business failures, [ApiException] for transport/auth problems,
  /// and [UncertainPunch] when the write may have landed — the UI offers
  /// "Retry same punch", which calls [retryPending] with the frozen key.
  Future<PunchOutcome> punch(String token) async {
    if (_inFlight) {
      throw const ApiException('A punch is already in progress.');
    }
    _inFlight = true;
    try {
      // Lookup first — a successful lookup writes nothing and does not
      // guarantee the later punch will succeed.
      final lookup = await _api.lookupQr(token);

      // Toggle from the lookup state. Unknown/missing state → null →
      // stop here, do not guess (see punch_logic.dart).
      final type = punchTypeForState(lookup.state);
      if (type == null) {
        throw const ApiException(
          'Could not read the current attendance state. Please scan again.',
        );
      }

      // GPS only when the policy requires it.
      double? lat;
      double? lng;
      double? acc;
      if (gpsRequiredForPolicy(lookup.gpsPolicy)) {
        final fix = await _location.currentFix();
        if (fix != null) {
          lat = fix.latitude;
          lng = fix.longitude;
          acc = fix.accuracy;
        }
        debugPrint(
          'GPS Fix: lat=$lat, lng=$lng, acc=$acc, site=${lookup.siteName}, policy=${lookup.gpsPolicy}',
        );
        // fix == null → send nulls; the server decides (gps_required
        // when site coordinates are configured, accepted otherwise).
        // Never substitute (0, 0) or a site coordinate.
        if (!validCoordinates(lat, lng, acc)) {
          throw const ApiException(
            'Location reading was invalid. Please try again.',
          );
        }
      }

      // Freeze one logical punch: fresh UUID, never reused across scans.
      final pending = PendingPunch(
        token: token,
        type: type,
        idempotencyKey: _uuid.v4(),
        lat: lat,
        lng: lng,
        acc: acc,
      );
      await _pendingStore.save(jsonEncode({
        'token': pending.token,
        'type': pending.type.wire,
        'idem': pending.idempotencyKey,
        'lat': pending.lat,
        'lng': pending.lng,
        'acc': pending.acc,
      }));

      final result = await _submitWithUncertainHandling(pending);
      await _pendingStore.clear();
      return PunchOutcome(lookup: lookup, result: result);
    } finally {
      _inFlight = false;
    }
  }

  /// Retry the stored uncertain punch with the SAME uuid/token/type/
  /// payload. Returns the result; a duplicate success returns the
  /// original event. Throws [UncertainPunch] again if delivery is still
  /// uncertain, or [PunchFailure] for a definitive business failure.
  Future<PunchResult> retryPending() async {
    final stored = await _pendingStore.read();
    if (stored == null) {
      throw const ApiException('No pending punch to retry.');
    }
    final map = jsonDecode(stored) as Map<String, dynamic>;
    final pending = PendingPunch(
      token: map['token'] as String,
      type: (map['type'] as String) == 'clock_out'
          ? PunchType.clockOut
          : PunchType.clockIn,
      idempotencyKey: map['idem'] as String,
      lat: (map['lat'] as num?)?.toDouble(),
      lng: (map['lng'] as num?)?.toDouble(),
      acc: (map['acc'] as num?)?.toDouble(),
    );
    final result = await _submitWithUncertainHandling(pending);
    await _pendingStore.clear();
    return result;
  }

  Future<PunchResult> _submitWithUncertainHandling(
    PendingPunch pending,
  ) async {
    try {
      return await _api.recordPunch(pending);
    } on ApiException catch (e) {
      if (e.isUncertain) {
        // Keep the pending punch stored — the UI offers a same-key retry.
        throw UncertainPunch(e.message);
      }
      rethrow;
    }
  }
}

/// Delivery of the punch is uncertain: it may have been recorded.
/// Do NOT start a fresh scan/toggle — retry the same pending punch.
class UncertainPunch implements Exception {
  const UncertainPunch(this.message);
  final String message;
}
