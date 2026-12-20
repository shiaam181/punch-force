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
  const PunchOutcome({
    required this.lookup,
    required this.result,
    this.clockInAt,
  });
  final LookupResult lookup;
  final PunchResult result;
  final DateTime? clockInAt;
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

  static const Duration bestEffortGpsTimeout = Duration(seconds: 5);

  bool _inFlight = false;
  bool get isBusy => _inFlight;

  Set<String> _activeProjectIds = const <String>{};
  final Map<String, bool> _gpsTaggingCache = <String, bool>{};
  final Map<String, DateTime> _lastClockInByEmployee = <String, DateTime>{};

  /// Sets the operator's active project IDs (used to resolve `project_settings`
  /// when `lookup_qr` does not include `project_id`), pruning cached settings
  /// for projects no longer active.
  void setActiveProjectIds(Set<String> projectIds) {
    _activeProjectIds = Set<String>.unmodifiable(projectIds);
    _gpsTaggingCache.removeWhere((id, _) => !_activeProjectIds.contains(id));
  }

  /// Prefetches and caches `gps_location_tagging` from `project_settings`
  /// for the active project(s). Never throws or blocks login.
  Future<void> prefetchGpsLocationTagging() async {
    final ids = List<String>.from(_activeProjectIds);
    for (final projectId in ids) {
      await _resolveGpsLocationTagging(projectId);
    }
  }

  Future<bool> _resolveGpsLocationTagging(String projectId) async {
    final fallback = _gpsTaggingCache[projectId] ?? true;
    final enabled = await _api.gpsLocationTaggingEnabled(
      projectId,
      fallback: fallback,
    );
    if (_activeProjectIds.contains(projectId) || _activeProjectIds.isEmpty) {
      _gpsTaggingCache[projectId] = enabled;
    }
    return enabled;
  }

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

      // Geofenced sites always fetch GPS (enforced by server).
      // Punch-anywhere sites read `gps_location_tagging` (default true) from
      // `project_settings` for the active `project_id`:
      //   * true  -> best-effort GPS (never blocks the punch on failure/denial)
      //   * false -> skip fetching GPS coordinates
      final geofenceRequired = gpsRequiredForPolicy(lookup.gpsPolicy);
      final String? resolvedProjectId =
          (lookup.projectId != null && lookup.projectId!.isNotEmpty)
              ? lookup.projectId
              : (_activeProjectIds.length == 1
                  ? _activeProjectIds.first
                  : null);
      final gpsLocationTagging = geofenceRequired
          ? true
          : (resolvedProjectId != null
              ? await _resolveGpsLocationTagging(resolvedProjectId)
              : true);

      double? lat;
      double? lng;
      double? acc;
      if (shouldFetchGps(
        gpsPolicy: lookup.gpsPolicy,
        gpsLocationTagging: gpsLocationTagging,
      )) {
        if (geofenceRequired) {
          final fix = await _location.currentFix();
          if (fix != null) {
            lat = fix.latitude;
            lng = fix.longitude;
            acc = fix.accuracy;
          }
          debugPrint(
            'GPS acquired: hasFix=${fix != null}, policy=${lookup.gpsPolicy}',
          );
          // fix == null → send nulls; the server decides (gps_required
          // when site coordinates are configured, accepted otherwise).
          // Never substitute (0, 0) or a site coordinate.
          if (!validCoordinates(lat, lng, acc)) {
            throw const ApiException(
              'Location reading was invalid. Please try again.',
            );
          }
        } else {
          // Best-effort GPS tagging on punch-anywhere site: never block the
          // punch if GPS fails, times out, or permission is denied.
          try {
            final fix = await _location.currentFix(
              timeLimit: bestEffortGpsTimeout,
            );
            if (fix != null &&
                validCoordinates(fix.latitude, fix.longitude, fix.accuracy)) {
              lat = fix.latitude;
              lng = fix.longitude;
              acc = fix.accuracy;
            }
          } catch (_) {
            lat = null;
            lng = null;
            acc = null;
          }
          debugPrint(
            'Best-effort GPS tag: hasFix=${lat != null}, tagging=$gpsLocationTagging',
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
        // Display-only fields (never sent on the wire) so a same-key retry
        // can show the right employee name/ID/direction even on a minimal
        // duplicate:true response.
        'employee_id': lookup.employeeId,
        'employee_code': lookup.employeeCode,
        'full_name': lookup.fullName,
        'state': lookup.state,
        'site_name': lookup.siteName,
        'clock_in_at': lookup.clockInAt?.toIso8601String(),
      }));

      final result = await _submitWithUncertainHandling(pending);
      await _pendingStore.clear();
      final clockInAt = _recordAndResolveClockIn(type, lookup, result);
      return PunchOutcome(lookup: lookup, result: result, clockInAt: clockInAt);
    } finally {
      _inFlight = false;
    }
  }

  DateTime? _recordAndResolveClockIn(
    PunchType type,
    LookupResult lookup,
    PunchResult result,
  ) {
    if (type == PunchType.clockIn) {
      if (lookup.employeeId.isNotEmpty) {
        _lastClockInByEmployee[lookup.employeeId] = result.occurredAt;
      }
      return null;
    }
    final resolved = result.clockInAt ??
        lookup.clockInAt ??
        (lookup.employeeId.isNotEmpty
            ? _lastClockInByEmployee[lookup.employeeId]
            : null);
    if (lookup.employeeId.isNotEmpty) {
      _lastClockInByEmployee.remove(lookup.employeeId);
    }
    return resolved;
  }

  /// Discard any stored pending uncertain punch (e.g., on explicit cancel).
  Future<void> clearPending() => _pendingStore.clear();

  /// Clears cached project settings, active project IDs, last clock-in times,
  /// and any pending uncertain punch on sign-out or account change.
  Future<void> clearSessionCache() async {
    _activeProjectIds = const <String>{};
    _gpsTaggingCache.clear();
    _lastClockInByEmployee.clear();
    await _pendingStore.clear();
  }

  /// Retry the stored uncertain punch with the SAME uuid/token/type/
  /// payload. Returns the lookup display info + result; a duplicate success
  /// returns the original event. Throws [UncertainPunch] again if delivery
  /// is still uncertain, or [PunchFailure] for a definitive business failure.
  Future<PunchOutcome> retryPending() async {
    if (_inFlight) {
      throw const ApiException('A punch is already in progress.');
    }
    _inFlight = true;
    try {
      final stored = await _pendingStore.read();
      if (stored == null) {
        throw const ApiException('No pending punch to retry.');
      }
      final PendingPunch pending;
      final LookupResult lookup;
      try {
        final decoded = jsonDecode(stored);
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('Pending punch is not an object.');
        }
        final token = decoded['token'];
        final typeWire = decoded['type'];
        final idem = decoded['idem'];
        if (token is! String ||
            token.isEmpty ||
            (typeWire != 'clock_in' && typeWire != 'clock_out') ||
            idem is! String ||
            idem.isEmpty) {
          throw const FormatException('Pending punch is missing fields.');
        }
        final lat = (decoded['lat'] as num?)?.toDouble();
        final lng = (decoded['lng'] as num?)?.toDouble();
        final acc = (decoded['acc'] as num?)?.toDouble();
        if (!validCoordinates(lat, lng, acc)) {
          throw const FormatException('Pending punch has invalid coordinates.');
        }
        final type = typeWire == 'clock_out'
            ? PunchType.clockOut
            : PunchType.clockIn;
        pending = PendingPunch(
          token: token,
          type: type,
          idempotencyKey: idem,
          lat: lat,
          lng: lng,
          acc: acc,
        );
        final savedState = decoded['state'] is String
            ? decoded['state'] as String
            : (type == PunchType.clockOut ? 'clocked_in' : 'not_clocked_in');
        lookup = LookupResult(
          employeeId: decoded['employee_id'] is String
              ? decoded['employee_id'] as String
              : '',
          employeeCode: decoded['employee_code'] is String
              ? decoded['employee_code'] as String
              : '-',
          fullName: decoded['full_name'] is String
              ? decoded['full_name'] as String
              : 'Employee',
          state: savedState,
          siteName: decoded['site_name'] is String
              ? decoded['site_name'] as String
              : null,
          clockInAt: decoded['clock_in_at'] is String
              ? DateTime.tryParse(decoded['clock_in_at'] as String)
              : null,
        );
      } catch (_) {
        await _pendingStore.clear();
        throw const ApiException(
          'Saved pending punch was corrupted. Please scan again.',
        );
      }
      final result = await _submitWithUncertainHandling(pending);
      await _pendingStore.clear();
      final resolvedLookup = (result.fullName != null &&
              result.fullName!.isNotEmpty &&
              lookup.fullName == 'Employee')
          ? LookupResult(
              employeeId: lookup.employeeId,
              employeeCode: lookup.employeeCode,
              fullName: result.fullName!,
              state: lookup.state,
              siteName: lookup.siteName,
              clockInAt: lookup.clockInAt,
            )
          : lookup;
      final clockInAt = _recordAndResolveClockIn(
        pending.type,
        resolvedLookup,
        result,
      );
      return PunchOutcome(
        lookup: resolvedLookup,
        result: result,
        clockInAt: clockInAt,
      );
    } finally {
      _inFlight = false;
    }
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
