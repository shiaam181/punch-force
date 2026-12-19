/// Pure punch logic for the lerify.shop scanner — no Flutter imports, so
/// this file is unit-testable with plain `dart test`.
///
/// Every rule here is taken from `mobile-attendance-api-handoff.md`
/// (verified 2026-11-13 against the live Lovable Cloud function definitions):
///
/// * QR text is an opaque credential — never parsed, never logged.
/// * Toggle comes from the lookup `state`, never from the phone clock.
/// * GPS is foreground-only, both-coordinates-or-null, finite, in range.
/// * One UUID per *logical* punch; an uncertain write is retried with the
///   SAME uuid/token/type/payload — never a fresh toggle decision.
/// * A success is only shown on a valid `ok:true` + event id + server time.
///   A duplicate success has fewer fields and is still a success.
library;

/// The punch type sent to `record_punch`.
enum PunchType { clockIn, clockOut }

extension PunchTypeWire on PunchType {
  String get wire => switch (this) {
        PunchType.clockIn => 'clock_in',
        PunchType.clockOut => 'clock_out',
      };
}

/// Toggle decision from a lookup `state`.
///
/// | `state`            | send            |
/// | `clocked_in`       | `clock_out`     |
/// | `not_clocked_in`   | `clock_in`      |
/// | `clocked_out`      | `clock_in`      |
/// | `missing_clock_out`| `clock_in`      |
///
/// The website helper (`punchTypeFor` in `src/lib/punch.ts`) defaults an
/// unknown/missing state to clock-in. This client deliberately does NOT:
/// for a malformed lookup response the caller must stop and retry the
/// lookup instead of guessing a punch type.
PunchType? punchTypeForState(String? state) {
  return switch (state) {
    'clocked_in' => PunchType.clockOut,
    'not_clocked_in' || 'clocked_out' || 'missing_clock_out' =>
      PunchType.clockIn,
    _ => null, // unknown / missing / malformed — do not guess
  };
}

/// Returns true when `lookup_qr` indicates the employee has an unclosed
/// clock-in from a previous shift (`missing_clock_out`).
bool isMissedClockOutState(String? state) => state == 'missing_clock_out';

/// GPS is required (geofenced site) only when the lookup policy is non-empty
/// and not `off`.
bool gpsRequiredForPolicy(String? gpsPolicy) {
  if (gpsPolicy == null) return false;
  final p = gpsPolicy.trim().toLowerCase();
  return p.isNotEmpty && p != 'off';
}

/// Whether to fetch GPS coordinates for a punch.
///
/// * On geofenced sites ([gpsRequiredForPolicy] is true), GPS is always
///   fetched regardless of [gpsLocationTagging].
/// * On punch-anywhere sites (`gpsPolicy` is null, empty, or `off`), GPS is
///   fetched best-effort when [gpsLocationTagging] is true (default), and
///   skipped when [gpsLocationTagging] is false.
bool shouldFetchGps({
  required String? gpsPolicy,
  required bool gpsLocationTagging,
}) {
  return gpsRequiredForPolicy(gpsPolicy) || gpsLocationTagging;
}

/// Parse `gps_location_tagging` from a `project_settings` row.
/// Defaults to `true` when the row is null, missing the field, or non-bool.
bool parseGpsLocationTagging(Map<String, dynamic>? row) {
  final value = row?['gps_location_tagging'];
  return value is bool ? value : true;
}

/// Returns true when a database error indicates the `gps_location_tagging`
/// column does not exist yet (e.g., Postgres code `42703` or message
/// mentioning `gps_location_tagging`).
bool isMissingGpsTaggingColumnError({String? code, String? message}) {
  final normalizedCode = (code ?? '').trim();
  if (normalizedCode == '42703') return true;
  final normalizedMessage = (message ?? '').toLowerCase();
  return normalizedMessage.contains('gps_location_tagging');
}

