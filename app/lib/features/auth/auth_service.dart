import 'package:supabase_flutter/supabase_flutter.dart';

import '../scanner/scanner_api.dart';
import '../../core/secure_storage.dart';

/// Sign-in / session / scanner-access handling.
///
/// * Staff accounts are created by website project administrators (email +
///   password, email confirmed). There is no employee signup, no employee
///   login, and no self-signup in this app.
/// * Roles are NOT read from the password, email text, QR contents, local
///   storage or editable profile metadata. Project access lives in
///   `project_memberships`; global legacy `user_roles` are not authoritative.
/// * Only `operator` membership in an active project admits scanning.
///   `admin` (website management) and `viewer` (CEO read-only) accounts
///   sign in fine but get "This account does not have scanner access".
/// * Session refresh goes through the Supabase Auth SDK — never hand-rolled.
/// * Sign-out clears the session, pending punch and results, and the UI
///   stops the camera and location collection.
class AuthService {
  AuthService(this._client, this._api, this._pendingStore);

  final SupabaseClient _client;
  final ScannerApi _api;
  final PendingPunchStore _pendingStore;

  User? get currentUser => _client.auth.currentUser;

  bool get isSignedIn => currentUser != null;

  Stream<AuthState> get authStateChanges => _client.auth.onAuthStateChange;

  /// Password sign-in. Throws [AuthException] (wrong password etc.) —
  /// the UI shows a clear recovery message, never the raw error.
  Future<User> signIn(String email, String password) async {
    final response = await _client.auth.signInWithPassword(
      email: email.trim(),
      password: password,
    );
    final user = response.user;
    if (user == null) {
      throw const AuthException('Sign-in failed. Please try again.');
    }
    return user;
  }

  /// Refresh the session through the SDK. Returns false when recovery
  /// fails — the caller then returns to sign-in instead of looping.
  Future<bool> refreshSession() async {
    try {
      final response = await _client.auth.refreshSession();
      return response.session != null;
    } catch (_) {
      return false;
    }
  }

  /// Load scanner access for the signed-in user. Throws [ApiException]
  /// when the read fails — the UI shows Retry, and a failed read is never
  /// treated as "no membership". Returns the operator project ids
  /// (empty = signed in, but no scanner access).
  Future<Set<String>> loadOperatorProjects() async {
    final user = currentUser;
    if (user == null) {
      throw const ApiException('Not signed in.', isAuth: true);
    }
    return _api.operatorProjectIds(user.id);
  }

  /// Sign out through the SDK, then clear local sensitive state.
  /// A pending uncertain punch is NOT replayed — recovery stops on
  /// sign-out and never replays as another user.
  Future<void> signOut() async {
    await _pendingStore.clear();
    await _client.auth.signOut();
  }
}
