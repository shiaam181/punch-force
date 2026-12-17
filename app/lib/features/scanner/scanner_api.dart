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
  /// Fails gracefully (returns false) if offline or table schema differs.
  Future<bool> hasMissedPunchYesterday(String employeeId) async {
    try {
      final now = DateTime.now();
      final startOfToday =
          DateTime(now.year, now.month, now.day).toUtc().toIso8601String();
      try {
        final rows = await _client
            .from('attendance_events')
            .select('event_type, occurred_at')
            .eq('employee_id', employeeId)
            .lt('occurred_at', startOfToday)
            .order('occurred_at', ascending: false)
            .limit(1);

        if (rows is List && rows.isNotEmpty) {
          final lastEvent = rows.first as Map<String, dynamic>;
          final type = (lastEvent['event_type'] ?? lastEvent['type'] ?? '').toString().toLowerCase();
          return type.contains('in');
        }
      } catch (_) {
        final rows = await _client
            .from('punches')
            .select('type, created_at')
            .eq('employee_id', employeeId)
            .lt('created_at', startOfToday)
            .order('created_at', ascending: false)
            .limit(1);

        if (rows is List && rows.isNotEmpty) {
          final lastEvent = rows.first as Map<String, dynamic>;
          final type = (lastEvent['type'] ?? '').toString().toLowerCase();
          return type.contains('in');
        }
      }
      return false;
    } catch (e) {
      debugPrint('hasMissedPunchYesterday check error (handled gracefully): $e');
      return false;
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
      raw = await _client.rpc('lookup_qr', params: {'_token': token});
    } on PostgrestException catch (e) {
      throw _asApiException(e);
    } catch (e) {
      throw ApiException('Lookup failed: $e');
    }
    if (raw is! Map<String, dynamic>) {
      throw ApiException('Unexpected lookup response: $raw');
    }
    final businessError = LookupResult.lookupBusinessError(raw);
    if (businessError != null) {
      throw LookupFailure(punchErrorFromCode(businessError));
    }
    final result = LookupResult.fromJson(raw);
    if (result == null) {
      // Malformed success: stop, do not guess a punch type.
      throw ApiException('Malformed lookup response: $raw');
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
      raw = await _client.rpc('record_punch', params: pending.toWireJson());
      debugPrint('record_punch response: $raw');
    } on PostgrestException catch (e) {
      debugPrint('record_punch PostgrestException: ${e.message}, code: ${e.code}, details: ${e.details}');
      throw _asApiException(e);
    } catch (e) {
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

  ApiException _asApiException(PostgrestException e) {
    final message = e.message.toLowerCase();
    if (message.contains('not authorized') ||
        e.code == '401' ||
        e.code == '42501') {
      return const ApiException('Not authorized. Please sign in again.',
          isAuth: true);
    }
    if (message.contains('bad type')) {
      return const ApiException('The punch type was rejected.',
          isAuth: false);
    }
    return ApiException('Request failed: ${e.message}');
  }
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
