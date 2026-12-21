import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:punch_force/core/punch_logic.dart';
import 'package:punch_force/core/secure_storage.dart';
import 'package:punch_force/features/scanner/location_service.dart';
import 'package:punch_force/features/scanner/punch_service.dart';
import 'package:punch_force/features/scanner/scanner_api.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _InMemoryPendingStore extends PendingPunchStore {
  String? value;
  int saveCalls = 0;
  int clearCalls = 0;

  @override
  Future<void> save(String encodedPendingPunch) async {
    saveCalls++;
    value = encodedPendingPunch;
  }

  @override
  Future<String?> read() async => value;

  @override
  Future<void> clear() async {
    clearCalls++;
    value = null;
  }
}

class _FakeLocationService extends LocationService {
  _FakeLocationService();

  Position? nextFix;
  Object? nextError;
  int currentFixCalls = 0;
  int warmUpCalls = 0;
  int clearCacheCalls = 0;
  List<bool> bestEffortArgs = [];

  @override
  Position? get cachedFreshFix => nextError == null ? nextFix : null;

  @override
  void clearCache() {
    clearCacheCalls++;
  }

  @override
  Future<void> warmUp() async {
    warmUpCalls++;
  }

  @override
  Future<Position?> currentFix({
    Duration? timeLimit,
    bool bestEffort = false,
  }) async {
    currentFixCalls++;
    bestEffortArgs.add(bestEffort);
    if (nextError != null) {
      final err = nextError!;
      if (bestEffort && err is LocationUnavailable) {
        return null;
      }
      throw err;
    }
    return nextFix;
  }
}