/// A GPS fix is usable for a punch only when latitude/longitude are both
/// present, finite and in range, and accuracy (when present) is >= 0.
/// Both coordinates must be present together or both null — never one alone,
/// never strings, never NaN, never (0, 0) as a stand-in for "no fix".
bool validCoordinates(double? lat, double? lng, double? acc) {
  if (lat == null && lng == null) return true; // explicit "no location"
  if (lat == null || lng == null) return false;
  if (!lat.isFinite || !lng.isFinite) return false;
  if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false;
  if (acc != null && (!acc.isFinite || acc < 0)) return false;
  return true;
}

/// Server flag rule (accuracy): flagged only when reported accuracy is
/// STRICTLY greater than 100 m. Exactly 100 m is not flagged; null accuracy
/// is not flagged by the current function.
bool accuracyFlagged(double? acc) => acc != null && acc > 100;

/// A cached GPS fix is too stale when older than 30 seconds.
bool gpsFixIsStale(DateTime capturedAt, DateTime now) =>
    now.difference(capturedAt).inSeconds > 30;

/// Business error codes returned with HTTP 200 + `ok:false`, or raised as
/// RPC errors. Anything else is unexpected and must not be shown as success.
enum PunchError {
  invalidQr,
  inactiveEmployee,
  alreadyClockedIn,
  noOpenSession,
  gpsRequired,
  outsideGeofence,
  notAuthorized,
  badType,
  unknown,
}

PunchError punchErrorFromCode(String? code) {
  return switch (code) {
    'invalid_qr' => PunchError.invalidQr,
    'inactive_employee' => PunchError.inactiveEmployee,
    'already_clocked_in' => PunchError.alreadyClockedIn,
    'no_open_session' => PunchError.noOpenSession,
    'gps_required' => PunchError.gpsRequired,
    'outside_geofence' => PunchError.outsideGeofence,
    'not_authorized' || 'not authorized' => PunchError.notAuthorized,
    'bad type' => PunchError.badType,
    _ => PunchError.unknown,
  };
}

/// Human-readable, non-technical message per business error. Never includes
/// a raw QR token, a distance the server did not return, or internals.
String punchErrorMessage(PunchError error, {double? distanceM}) {
  return switch (error) {
    PunchError.invalidQr =>
      'QR code not recognized or belongs to another project.',
    PunchError.inactiveEmployee =>
      'Employee is inactive and cannot be punched.',
    PunchError.alreadyClockedIn => 'Employee is already clocked in.',
    PunchError.noOpenSession => 'No open shift found to clock out.',
    PunchError.gpsRequired => 'Location is required for this site.',
    PunchError.outsideGeofence => distanceM != null
        ? 'Outside the allowed site area (${distanceM.round()} m away).'
        : 'Outside the allowed site area.',
    PunchError.notAuthorized =>
      'Not authorized. Please sign in again.',
    PunchError.badType => 'The punch type was rejected. Please try again.',
    PunchError.unknown => 'Something went wrong. Please try again.',
  };
}

/// Minimal employee display info returned by `lookup_qr`. Optional fields
/// are nullable — the UI must cope with them being absent.
class LookupResult {
  const LookupResult({
    required this.employeeId,
    required this.employeeCode,
    required this.fullName,
    required this.state,
    this.projectId,
    this.department,
    this.designation,
    this.siteName,
    this.gpsPolicy,
  });

  final String employeeId;
  final String employeeCode;
  final String fullName;
  final String state;
  final String? projectId;
  final String? department;
  final String? designation;
  final String? siteName;
  final String? gpsPolicy;

