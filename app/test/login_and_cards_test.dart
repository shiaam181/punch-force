import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punch_force/core/secure_storage.dart';
import 'package:punch_force/core/ui/buffering_screen.dart';
import 'package:punch_force/features/auth/auth_service.dart';
import 'package:punch_force/features/auth/login_screen.dart';
import 'package:punch_force/features/scanner/scanner_api.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeAuthService extends AuthService {
  _FakeAuthService._(SupabaseClient client)
      : _client = client,
        super(client, ScannerApi(client), PendingPunchStore());

  factory _FakeAuthService() => _FakeAuthService._(
        SupabaseClient(
          'https://example.supabase.co',
          'sb_publishable_test',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
        ),
      );

  final SupabaseClient _client;
  Future<void> dispose() => _client.dispose();

  int signInCalls = 0;
  String? lastEmail;
  String? lastPassword;
  Object? nextError;

  @override
  Future<User> signIn(String email, String password) async {
    signInCalls++;
    lastEmail = email;
    lastPassword = password;
    if (nextError != null) throw nextError!;
    throw const AuthException('Invalid login credentials');
  }
}

void main() {
  testWidgets('LoginScreen renders matching rounded borders on email and password', (tester) async {
    final auth = _FakeAuthService();
    await tester.pumpWidget(MaterialApp(home: LoginScreen(auth: auth)));
    await tester.pumpAndSettle();

    expect(find.text('Punch Force'), findsOneWidget);
    expect(find.text('Staff Email'), findsOneWidget);
    expect(find.text('Password'), findsOneWidget);
    expect(find.text('Sign In'), findsOneWidget);

    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields.length, greaterThanOrEqualTo(2));
    expect(fields[0].decoration?.border, isA<OutlineInputBorder>());
    expect(fields[1].decoration?.border, isA<OutlineInputBorder>());
  });

  testWidgets('LoginScreen handles empty submission without crashing', (tester) async {
    final auth = _FakeAuthService();
    await tester.pumpWidget(MaterialApp(home: LoginScreen(auth: auth)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    // Should stay on screen and never call auth with blank password.
    expect(auth.signInCalls, 0);
  });

  testWidgets('LoginScreen shows friendly error on wrong credentials', (tester) async {
    final auth = _FakeAuthService()
      ..nextError = const AuthException('Invalid login credentials');
    await tester.pumpWidget(MaterialApp(home: LoginScreen(auth: auth)));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'bad@lerify.shop');
    await tester.enterText(fields.at(1), 'wrongpass123');
    await tester.pump();
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();

    expect(auth.signInCalls, 1);
    expect(find.text('Wrong email or password. Please try again.'), findsOneWidget);
  });

  testWidgets('BufferingScreen Retry and Sign Out buttons fire callbacks', (tester) async {
    var retried = 0;
    var signedOut = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: BufferingScreen(
          title: 'Access Check Failed',
          message: 'Could not load scanner access.',
          showRetry: true,
          onRetry: () => retried++,
          showSignOut: true,
          onSignOut: () => signedOut++,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Retry'));
    await tester.tap(find.text('Sign Out'));
    expect(retried, 1);
    expect(signedOut, 1);
  });
}