Position _makePos(double lat, double lng, double acc) => Position(
      latitude: lat,
      longitude: lng,
      timestamp: DateTime.now().toUtc(),
      accuracy: acc,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

class _FakeScannerApi extends ScannerApi {
  _FakeScannerApi()
      : super(
          SupabaseClient(
            'https://example.supabase.co',
            'sb_publishable_test',
          ),
        );

  int lookupCalls = 0;
  int recordCalls = 0;
  int scanAndPunchCalls = 0;
  int settingsCalls = 0;

  LookupResult? nextLookup;
  Object? nextLookupError;

  PunchResult? nextRecord;
  Object? nextRecordError;
  List<PendingPunch> recordedPayloads = [];

  ScanAndPunchResult? nextCombined;
  Object? nextCombinedError;
  List<PendingScanAndPunch> combinedPayloads = [];
  bool gpsTaggingValue = true;
  Object? nextSettingsError;

  @override
  Future<bool> gpsLocationTaggingEnabled(
    String projectId, {
    bool fallback = true,
  }) async {
    settingsCalls++;
    if (nextSettingsError != null) {
      return fallback;
    }
    return gpsTaggingValue;
  }

  @override
  Future<LookupResult> lookupQr(String token) async {
    lookupCalls++;
    if (nextLookupError != null) throw nextLookupError!;
    return nextLookup!;
  }

  @override
  Future<PunchResult> recordPunch(PendingPunch pending) async {
    recordCalls++;
    recordedPayloads.add(pending);
    if (nextRecordError != null) throw nextRecordError!;
    return nextRecord!;
  }

  @override
  Future<ScanAndPunchResult> scanAndPunch(PendingScanAndPunch pending) async {
    scanAndPunchCalls++;
    combinedPayloads.add(pending);
    if (nextCombinedError != null) throw nextCombinedError!;
    return nextCombined!;
  }
}

void main() {
  late _FakeScannerApi api;
  late _FakeLocationService location;
  late _InMemoryPendingStore store;
  late PunchService service;

  setUp(() {
    api = _FakeScannerApi();
    location = _FakeLocationService();
    store = _InMemoryPendingStore();
    service = PunchService(api: api, location: location, pendingStore: store);
    service.setActiveProjectIds({'proj-1'});
  });

  test('scan_and_punch fast path succeeds in 1 round-trip (no lookup/record)', () async {
    location.nextFix = _makePos(24.71, 46.67, 15);
    api.nextCombined = ScanAndPunchResult(
      type: PunchType.clockIn,
      lookup: const LookupResult(
        employeeId: 'e1',
        employeeCode: 'DYA-001',
        fullName: 'Ali Test',
        state: 'not_clocked_in',
      ),
      result: PunchResult(
        eventId: 'ev-1',
        occurredAt: DateTime.utc(2026, 12, 21, 5, 0),
      ),
    );

    final out = await service.punch('EMP1:abc');
    expect(api.scanAndPunchCalls, 1);
    expect(api.lookupCalls, 0);
    expect(api.recordCalls, 0);
    expect(out.lookup.fullName, 'Ali Test');
    expect(out.clockInAt, isNull);
    expect(api.combinedPayloads.single.lat, 24.71);
    expect(store.value, isNull);
  });

  test('scan_and_punch unavailable falls back seamlessly and remembers for next scan', () async {
    api.nextCombinedError = const ScanAndPunchUnavailable();
    api.gpsTaggingValue = true;
    location.nextFix = _makePos(24.7, 46.6, 20);
    api.nextLookup = const LookupResult(
      employeeId: 'e1',
      employeeCode: 'DYA-001',
      fullName: 'Ali Test',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-in',
      occurredAt: DateTime.utc(2026, 12, 21, 5, 0),
    );

    final inOut = await service.punch('EMP1:abc');
    expect(api.scanAndPunchCalls, 1);
    expect(api.lookupCalls, 1);
    expect(api.recordCalls, 1);
    expect(api.recordedPayloads.single.toWireJson()['_override'], isFalse);
    expect(inOut.result.eventId, 'ev-in');

    // Second scan skips probing scan_and_punch AND reuses TTL-cached settings.
    api.nextLookup = const LookupResult(
      employeeId: 'e1',
      employeeCode: 'DYA-001',
      fullName: 'Ali Test',
      state: 'clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-out',
      occurredAt: DateTime.utc(2026, 12, 21, 13, 30),
    );
    final outOut = await service.punch('EMP1:abc');
    expect(api.scanAndPunchCalls, 1); // NOT probed again!
    expect(api.settingsCalls, 1); // TTL cache hit!
    expect(outOut.clockInAt, DateTime.utc(2026, 12, 21, 5, 0));
    expect(
      formatWorkedHours(outOut.clockInAt!, outOut.result.occurredAt),
      '8.5',
    );
  });

  test('scan_and_punch non-auth/non-uncertain ApiException (e.g. PGRST203) falls back to 2-step', () async {
    api.nextCombinedError = const ApiException('Request failed (PGRST203).');
    api.nextLookup = const LookupResult(
      employeeId: 'e9',
      employeeCode: 'DYA-009',
      fullName: 'Fallback User',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-fb',
      occurredAt: DateTime.utc(2026, 12, 21, 13, 0),
    );

    final out = await service.punch('EMP1:fb');
    expect(api.scanAndPunchCalls, 1);
    expect(api.lookupCalls, 1);
    expect(api.recordCalls, 1);
    expect(out.lookup.fullName, 'Fallback User');
  });

  test('offline scan_and_punch throws UncertainPunch and retries exact same _idem', () async {
    api.nextCombinedError = const ApiException('offline', isUncertain: true);

    await expectLater(
      service.punch('EMP1:netdrop'),
      throwsA(isA<UncertainPunch>()),
    );
    expect(store.value, isNotNull);
    final firstIdem = api.combinedPayloads.single.idempotencyKey;

    // Network comes back — duplicate retry returns minimal payload.
    api.nextCombinedError = null;
    api.nextCombined = ScanAndPunchResult(
      type: PunchType.clockIn,
      lookup: const LookupResult(
        employeeId: 'e2',
        employeeCode: 'DYA-002',
        fullName: 'Sara',
        state: 'not_clocked_in',
      ),
      result: PunchResult(
        eventId: 'ev-retry',
        occurredAt: DateTime.utc(2026, 12, 21, 6, 0),
        duplicate: true,
      ),
    );

    final retried = await service.retryPending();
    expect(api.combinedPayloads.length, 2);
    expect(api.combinedPayloads.last.idempotencyKey, firstIdem);
    expect(retried.result.duplicate, isTrue);
    expect(store.value, isNull);
  });

  test('offline record_punch retry keeps original lookup name and same _idem', () async {
    api.nextCombinedError = const ScanAndPunchUnavailable();
    api.nextLookup = const LookupResult(
      employeeId: 'e3',
      employeeCode: 'DYA-003',
      fullName: 'Omar',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecordError = const ApiException('lost', isUncertain: true);

    await expectLater(service.punch('EMP1:omar'), throwsA(isA<UncertainPunch>()));
    final firstIdem = api.recordedPayloads.single.idempotencyKey;

    api.nextRecordError = null;
    api.nextRecord = PunchResult(
      eventId: 'ev-omar',
      occurredAt: DateTime.utc(2026, 12, 21, 7, 0),
      duplicate: true,
    );
    final retried = await service.retryPending();
    expect(api.recordedPayloads.last.idempotencyKey, firstIdem);
    expect(retried.lookup.fullName, 'Omar');
    expect(retried.result.duplicate, isTrue);
  });

  test('scan_and_punch gps_required retries once with high-accuracy GPS and same _idem', () async {
    final retryApi = _GpsRequiredOnceApi(location)
      ..gpsTaggingValue = false;
    final s = PunchService(api: retryApi, location: location, pendingStore: store);
    s.setActiveProjectIds({'proj-1'});
    await s.prefetchGpsLocationTagging();

    final out = await s.punch('EMP1:geo');
    expect(retryApi.combinedPayloads.length, 2);
    expect(retryApi.combinedPayloads[0].lat, isNull);
    expect(retryApi.combinedPayloads[1].lat, 24.72);
    expect(
      retryApi.combinedPayloads[0].idempotencyKey,
      retryApi.combinedPayloads[1].idempotencyKey,
    );
    expect(location.bestEffortArgs.last, isFalse);
    expect(out.lookup.fullName, 'Geo Worker');
  });

  test('punch-anywhere with gps_location_tagging=false skips GPS completely', () async {
    api.gpsTaggingValue = false;
    api.nextCombinedError = const ScanAndPunchUnavailable();
    await service.prefetchGpsLocationTagging();
    api.nextLookup = const LookupResult(
      employeeId: 'e4',
      employeeCode: 'DYA-004',
      fullName: 'NoGps',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-nogps',
      occurredAt: DateTime.utc(2026, 12, 21, 7, 15),
    );

    await service.punch('EMP1:nogps');
    expect(location.currentFixCalls, 0);
    expect(api.recordedPayloads.single.lat, isNull);
    expect(api.recordedPayloads.single.lng, isNull);
    expect(api.recordedPayloads.single.acc, isNull);
  });

  test('punch-anywhere with denied GPS never blocks punch', () async {
    api.gpsTaggingValue = true;
    api.nextCombinedError = const ScanAndPunchUnavailable();
    location.nextError = const LocationUnavailable(permanentlyDenied: true);
    api.nextLookup = const LookupResult(
      employeeId: 'e5',
      employeeCode: 'DYA-005',
      fullName: 'DeniedGps',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-denied',
      occurredAt: DateTime.utc(2026, 12, 21, 7, 20),
    );

    final out = await service.punch('EMP1:denied');
    expect(out.result.eventId, 'ev-denied');
    expect(api.recordedPayloads.single.lat, isNull);
  });

  test('corrupted pending punch storage clears safely without crashing', () async {
    store.value = '{broken json';
    await expectLater(
      service.retryPending(),
      throwsA(isA<ApiException>()),
    );
    expect(store.value, isNull);
  });

  test('clearSessionCache wipes GPS, settings, clock-ins, pending store, and RPC probe', () async {
    api.nextCombinedError = const ScanAndPunchUnavailable();
    api.nextLookup = const LookupResult(
      employeeId: 'e6',
      employeeCode: 'DYA-006',
      fullName: 'ClearTest',
      state: 'not_clocked_in',
      gpsPolicy: 'off',
    );
    api.nextRecord = PunchResult(
      eventId: 'ev-c1',
      occurredAt: DateTime.utc(2026, 12, 21, 8, 0),
    );
    await service.punch('EMP1:c1');
    store.value = 'stale';

    await service.clearSessionCache();
    expect(location.clearCacheCalls, 1);
    expect(store.value, isNull);

    // After clearSessionCache, scan_and_punch is probed again and old clock-in is gone.
    api.nextCombinedError = null;
    api.nextCombined = ScanAndPunchResult(
      type: PunchType.clockOut,
      lookup: const LookupResult(
        employeeId: 'e6',
        employeeCode: 'DYA-006',
        fullName: 'ClearTest',
        state: 'clocked_in',
      ),
      result: PunchResult(
        eventId: 'ev-c2',
        occurredAt: DateTime.utc(2026, 12, 21, 10, 0),
      ),
    );
    final out = await service.punch('EMP1:c1');
    expect(api.scanAndPunchCalls, 2);
    expect(out.clockInAt, isNull);
  });

  test('concurrent punch call while busy is rejected', () async {
    final slowApi = _SlowApi();
    final s = PunchService(api: slowApi, location: location, pendingStore: store);
    s.setActiveProjectIds({'proj-1'});

    final first = s.punch('EMP1:first');
    await expectLater(
      s.punch('EMP1:second'),
      throwsA(isA<ApiException>()),
    );
    await first;
  });
}

class _GpsRequiredOnceApi extends _FakeScannerApi {
  _GpsRequiredOnceApi(this._loc);
  final _FakeLocationService _loc;

  @override
  Future<ScanAndPunchResult> scanAndPunch(PendingScanAndPunch pending) async {
    combinedPayloads.add(pending);
    if (pending.lat == null) {
      _loc.nextFix = _makePos(24.72, 46.68, 8);
      throw const PunchFailure(PunchError.gpsRequired);
    }
    return ScanAndPunchResult(
      type: PunchType.clockIn,
      lookup: const LookupResult(
        employeeId: 'geo1',
        employeeCode: 'DYA-099',
        fullName: 'Geo Worker',
        state: 'not_clocked_in',
      ),
      result: PunchResult(
        eventId: 'ev-geo',
        occurredAt: DateTime.utc(2026, 12, 21, 8, 10),
      ),
    );
  }
}

class _SlowApi extends _FakeScannerApi {
  @override
  Future<ScanAndPunchResult> scanAndPunch(PendingScanAndPunch pending) async {
    await Future<void>.delayed(const Duration(milliseconds: 80));
    return ScanAndPunchResult(
      type: PunchType.clockIn,
      lookup: const LookupResult(
        employeeId: 's1',
        employeeCode: 'DYA-010',
        fullName: 'Slow',
        state: 'not_clocked_in',
      ),
      result: PunchResult(
        eventId: 'ev-s1',
        occurredAt: DateTime.utc(2026, 12, 21, 8, 20),
      ),
    );
  }
}
