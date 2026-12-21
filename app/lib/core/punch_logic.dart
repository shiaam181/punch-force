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
/// | `missing_clock_out`| `clock_out`     |
/// | `not_clocked_in`   | `clock_in`      |
/// | `clocked_out`      | `clock_in`      |
///
/// An open clock-in stays open until the employee scans again — even past
/// midnight or >20 hours — so `missing_clock_out` also sends `clock_out`
/// to close the open shift and count the full elapsed time.
/// Unknown/missing states return null so the caller stops and retries
/// instead of guessing a punch type.
PunchType? punchTypeForState(String? state) {
  return switch (state) {
    'clocked_in' || 'missing_clock_out' => PunchType.clockOut,
    'not_clocked_in' || 'clocked_out' => PunchType.clockIn,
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

/// Format a timestamp as local `HH:mm` (e.g. `16:02`).
String formatPunchTime(DateTime dt) {
  final local = dt.toLocal();
  final h = local.hour.toString().padLeft(2, '0');
  final m = local.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

/// Format a timestamp as local `dd/MM/yy, HH:mm` (e.g. `20/12/26, 16:02`).
String formatPunchDateTime(DateTime dt) {
  final local = dt.toLocal();
  final d = local.day.toString().padLeft(2, '0');
  final mo = local.month.toString().padLeft(2, '0');
  final y = (local.year % 100).toString().padLeft(2, '0');
  return '$d/$mo/$y, ${formatPunchTime(local)}';
}

/// Total worked hours between [clockIn] and [clockOut], formatted to 1 decimal
/// place (e.g. `0.0`, `8.5`). Clamped at `0.0` if [clockOut] precedes [clockIn].
String formatWorkedHours(DateTime clockIn, DateTime clockOut) {
  final diff = clockOut.toUtc().difference(clockIn.toUtc());
  final hours = diff.isNegative ? 0.0 : diff.inSeconds / 3600.0;
  return hours.toStringAsFixed(1);
}

DateTime? _parseOptionalDateTime(
  Map<String, dynamic> json,
  List<String> keys,
) {
  for (final key in keys) {
    final raw = json[key];
    if (raw is String && raw.isNotEmpty) {
      final parsed = DateTime.tryParse(raw);
      if (parsed != null) return parsed;
    }
  }
  return null;
}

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
    this.clockInAt,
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
  final DateTime? clockInAt;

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
      clockInAt: _parseOptionalDateTime(json, const [
        'clock_in_at',
        'open_clock_in_at',
        'last_clock_in_at',
        'last_event_at',
        'opened_at',
        'since',
      ]),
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
    this.clockInAt,
  });

  final String eventId;
  final DateTime occurredAt; // server timestamp; display in local time
  final bool duplicate;
  final String? fullName;
  final bool? flagged;
  final bool? inside;
  final double? distanceM;
  final DateTime? clockInAt;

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
      clockInAt: _parseOptionalDateTime(json, const [
        'clock_in_at',
        'open_clock_in_at',
      ]),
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

/// Wire payload for the single-round-trip `scan_and_punch(_token, _lat, _lng, _acc, _idem)` RPC.
class PendingScanAndPunch {
  const PendingScanAndPunch({
    required this.token,
    required this.idempotencyKey,
    required this.lat,
    required this.lng,
    required this.acc,
  });

  final String token; // opaque QR credential — never log this
  final String idempotencyKey; // fresh random UUID for this logical punch
  final double? lat;
  final double? lng;
  final double? acc;

  Map<String, dynamic> toWireJson() => {
        '_token': token,
        '_lat': lat,
        '_lng': lng,
        '_acc': acc,
        '_idem': idempotencyKey,
      };
}

/// Returns true when the backend error indicates `scan_and_punch` is missing
/// or overloaded/ambiguous (so the app can fall back cleanly to `lookup_qr` +
/// `record_punch`).
bool isMissingScanAndPunchRpcError({String? code, String? message}) {
  final normalizedCode = (code ?? '').trim().toUpperCase();
  if (normalizedCode == 'PGRST202' ||
      normalizedCode == 'PGRST203' ||
      normalizedCode == '42883') {
    return true;
  }
  final normalizedMessage = (message ?? '').toLowerCase();
  return normalizedMessage.contains('scan_and_punch') &&
      (normalizedMessage.contains('could not find') ||
          normalizedMessage.contains('could not choose') ||
          normalizedMessage.contains('does not exist') ||
          normalizedMessage.contains('not found'));
}

/// Combined result returned by the single-round-trip `scan_and_punch` RPC.
class ScanAndPunchResult {
  const ScanAndPunchResult({
    required this.type,
    required this.lookup,
    required this.result,
  });

  final PunchType type;
  final LookupResult lookup;
  final PunchResult result;

  /// Parses a `scan_and_punch` `ok: true` response into [type], [lookup], and
  /// [result]. Returns null when the response shape is incomplete/malformed
  /// (caller treats that as an UNCERTAIN write and keeps the idempotency key).
  static ScanAndPunchResult? fromJson(Map<String, dynamic> json) {
    final punch = PunchResult.fromJson(json);
    if (punch == null) return null;
    final rawType = json['type'];
    if (rawType != 'clock_in' && rawType != 'clock_out') return null;
    final type = rawType == 'clock_out' ? PunchType.clockOut : PunchType.clockIn;

    final rawState = json['state'];
    final prePunchState = type == PunchType.clockOut
        ? (rawState == 'missing_clock_out' ? 'missing_clock_out' : 'clocked_in')
        : 'not_clocked_in';

    final lookup = LookupResult(
      employeeId:
          json['employee_id'] is String ? json['employee_id'] as String : '',
      employeeCode:
          json['employee_code'] is String ? json['employee_code'] as String : '-',
      fullName: json['full_name'] is String &&
              (json['full_name'] as String).isNotEmpty
          ? json['full_name'] as String
          : (punch.fullName ?? 'Employee'),
      state: prePunchState,
      projectId:
          json['project_id'] is String ? json['project_id'] as String : null,
      department:
          json['department'] is String ? json['department'] as String : null,
      designation:
          json['designation'] is String ? json['designation'] as String : null,
      siteName:
          json['site_name'] is String ? json['site_name'] as String : null,
      gpsPolicy:
          json['gps_policy'] is String ? json['gps_policy'] as String : null,
      clockInAt: punch.clockInAt ??
          _parseOptionalDateTime(json, const [
            'clock_in_at',
            'open_clock_in_at',
            'last_clock_in_at',
            'opened_at',
            'since',
          ]),
    );
    return ScanAndPunchResult(type: type, lookup: lookup, result: punch);
  }
}
