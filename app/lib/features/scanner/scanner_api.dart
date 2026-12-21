import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/punch_logic.dart';

/// Errors from the Data API layer. [isAuth] means the session is expired
/// or unauthorized — the caller refreshes once, then returns to sign-in.
/// [isUncertain] means the write may or may not have landed (timeout,
/// connection loss, malformed response) — the caller must retry the SAME
/// idempotency key, never start a fresh punch.
class ApiException implements Exception {
  const ApiException(this.message, {this.isAuth = false, this.isUncertain = false});

  final String message;
  final bool isAuth;
  final bool isUncertain;

  @override
  String toString() => 'ApiException: $message';
}

/// Data API calls for the scanner, against the existing Lovable Cloud
/// backend (PostgREST). No direct table writes to attendance data, no
/// QR issuance, no corrections — only the two scan RPCs plus the scoped
/// membership/project reads the handoff authorizes.
///
/// Auth header note: the bearer value is always the signed-in user's
/// access token, never the publishable key. The Supabase client sets
/// `apikey` + `Authorization: Bearer <user token>` for us.
class ScannerApi {
  ScannerApi(this._client);

  final SupabaseClient _client;

  /// Operator memberships for the signed-in user.
  /// Returns the set of project ids where access == 'operator'.
  /// A failed read is an error — never treated as "no membership".
  Future<Set<String>> operatorProjectIds(String userId) async {
    try {
      final rows = await _client
          .from('project_memberships')
          .select('project_id, access')
          .eq('user_id', userId);
      final ids = <String>{};
      for (final row in rows as List) {
        final map = row as Map<String, dynamic>;
        if (map['access'] == 'operator' && map['project_id'] is String) {
          ids.add(map['project_id'] as String);
        }
      }
      return ids;
    } on PostgrestException catch (e) {
      throw _asApiException(e);
    } catch (e) {
      throw const ApiException('Could not load scanner access. Please retry.');
    }
  }