  /// Parse a `lookup_qr` success body. Returns null when the shape is not
  /// a usable success (caller: stop and retry the lookup, do not punch).
  /// A business failure (`ok:false`) is NOT parsed here — handle it via
  /// [lookupBusinessError] first.
  static LookupResult? fromJson(Map<String, dynamic> json) {
    if (json['ok'] != true) return null;
    final employeeId = json['employee_id'];
    final employeeCode = json['employee_code'];
    final fullName = json['full_name'];
    final state = json['state'];
    if (employeeId is! String ||
        employeeId.isEmpty ||
        employeeCode is! String ||
        fullName is! String ||
        fullName.isEmpty ||
        state is! String ||
        state.isEmpty) {
      return null;
    }
    return LookupResult(
      employeeId: employeeId,
      employeeCode: employeeCode,
      fullName: fullName,
      state: state,
      projectId: json['project_id'] is String ? json['project_id'] as String : null,
      department: json['department'] is String ? json['department'] as String : null,
      designation: json['designation'] is String ? json['designation'] as String : null,
      siteName: json['site_name'] is String ? json['site_name'] as String : null,
      gpsPolicy: json['gps_policy'] is String ? json['gps_policy'] as String : null,
    );
  }

  /// Business error code from a `lookup_qr` failure body, or null when the
  /// body is not a recognised business failure.
  static String? lookupBusinessError(Map<String, dynamic> json) {
    if (json['ok'] == false && json['error'] is String) {
      return json['error'] as String;
    }
    return null;
  }
}

/// Result of a `record_punch` call. A duplicate retry success deliberately
/// has fewer fields — display info comes from the earlier lookup, never
/// from required fields on this response.
class PunchResult {
  const PunchResult({
    required this.eventId,
    required this.occurredAt,
    this.duplicate = false,
    this.fullName,
    this.flagged,
    this.inside,
    this.distanceM,
  });

  final String eventId;
  final DateTime occurredAt; // server timestamp; display in local time
  final bool duplicate;
  final String? fullName;
  final bool? flagged;
  final bool? inside;
  final double? distanceM;

  /// Parse a `record_punch` success body. Returns null when it is not a
  /// valid success — the caller must treat that as an UNCERTAIN write
  /// (retain the idempotency key and retry), never as a success.
  static PunchResult? fromJson(Map<String, dynamic> json) {
    if (json['ok'] != true) return null;
    final eventId = json['event_id'];
    final occurredAt = json['occurred_at'];
    if (eventId is! String || eventId.isEmpty) return null;
    if (occurredAt is! String) return null;
    final parsed = DateTime.tryParse(occurredAt);
    if (parsed == null) return null;
    final distance = json['distance_m'];
    return PunchResult(
      eventId: eventId,
      occurredAt: parsed,
      duplicate: json['duplicate'] == true,
      fullName: json['full_name'] is String ? json['full_name'] as String : null,
      flagged: json['flagged'] is bool ? json['flagged'] as bool : null,
      inside: json['inside'] is bool ? json['inside'] as bool : null,
      distanceM: distance is num ? distance.toDouble() : null,
    );
  }

  static String? businessError(Map<String, dynamic> json) {
    if (json['ok'] == false && json['error'] is String) {
      return json['error'] as String;
    }
    return null;
  }
}

/// One frozen logical punch: created once per scan, then reused unchanged
/// for every retry of that same punch. A genuinely new scan creates a new
/// instance with a new idempotency key.
class PendingPunch {
  const PendingPunch({
    required this.token,
    required this.type,
    required this.idempotencyKey,
    required this.lat,
    required this.lng,
    required this.acc,
  });

  final String token; // opaque QR credential — never log this
  final PunchType type;
  final String idempotencyKey; // fresh random UUID for this logical punch
  final double? lat;
  final double? lng;
  final double? acc;

  /// Wire payload for `record_punch(_token, _type, _lat, _lng, _acc, _idem, _override)`.
  /// `_override` is always `false`. No client timestamp, employee id, actor
  /// id, project id, source, site id, device name or success flag is sent —
  /// the backend derives them (`recorded_by = auth.uid()`).
  Map<String, dynamic> toWireJson() => {
        '_token': token,
        '_type': type.wire,
        '_lat': lat,
        '_lng': lng,
        '_acc': acc,
        '_idem': idempotencyKey,
        '_override': false,
      };
}
