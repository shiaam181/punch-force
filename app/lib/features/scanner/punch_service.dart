import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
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

  static const Duration bestEffortGpsTimeout = Duration(milliseconds: 1500);
  static const Duration settingsCacheTtl = Duration(minutes: 5);
  static const Duration settingsBackgroundRefreshAge = Duration(minutes: 1);

  bool _inFlight = false;
  bool get isBusy => _inFlight;

  // Set to false by default as the backend uses the standard lookup_qr + record_punch 2-step flow.
  bool? _scanAndPunchAvailable = false;

  Set<String> _activeProjectIds = const <String>{};
  final Map<String, bool> _gpsTaggingCache = <String, bool>{};
  final Map<String, DateTime> _gpsTaggingCachedAt = <String, DateTime>{};
  final Map<String, DateTime> _lastClockInByEmployee = <String, DateTime>{};

  /// Quietly warms up foreground GPS when permission is already granted so
  /// scans can reuse a fresh fix in 0 ms. Never prompts or throws.
  Future<void> warmUpLocation() => _location.warmUp();

  /// Sets the operator's active project IDs (used to resolve `project_settings`
  /// when `lookup_qr` does not include `project_id`), pruning cached settings
  /// for projects no longer active.
  void setActiveProjectIds(Set<String> projectIds) {
    _activeProjectIds = Set<String>.unmodifiable(projectIds);
    _gpsTaggingCache.removeWhere((id, _) => !_activeProjectIds.contains(id));
    _gpsTaggingCachedAt.removeWhere((id, _) => !_activeProjectIds.contains(id));
  }

  /// Prefetches and caches `gps_location_tagging` from `project_settings`
  /// for the active project(s). Never throws or blocks login.
  Future<void> prefetchGpsLocationTagging() async {
    final ids = List<String>.from(_activeProjectIds);
    for (final projectId in ids) {
      await _refreshGpsLocationTagging(projectId);
    }
  }

  Future<bool> _refreshGpsLocationTagging(String projectId) async {
    final fallback = _gpsTaggingCache[projectId] ?? true;
    final enabled = await _api.gpsLocationTaggingEnabled(
      projectId,
      fallback: fallback,
    );
    if (_activeProjectIds.contains(projectId) || _activeProjectIds.isEmpty) {
      _gpsTaggingCache[projectId] = enabled;
      _gpsTaggingCachedAt[projectId] = DateTime.now().toUtc();
    }
    return enabled;
  }

  /// Returns cached `gps_location_tagging` immediately when fresh (< 5 min),
  /// refreshing in the background after 1 min so scans don't block on an
  /// extra network round-trip.
  Future<bool> _resolveGpsLocationTagging(String projectId) async {
    final cached = _gpsTaggingCache[projectId];
    final cachedAt = _gpsTaggingCachedAt[projectId];
    if (cached != null && cachedAt != null) {
      final age = DateTime.now().toUtc().difference(cachedAt);
      if (age < settingsCacheTtl) {
        if (age >= settingsBackgroundRefreshAge) {
          unawaited(_refreshGpsLocationTagging(projectId));
        }
        return cached;
      }
    }
    return _refreshGpsLocationTagging(projectId);
  }

  /// Full scan flow for one accepted QR token. Returns the lookup +
  /// punch result on success. Throws [LookupFailure] / [PunchFailure]
  /// for business failures, [ApiException] for transport/auth problems,
  /// and [UncertainPunch] when the write may have landed — the UI offers
  /// "Retry same punch", which calls [retryPending] with the frozen key.
  Future<PunchOutcome> punch(
    String token, {
    void Function(String status)? onStatus,
  }) async {
    if (_inFlight) {
      throw const ApiException('A punch is already in progress.');
    }
    _inFlight = true;
    final sw = Stopwatch()..start();
    try {
      onStatus?.call('Checking card…');

      // Kick off best-effort GPS in parallel with lookup_qr when the active
      // project has tagging enabled (or not yet loaded as false) so scans
      // don't pay sequential GPS + network latency.
      final activeSingleProject =
          _activeProjectIds.length == 1 ? _activeProjectIds.first : null;
      final cachedTagging = activeSingleProject != null
          ? _gpsTaggingCache[activeSingleProject]
          : null;
      final syncFix = cachedTagging != false ? _location.cachedFreshFix : null;
      Future<Position?>? parallelBestEffortGps;
      if (cachedTagging != false && syncFix == null) {
        parallelBestEffortGps = _location
            .currentFix(
              timeLimit: bestEffortGpsTimeout,
              bestEffort: true,
            )
            .catchError((_) => null);
      }

      final idempotencyKey = _uuid.v4();

      // Fast path: try the single-round-trip `scan_and_punch` RPC first when
      // available (or not yet probed). NEVER block the HTTP call waiting for
      // GPS — send any already-warmed fix in 0 ms (geofenced sites retry with
      // high-accuracy GPS automatically if the server answers gps_required).
      if (_scanAndPunchAvailable != false) {
        try {
          double? fastLat;
          double? fastLng;
          double? fastAcc;
          if (syncFix != null &&
              validCoordinates(
                syncFix.latitude,
                syncFix.longitude,
                syncFix.accuracy,
              )) {
            fastLat = syncFix.latitude;
            fastLng = syncFix.longitude;
            fastAcc = syncFix.accuracy;
          }

          final combined = await _submitScanAndPunch(
            token: token,
            idempotencyKey: idempotencyKey,
            lat: fastLat,
            lng: fastLng,
            acc: fastAcc,
            onStatus: onStatus,
          );
          _scanAndPunchAvailable = true;
          await _pendingStore.clear();
          final clockInAt = _recordAndResolveClockIn(
            combined.type,
            combined.lookup,
            combined.result,
          );
          debugPrint(
            '[PERF] scan_and_punch TOTAL=${sw.elapsedMilliseconds}ms (hasGps=${fastLat != null})',
          );
          return PunchOutcome(
            lookup: combined.lookup,
            result: combined.result,
            clockInAt: clockInAt,
          );
        } on ScanAndPunchUnavailable {
          _scanAndPunchAvailable = false;
          debugPrint(
            '[PERF] scan_and_punch unavailable at ${sw.elapsedMilliseconds}ms; falling back to 2-step',
          );
          // Fall through seamlessly to lookup_qr + record_punch.
        } on ApiException catch (e) {
          // If scan_and_punch fails with a non-auth, non-uncertain backend
          // error (e.g. schema/overload mismatch), fall back safely to the
          // proven 2-step lookup_qr + record_punch RPCs.
          if (e.isAuth || e.isUncertain) rethrow;
          _scanAndPunchAvailable = false;
          debugPrint(
            '[PERF] scan_and_punch error at ${sw.elapsedMilliseconds}ms; falling back to 2-step',
          );
        }
      }

      // Standard two-step flow: lookup_qr -> record_punch.
      final lookupSw = Stopwatch()..start();
      final lookup = await _api.lookupQr(token);
      final lookupMs = lookupSw.elapsedMilliseconds;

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

      final gpsSw = Stopwatch()..start();
      double? lat;
      double? lng;
      double? acc;
      if (shouldFetchGps(
        gpsPolicy: lookup.gpsPolicy,
        gpsLocationTagging: gpsLocationTagging,
      )) {
        if (geofenceRequired) {
          onStatus?.call('Getting location…');
          final fix = await _location.currentFix();
          if (fix != null) {
            lat = fix.latitude;
            lng = fix.longitude;
            acc = fix.accuracy;
          }
          // fix == null → send nulls; the server decides (gps_required
          // when site coordinates are configured, accepted otherwise).
          // Never substitute (0, 0) or a site coordinate.
          if (!validCoordinates(lat, lng, acc)) {
            throw const ApiException(
              'Location reading was invalid. Please try again.',
            );
          }
        } else {
          // Best-effort GPS tagging on punch-anywhere site: reuse the warmed
          // fix (0 ms) or the parallel fix started alongside lookup_qr; never
          // block on denial/timeout.
          try {
            final fix = syncFix ??
                await (parallelBestEffortGps ??
                    _location.currentFix(
                      timeLimit: bestEffortGpsTimeout,
                      bestEffort: true,
                    ));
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
        }
      }
      final gpsMs = gpsSw.elapsedMilliseconds;

      onStatus?.call('Saving punch…');

      // Freeze one logical punch: fresh UUID, never reused across scans.
      final pending = PendingPunch(
        token: token,
        type: type,
        idempotencyKey: idempotencyKey,
        lat: lat,
        lng: lng,
        acc: acc,
      );
      final saveSw = Stopwatch()..start();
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
      final saveMs = saveSw.elapsedMilliseconds;

      final recordSw = Stopwatch()..start();
      final result = await _submitWithUncertainHandling(pending);
      final recordMs = recordSw.elapsedMilliseconds;
      await _pendingStore.clear();
      final clockInAt = _recordAndResolveClockIn(type, lookup, result);
      debugPrint(
        '[PERF] 2-step lookup=${lookupMs}ms gps=${gpsMs}ms save=${saveMs}ms record=${recordMs}ms TOTAL=${sw.elapsedMilliseconds}ms (hasGps=${lat != null})',
      );
      return PunchOutcome(lookup: lookup, result: result, clockInAt: clockInAt);
    } finally {
      _inFlight = false;
    }
  }

  Future<ScanAndPunchResult> _submitScanAndPunch({
    required String token,
    required String idempotencyKey,
    required double? lat,
    required double? lng,
    required double? acc,
    void Function(String status)? onStatus,
  }) async {
    Future<ScanAndPunchResult> attempt(
      double? aLat,
      double? aLng,
      double? aAcc,
    ) async {
      final pending = PendingScanAndPunch(
        token: token,
        idempotencyKey: idempotencyKey,
        lat: aLat,
        lng: aLng,
        acc: aAcc,
      );
      await _pendingStore.save(jsonEncode({
        'mode': 'scan_and_punch',
        'token': pending.token,
        'idem': pending.idempotencyKey,
        'lat': pending.lat,
        'lng': pending.lng,
        'acc': pending.acc,
      }));
      try {
        return await _api.scanAndPunch(pending);
      } on ScanAndPunchUnavailable {
        await _pendingStore.clear();
        rethrow;
      } on ApiException catch (e) {
        if (e.isUncertain) {
          throw UncertainPunch(e.message);
        }
        await _pendingStore.clear();
        rethrow;
      } on PunchFailure {
        await _pendingStore.clear();
        rethrow;
      }
    }

    try {
      return await attempt(lat, lng, acc);
    } on PunchFailure catch (e) {
      // If a geofenced site rejected missing GPS on the fast path, acquire
      // a high-accuracy fix and retry once with the same idempotency key.
      if (e.error == PunchError.gpsRequired && lat == null && lng == null) {
        onStatus?.call('Getting location…');
        final fix = await _location.currentFix();
        if (fix != null &&
            validCoordinates(fix.latitude, fix.longitude, fix.accuracy)) {
          onStatus?.call('Saving punch…');
          return attempt(fix.latitude, fix.longitude, fix.accuracy);
        }
      }
      rethrow;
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
  /// cached GPS fix, RPC capability probe, and any pending uncertain punch.
  Future<void> clearSessionCache() async {
    _scanAndPunchAvailable = null;
    _activeProjectIds = const <String>{};
    _gpsTaggingCache.clear();
    _gpsTaggingCachedAt.clear();
    _lastClockInByEmployee.clear();
    _location.clearCache();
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
      final Map<String, dynamic> decoded;
      try {
        final rawDecoded = jsonDecode(stored);
        if (rawDecoded is! Map<String, dynamic>) {
          throw const FormatException('Pending punch is not an object.');
        }
        decoded = rawDecoded;
      } catch (_) {
        await _pendingStore.clear();
        throw const ApiException(
          'Saved pending punch was corrupted. Please scan again.',
        );
      }

      if (decoded['mode'] == 'scan_and_punch') {
        final PendingScanAndPunch pendingCombined;
        try {
          final token = decoded['token'];
          final idem = decoded['idem'];
          if (token is! String ||
              token.isEmpty ||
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
          pendingCombined = PendingScanAndPunch(
            token: token,
            idempotencyKey: idem,
            lat: lat,
            lng: lng,
            acc: acc,
          );
        } catch (_) {
          await _pendingStore.clear();
          throw const ApiException(
            'Saved pending punch was corrupted. Please scan again.',
          );
        }
        try {
          final combined = await _api.scanAndPunch(pendingCombined);
          await _pendingStore.clear();
          final clockInAt = _recordAndResolveClockIn(
            combined.type,
            combined.lookup,
            combined.result,
          );
          return PunchOutcome(
            lookup: combined.lookup,
            result: combined.result,
            clockInAt: clockInAt,
          );
        } on ApiException catch (e) {
          if (e.isUncertain) {
            throw UncertainPunch(e.message);
          }
          rethrow;
        }
      }

      final PendingPunch pending;
      final LookupResult lookup;
      try {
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