  /// Checks if an employee's last recorded punch prior to today (before 00:00 today)
  /// was a clock_in without a matching clock_out.
  /// Note: ordinary operator accounts cannot SELECT `attendance_events`;
  /// the primary source of truth is `lookup_qr`'s `missing_clock_out` state.
  Future<bool> hasMissedPunchYesterday(String employeeId) async {
    try {
      final now = DateTime.now();
      final startOfToday =
          DateTime(now.year, now.month, now.day).toUtc().toIso8601String();
      final rows = await _client
          .from('attendance_events')
          .select('event_type, occurred_at')
          .eq('employee_id', employeeId)
          .lt('occurred_at', startOfToday)
          .order('occurred_at', ascending: false)
          .limit(1);

      if (rows.isNotEmpty) {
        final lastEvent = rows.first;
        final type = (lastEvent['event_type'] ?? lastEvent['type'] ?? '')
            .toString()
            .toLowerCase();
        return type.contains('in');
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Reads `gps_location_tagging` from `project_settings` for [projectId].
  ///
  /// * Returns `true` if the `gps_location_tagging` column does not exist yet
  ///   (Postgres code `42703` or message mentioning `gps_location_tagging`).
  /// * Returns [fallback] (default `true`) on transient errors/timeouts so
  ///   callers can reuse a cached value when offline.
  Future<bool> gpsLocationTaggingEnabled(
    String projectId, {
    bool fallback = true,
  }) async {
    try {
      final row = await _client
          .from('project_settings')
          .select('gps_location_tagging')
          .eq('project_id', projectId)
          .maybeSingle()
          .timeout(const Duration(seconds: 3));
      return parseGpsLocationTagging(row);
    } on PostgrestException catch (e) {
      if (isMissingGpsTaggingColumnError(code: e.code, message: e.message)) {
        return true;
      }
      return fallback;
    } catch (_) {
      return fallback;
    }
  }

  /// Active (non-archived) projects, for display only. Scanning is NOT
  /// restricted to a locally selected project — the scan RPCs authorize
  /// against the employee's project automatically and do not accept a
  /// selected project_id.
  Future<List<Map<String, dynamic>>> activeProjects() async {
    try {
      final rows = await _client
          .from('projects')
          .select('id, name, portal_code')
          .eq('archived', false)
          .order('name');
      return (rows as List).cast<Map<String, dynamic>>();
    } on PostgrestException catch (e) {
      throw _asApiException(e);
    } catch (e) {
      throw const ApiException('Could not load projects. Please retry.');
    }
  }

  /// `lookup_qr`: validate an opaque QR credential, return minimal
  /// employee display info + current state. Writes nothing.
  /// Throws [LookupFailure] for a business failure (`ok:false`),
  /// [ApiException] for transport/auth/malformed responses.
  Future<LookupResult> lookupQr(String token) async {
    final dynamic raw;
    try {
      raw = await _client
          .rpc('lookup_qr', params: {'_token': token})
          .timeout(const Duration(seconds: 10));
    } on TimeoutException {
      throw const ApiException('Connection timed out. Please try again.');
    } on PostgrestException catch (e) {
      throw _asApiException(e);
    } catch (_) {
      throw const ApiException('Lookup failed. Check connection and retry.');
    }
    if (raw is! Map<String, dynamic>) {
      throw const ApiException('Unexpected lookup response. Please try again.');
    }
    final businessError = LookupResult.lookupBusinessError(raw);
    if (businessError != null) {
      throw LookupFailure(punchErrorFromCode(businessError));
    }
    final result = LookupResult.fromJson(raw);
    if (result == null) {
      // Malformed success: stop, do not guess a punch type.
      throw const ApiException('Unexpected lookup response. Please try again.');
    }
    return result;
  }

  /// `record_punch`: the only attendance write. [pending] is the frozen
  /// logical punch — same UUID/token/type/payload on every retry.
  /// Throws [PunchFailure] for a business failure, [ApiException]
  /// (isUncertain=true) for timeout/connection/malformed responses.
  Future<PunchResult> recordPunch(PendingPunch pending) async {
    final dynamic raw;
    try {
      raw = await _client
          .rpc('record_punch', params: pending.toWireJson())
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw const ApiException(
        'Request timed out while saving punch. Retry the same punch to confirm.',
        isUncertain: true,
      );
    } on PostgrestException catch (e) {
      debugPrint('record_punch failed with code: ${e.code}');
      throw _asApiException(e, treatServerErrorsAsUncertain: true);
    } catch (_) {
      // Delivery uncertain: the write may have landed. Caller retries
      // with the SAME pending punch.
      throw const ApiException(
        'Connection lost during punch. Retrying with the same request.',
        isUncertain: true,
      );
    }
    if (raw is! Map<String, dynamic>) {
      throw const ApiException(
        'Unexpected punch response.',
        isUncertain: true,
      );
    }
    final businessError = PunchResult.businessError(raw);
    if (businessError != null) {
      final error = punchErrorFromCode(businessError);
      final distance = raw['distance_m'];
      throw PunchFailure(
        error,
        distanceM: distance is num ? distance.toDouble() : null,
      );
    }
    final result = PunchResult.fromJson(raw);
    if (result == null) {
      // Valid-looking transport, invalid success shape: uncertain.
      throw const ApiException(
        'Unexpected punch response.',
        isUncertain: true,
      );
    }
    return result;
  }

  /// Single-round-trip `scan_and_punch(_token, _lat, _lng, _acc, _idem)`.
  /// Throws [ScanAndPunchUnavailable] when the RPC is not deployed yet so
  /// callers can fall back seamlessly to `lookup_qr` + `record_punch`.
  Future<ScanAndPunchResult> scanAndPunch(PendingScanAndPunch pending) async {
    final dynamic raw;
    try {
      raw = await _client
          .rpc('scan_and_punch', params: pending.toWireJson())
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw const ApiException(
        'Request timed out while saving punch. Retry the same punch to confirm.',
        isUncertain: true,
      );
    } on PostgrestException catch (e) {
      if (isMissingScanAndPunchRpcError(code: e.code, message: e.message)) {
        throw const ScanAndPunchUnavailable();
      }
      debugPrint('scan_and_punch failed with code: ${e.code}');
      throw _asApiException(e, treatServerErrorsAsUncertain: true);
    } catch (_) {
      throw const ApiException(
        'Connection lost during punch. Retrying with the same request.',
        isUncertain: true,
      );
    }
    if (raw is! Map<String, dynamic>) {
      throw const ApiException(
        'Unexpected punch response.',
        isUncertain: true,
      );
    }
    final businessError = PunchResult.businessError(raw);
    if (businessError != null) {
      final error = punchErrorFromCode(businessError);
      final distance = raw['distance_m'];
      throw PunchFailure(
        error,
        distanceM: distance is num ? distance.toDouble() : null,
      );
    }
    final parsed = ScanAndPunchResult.fromJson(raw);
    if (parsed == null) {
      throw const ApiException(
        'Unexpected punch response.',
        isUncertain: true,
      );
    }
    return parsed;
  }

  ApiException _asApiException(
    PostgrestException e, {
    bool treatServerErrorsAsUncertain = false,
  }) {
    final message = e.message.toLowerCase();
    final code = (e.code ?? '').trim();
    if (message.contains('archived') || message.contains('billing')) {
      return const ApiException(
        'Project is archived or locked. Contact an administrator.',
        isAuth: false,
      );
    }
    if (message.contains('not authorized') ||
        message.contains('not_authorized') ||
        message.contains('jwt') ||
        code == '401' ||
        code == '403' ||
        code == '42501' ||
        code == 'PGRST301' ||
        code == 'PGRST303') {
      return const ApiException(
        'Not authorized. Your session may have expired or scanner access changed.',
        isAuth: true,
      );
    }
    if (message.contains('bad type')) {
      return const ApiException(
        'The punch type was rejected.',
        isAuth: false,
      );
    }
    if (treatServerErrorsAsUncertain) {
      final isTimeoutOrServer = code == '57014' ||
          code.startsWith('5') ||
          message.contains('timeout') ||
          message.contains('timed out') ||
          message.contains('connection') ||
          message.contains('bad gateway') ||
          message.contains('service unavailable');
      if (isTimeoutOrServer) {
        return const ApiException(
          'Server response was interrupted. Retry the same punch to confirm.',
          isUncertain: true,
        );
      }
    }
    if (code.isNotEmpty) {
      return ApiException('Request failed ($code). Please try again.');
    }
    return const ApiException('Request failed. Please try again.');
  }
}

/// Thrown when the optional combined `scan_and_punch` RPC is not deployed
/// on the backend yet.
class ScanAndPunchUnavailable implements Exception {
  const ScanAndPunchUnavailable();
}

/// A business failure from `lookup_qr` (e.g. invalid_qr, inactive_employee).
class LookupFailure implements Exception {
  const LookupFailure(this.error);
  final PunchError error;
}

/// A business failure from `record_punch` (e.g. gps_required,
/// outside_geofence, already_clocked_in). The distance, when the server
/// returned one, is shown to the operator; no event was created.
class PunchFailure implements Exception {
  const PunchFailure(this.error, {this.distanceM});
  final PunchError error;
  final double? distanceM;
}
