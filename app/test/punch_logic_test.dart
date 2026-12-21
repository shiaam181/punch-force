import 'package:flutter_test/flutter_test.dart';

import 'package:punch_force/core/punch_logic.dart';

void main() {
  group('punchTypeForState — open shift stays open until next scan', () {
    test('clocked_in / missing_clock_out -> clock_out', () {
      expect(punchTypeForState('clocked_in'), PunchType.clockOut);
      expect(punchTypeForState('missing_clock_out'), PunchType.clockOut);
    });
    test('not_clocked_in / clocked_out -> clock_in', () {
      expect(punchTypeForState('not_clocked_in'), PunchType.clockIn);
      expect(punchTypeForState('clocked_out'), PunchType.clockIn);
    });
    test('unknown / missing state -> null, never a guess', () {
      expect(punchTypeForState('something_new'), isNull);
      expect(punchTypeForState(null), isNull);
      expect(punchTypeForState(''), isNull);
    });
    test('isMissedClockOutState detects previous missing clock-out', () {
      expect(isMissedClockOutState('missing_clock_out'), isTrue);
      expect(isMissedClockOutState('not_clocked_in'), isFalse);
      expect(isMissedClockOutState('clocked_out'), isFalse);
      expect(isMissedClockOutState('clocked_in'), isFalse);
      expect(isMissedClockOutState(null), isFalse);
    });
  });

  group('gpsRequiredForPolicy — handoff §5', () {
    test('nonempty, not off -> required', () {
      expect(gpsRequiredForPolicy('reject'), isTrue);
      expect(gpsRequiredForPolicy('flag'), isTrue);
    });
    test('off / empty / null -> not required', () {
      expect(gpsRequiredForPolicy('off'), isFalse);
      expect(gpsRequiredForPolicy('OFF'), isFalse);
      expect(gpsRequiredForPolicy(''), isFalse);
      expect(gpsRequiredForPolicy(null), isFalse);
    });
    test('shouldFetchGps respects gps_location_tagging on punch-anywhere sites', () {
      expect(
        shouldFetchGps(gpsPolicy: 'off', gpsLocationTagging: true),
        isTrue,
      );
      expect(
        shouldFetchGps(gpsPolicy: null, gpsLocationTagging: true),
        isTrue,
      );
      expect(
        shouldFetchGps(gpsPolicy: 'off', gpsLocationTagging: false),
        isFalse,
      );
      expect(
        shouldFetchGps(gpsPolicy: '', gpsLocationTagging: false),
        isFalse,
      );
      // Geofenced sites always fetch GPS even when tagging is false.
      expect(
        shouldFetchGps(gpsPolicy: 'reject', gpsLocationTagging: false),
        isTrue,
      );
      expect(
        shouldFetchGps(gpsPolicy: 'flag', gpsLocationTagging: false),
        isTrue,
      );
    });
    test('parseGpsLocationTagging defaults to true', () {
      expect(parseGpsLocationTagging(null), isTrue);
      expect(parseGpsLocationTagging({}), isTrue);
      expect(parseGpsLocationTagging({'gps_location_tagging': null}), isTrue);
      expect(parseGpsLocationTagging({'gps_location_tagging': 'false'}), isTrue);
      expect(parseGpsLocationTagging({'gps_location_tagging': true}), isTrue);
      expect(parseGpsLocationTagging({'gps_location_tagging': false}), isFalse);
    });
  });

  group('validCoordinates — handoff §5', () {
    test('both null is an explicit no-location, valid', () {
      expect(validCoordinates(null, null, null), isTrue);
    });
    test('one coordinate alone is invalid', () {
      expect(validCoordinates(24.7, null, null), isFalse);
      expect(validCoordinates(null, 46.6, null), isFalse);
    });
    test('range checks', () {
      expect(validCoordinates(24.7, 46.6, 12), isTrue);
      expect(validCoordinates(91, 46.6, 12), isFalse);
      expect(validCoordinates(24.7, 181, 12), isFalse);
      expect(validCoordinates(double.nan, 46.6, 12), isFalse);
      expect(validCoordinates(24.7, 46.6, -1), isFalse);
    });
  });

  group('accuracyFlagged — handoff §5: strictly > 100 m', () {
    test('100 m exactly is NOT flagged; 100.01 is; null is not', () {
      expect(accuracyFlagged(100), isFalse);
      expect(accuracyFlagged(100.01), isTrue);
      expect(accuracyFlagged(null), isFalse);
      expect(accuracyFlagged(250), isTrue);
    });
  });

  group('gpsFixIsStale — 30 s max cached age', () {
    test('30 s old is fresh; 31 s old is stale', () {
      final now = DateTime.utc(2026, 11, 13, 8, 0, 0);
      expect(
        gpsFixIsStale(now.subtract(const Duration(seconds: 30)), now),
        isFalse,
      );
      expect(
        gpsFixIsStale(now.subtract(const Duration(seconds: 31)), now),
        isTrue,
      );
    });
  });

  group('LookupResult.fromJson', () {
    test('valid success parses, nullable fields tolerated', () {
      final r = LookupResult.fromJson({
        'ok': true,
        'employee_id': 'e1',
        'employee_code': 'EMP-1',
        'full_name': 'Asha',
        'department': 'Ops',
        'designation': null,
        'state': 'not_clocked_in',
        'site_name': 'Riyadh HQ',
        'gps_policy': 'reject',
      });
      expect(r, isNotNull);
      expect(r!.fullName, 'Asha');
      expect(r.designation, isNull);
      expect(punchTypeForState(r.state), PunchType.clockIn);
    });
    test('business failure is not a success', () {
      expect(
        LookupResult.fromJson({'ok': false, 'error': 'invalid_qr'}),
        isNull,
      );
      expect(
        LookupResult.lookupBusinessError(
          {'ok': false, 'error': 'invalid_qr'},
        ),
        'invalid_qr',
      );
    });
    test('malformed success is rejected, not guessed', () {
      expect(LookupResult.fromJson({'ok': true, 'state': 'clocked_in'}),
          isNull);
    });
    test('non-string optional fields do not throw', () {
      final r = LookupResult.fromJson({
        'ok': true,
        'employee_id': 'e1',
        'employee_code': 'EMP-1',
        'full_name': 'Asha',
        'state': 'not_clocked_in',
        'department': 123,
        'designation': true,
        'site_name': ['HQ'],
        'gps_policy': 1,
      });
      expect(r, isNotNull);
      expect(r!.department, isNull);
      expect(r.designation, isNull);
      expect(r.siteName, isNull);
      expect(r.gpsPolicy, isNull);
    });
  });

  group('PunchResult.fromJson — duplicate has fewer fields', () {
    test('full success parses', () {
      final r = PunchResult.fromJson({
        'ok': true,
        'event_id': 'ev1',
        'occurred_at': '2026-11-13T07:45:00+00:00',
        'full_name': 'Asha',
        'flagged': false,
        'inside': true,
        'distance_m': 24,
      });
      expect(r, isNotNull);
      expect(r!.eventId, 'ev1');
      expect(r.duplicate, isFalse);
      expect(r.distanceM, 24);
    });
    test('duplicate success parses without display fields', () {
      final r = PunchResult.fromJson({
        'ok': true,
        'event_id': 'ev1',
        'occurred_at': '2026-11-13T07:45:00+00:00',
        'duplicate': true,
      });
      expect(r, isNotNull);
      expect(r!.duplicate, isTrue);
      expect(r.fullName, isNull);
    });
    test('missing event id / timestamp is not a success (uncertain)', () {
      expect(PunchResult.fromJson({'ok': true}), isNull);
      expect(
        PunchResult.fromJson(
          {'ok': true, 'event_id': 'ev1', 'occurred_at': 'not-a-date'},
        ),
        isNull,
      );
    });
    test('business error is surfaced with distance', () {
      expect(
        PunchResult.businessError(
          {'ok': false, 'error': 'outside_geofence', 'distance_m': 312},
        ),
        'outside_geofence',
      );
      expect(
        punchErrorMessage(PunchError.outsideGeofence, distanceM: 312),
        contains('312'),
      );
    });
    test('isMissingGpsTaggingColumnError detects 42703 and column name', () {
      expect(isMissingGpsTaggingColumnError(code: '42703'), isTrue);
      expect(
        isMissingGpsTaggingColumnError(
          message: 'column project_settings.gps_location_tagging does not exist',
        ),
        isTrue,
      );
      expect(
        isMissingGpsTaggingColumnError(
          code: '42501',
          message: 'permission denied',
        ),
        isFalse,
      );
    });
    test('RPC error messages match expected user-facing copy', () {
      expect(
        punchErrorMessage(PunchError.invalidQr),
        'QR code not recognized or belongs to another project.',
      );
      expect(
        punchErrorMessage(PunchError.inactiveEmployee),
        'Employee is inactive and cannot be punched.',
      );
      expect(
        punchErrorMessage(PunchError.alreadyClockedIn),
        'Employee is already clocked in.',
      );
      expect(
        punchErrorMessage(PunchError.noOpenSession),
        'No open shift found to clock out.',
      );
      expect(
        punchErrorMessage(PunchError.gpsRequired),
        'Location is required for this site.',
      );
      expect(
        punchErrorMessage(PunchError.outsideGeofence),
        'Outside the allowed site area.',
      );
      expect(
        punchErrorMessage(PunchError.outsideGeofence, distanceM: 312),
        'Outside the allowed site area (312 m away).',
      );
      expect(punchErrorFromCode('not_authorized'), PunchError.notAuthorized);
    });
  });

  group('PendingPunch wire payload — record_punch signature', () {
    test('exact keys including _override: false, no client timestamp', () {
      const p = PendingPunch(
        token: 'EMP1:abc',
        type: PunchType.clockIn,
        idempotencyKey: 'uuid-1',
        lat: 24.7,
        lng: 46.6,
        acc: 12,
      );
      final wire = p.toWireJson();
      expect(wire.keys.toSet(),
          {'_token', '_type', '_lat', '_lng', '_acc', '_idem', '_override'});
      expect(wire['_type'], 'clock_in');
      expect(wire['_override'], isFalse);
      expect(wire.containsKey('_timestamp'), isFalse);
    });
    test('null GPS is a legitimate transport value', () {
      const p = PendingPunch(
        token: 'EMP1:abc',
        type: PunchType.clockOut,
        idempotencyKey: 'uuid-2',
        lat: null,
        lng: null,
        acc: null,
      );
      expect(p.toWireJson()['_lat'], isNull);
      expect(p.toWireJson()['_type'], 'clock_out');
      expect(p.toWireJson()['_override'], isFalse);
    });
  });

  group('Time formatters and worked hours', () {
    test('formatPunchTime formats local HH:mm', () {
      final dt = DateTime(2026, 12, 20, 16, 2);
      expect(formatPunchTime(dt), '16:02');
    });
    test('formatPunchDateTime formats local dd/MM/yy, HH:mm', () {
      final dt = DateTime(2026, 12, 20, 16, 2);
      expect(formatPunchDateTime(dt), '20/12/26, 16:02');
    });
    test('formatWorkedHours computes rounded hours including multi-day shifts', () {
      final inTime = DateTime.utc(2026, 12, 20, 8, 0);
      final outSame = DateTime.utc(2026, 12, 20, 8, 0, 30);
      final outLater = DateTime.utc(2026, 12, 20, 16, 30);
      final prevDayIn = DateTime.utc(2026, 12, 19, 8, 0);
      final nextDayOut = DateTime.utc(2026, 12, 20, 12, 30);
      expect(formatWorkedHours(inTime, outSame), '0.0');
      expect(formatWorkedHours(inTime, outLater), '8.5');
      expect(formatWorkedHours(prevDayIn, nextDayOut), '28.5');
      expect(formatWorkedHours(outLater, inTime), '0.0');
    });
    test('LookupResult.fromJson parses optional clock_in_at timestamp', () {
      final r = LookupResult.fromJson({
        'ok': true,
        'employee_id': 'e1',
        'employee_code': 'DYA-001',
        'full_name': 'Mubarak M Al Sharougi',
        'state': 'clocked_in',
        'clock_in_at': '2026-12-20T05:00:00Z',
      });
      expect(r?.clockInAt, DateTime.parse('2026-12-20T05:00:00Z'));
    });
  });

  group('scan_and_punch single-round-trip RPC', () {
    test('PendingScanAndPunch sends exact keys', () {
      const p = PendingScanAndPunch(
        token: 'EMP1:abc',
        idempotencyKey: 'uuid-9',
        lat: 24.7,
        lng: 46.6,
        acc: 15,
      );
      expect(p.toWireJson(), {
        '_token': 'EMP1:abc',
        '_lat': 24.7,
        '_lng': 46.6,
        '_acc': 15,
        '_idem': 'uuid-9',
      });
    });

    test('isMissingScanAndPunchRpcError detects missing/overloaded RPC codes', () {
      expect(isMissingScanAndPunchRpcError(code: 'PGRST202'), isTrue);
      expect(isMissingScanAndPunchRpcError(code: 'PGRST203'), isTrue);
      expect(isMissingScanAndPunchRpcError(code: '42883'), isTrue);
      expect(
        isMissingScanAndPunchRpcError(
          message: 'Could not find the function public.scan_and_punch in schema cache',
        ),
        isTrue,
      );
      expect(
        isMissingScanAndPunchRpcError(
          message: 'Could not choose the best candidate function between: public.scan_and_punch',
        ),
        isTrue,
      );
      expect(
        isMissingScanAndPunchRpcError(
          code: '42501',
          message: 'permission denied',
        ),
        isFalse,
      );
    });

    test('ScanAndPunchResult.fromJson normalizes state for clock_out cards', () {
      final parsed = ScanAndPunchResult.fromJson({
        'ok': true,
        'event_id': 'ev-10',
        'type': 'clock_out',
        'occurred_at': '2026-12-21T08:30:00Z',
        'state': 'clocked_out',
        'employee_id': 'emp-1',
        'employee_code': 'DYA-001',
        'full_name': 'Mubarak M Al Sharougi',
        'clock_in_at': '2026-12-20T05:00:00Z',
      });
      expect(parsed, isNotNull);
      expect(parsed!.type, PunchType.clockOut);
      expect(punchTypeForState(parsed.lookup.state), PunchType.clockOut);
      expect(parsed.lookup.clockInAt, DateTime.parse('2026-12-20T05:00:00Z'));
    });

    test('ScanAndPunchResult.fromJson rejects missing type or event_id', () {
      expect(
        ScanAndPunchResult.fromJson({
          'ok': true,
          'event_id': 'ev-11',
          'occurred_at': '2026-12-21T08:30:00Z',
        }),
        isNull,
      );
    });
  });
}
