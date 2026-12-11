import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Platform-backed secure storage for the Supabase session, used as the
/// `localStorage` for `Supabase.initialize`.
///
/// The SDK default in supabase_flutter 2.18 is SharedPreferences, which is
/// not platform-backed secure storage. The handoff requires the session to
/// be stored securely, so the whole persisted-session blob (access +
/// refresh tokens, as one opaque string) lives in the Keychain / Keystore
/// via flutter_secure_storage instead. Nothing here logs or exposes the
/// stored value.
class SecureLocalStorage extends LocalStorage {
  SecureLocalStorage({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  static const _sessionKey = 'lerify_supabase_session';

  final FlutterSecureStorage _storage;

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> hasAccessToken() async =>
      await _storage.read(key: _sessionKey) != null;

  @override
  Future<String?> accessToken() async =>
      await _storage.read(key: _sessionKey);

  @override
  Future<void> removePersistedSession() async =>
      await _storage.delete(key: _sessionKey);

  @override
  Future<void> persistSession(String persistSessionString) async =>
      await _storage.write(key: _sessionKey, value: persistSessionString);
}

/// Short-lived pending-punch storage (handoff §7): if a punch write is
/// uncertain (timeout / connection loss / malformed response) the frozen
/// payload — same UUID, token, type, coordinates — is kept here so the
/// retry replays the SAME logical punch instead of starting a new one.
/// Cleared on success, on sign-out, and on account change. Never written
/// to logs, analytics, crash reports or backups of plain text.
class PendingPunchStore {
  PendingPunchStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  static const _pendingKey = 'lerify_pending_punch';

  final FlutterSecureStorage _storage;

  Future<void> save(String encodedPendingPunch) async =>
      await _storage.write(key: _pendingKey, value: encodedPendingPunch);

  Future<String?> read() async => await _storage.read(key: _pendingKey);

  Future<void> clear() async => await _storage.delete(key: _pendingKey);
}
