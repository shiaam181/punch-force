import 'package:flutter_test/flutter_test.dart';

import 'package:punch_force/core/punch_logic.dart';

void main() {
  group('punchTypeForState — handoff §4 toggle table', () {
    test('clocked_in -> clock_out', () {
      expect(punchTypeForState('clocked_in'), PunchType.clockOut);
    });
    test('not_clocked_in / clocked_out / missing_clock_out -> clock_in', () {
      expect(punchTypeForState('not_clocked_in'), PunchType.clockIn);
      expect(punchTypeForState('clocked_out'), PunchType.clockIn);
      expect(punchTypeForState('missing_clock_out'), PunchType.clockIn);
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
  });

  group('PendingPunch wire payload — handoff §6', () {
    test('exact keys, no client timestamp / employee / project / override', () {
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
          {'_token', '_type', '_lat', '_lng', '_acc', '_idem'});
      expect(wire['_type'], 'clock_in');
      expect(wire.containsKey('_override'), isFalse);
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
    });
  });
}
