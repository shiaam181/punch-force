import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/app_update_service.dart';
import 'core/config.dart';
import 'core/secure_storage.dart';
import 'core/ui/buffering_screen.dart';
import 'features/auth/auth_service.dart';
import 'features/scanner/location_service.dart';
import 'features/scanner/punch_service.dart';
import 'features/scanner/scanner_api.dart';
import 'features/scanner/scanner_screen.dart';
import 'features/auth/login_screen.dart';

/// Lerify scanner — separate mobile app for lerify.shop.
///
/// Config comes from --dart-define (never hardcode keys in source):
///   flutter run --dart-define=LERIFY_API_URL=https://<ref>.supabase.co \
///               --dart-define=LERIFY_PUBLISHABLE_KEY=<publishable key>
/// The key is the PUBLIC publishable key by design — the database (RLS +
/// RPC authorization) is the protection. A private/admin key must never
/// appear in this app.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final config = AppConfig.fromEnvironment();
  if (!config.isConfigured) {
    runApp(const _UnconfiguredApp());
    return;
  }
  final pendingStore = PendingPunchStore();
  await Supabase.initialize(
    url: config.apiUrl,
    publishableKey: config.publishableKey,
    authOptions: FlutterAuthClientOptions(
      localStorage: SecureLocalStorage(),
    ),
  );
  final client = Supabase.instance.client;
  final api = ScannerApi(client);
  final auth = AuthService(client, api, pendingStore);
  final punch = PunchService(
    api: api,
    location: LocationService(),
    pendingStore: pendingStore,
  );
  runApp(LerifyScannerApp(auth: auth, punch: punch, config: config));
}

class _UnconfiguredApp extends StatelessWidget {
  const _UnconfiguredApp();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Punch Force',
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const BufferingScreen(
        title: 'Configuration Required',
        message: 'Scanner is not configured yet.\n'
            'The project owner needs to supply the API URL and '
            'publishable key at build time.',
      ),
    );
  }
}

class LerifyScannerApp extends StatelessWidget {
  const LerifyScannerApp({
    super.key,
    required this.auth,
    required this.punch,
    required this.config,
  });

  final AuthService auth;
  final PunchService punch;
  final AppConfig config;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Punch Force',
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: _Gate(auth: auth, punch: punch, config: config),
    );
  }
}

/// Signed in + operator access → scanner. Signed in without operator
/// access → "no scanner access" + sign-out. Not signed in → login.
/// A failed membership read shows Retry, never a false "no access".
class _Gate extends StatefulWidget {
  const _Gate({required this.auth, required this.punch, required this.config});

  final AuthService auth;
  final PunchService punch;
  final AppConfig config;

  @override
  State<_Gate> createState() => _GateState();
}

class _GateState extends State<_Gate> with WidgetsBindingObserver {
  final AppUpdateService _updater = AppUpdateService();
  Future<Set<String>>? _access;
  StreamSubscription<AuthState>? _authSub;
  String? _currentUserId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_updater.checkAndPrompt());
    });
    _currentUserId = widget.auth.currentUser?.id;
    if (_currentUserId != null) {
      _access = widget.auth.loadOperatorProjects();
    }
    _authSub = widget.auth.authStateChanges.listen((state) {
      if (!mounted) return;
      final nextUserId = state.session?.user.id;
      if (nextUserId == _currentUserId) {
        // Ignore tokenRefreshed / userUpdated for the same user so we do not
        // tear down the live camera mid-shift.
        return;
      }
      if (_currentUserId != null && nextUserId != _currentUserId) {
        // Clear cached project settings and pending punch on sign-out or switch.
        unawaited(widget.punch.clearSessionCache());
      }
      setState(() {
        _currentUserId = nextUserId;
        _access = nextUserId != null
            ? widget.auth.loadOperatorProjects()
            : null;
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_updater.checkAndPrompt());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.config.isConfigured) {
      return const BufferingScreen(
        title: 'Configuration Required',
        message: 'Scanner is not configured yet.\n'
            'The project owner needs to supply the API URL and '
            'publishable key at build time.',
      );
    }
    if (!widget.auth.isSignedIn) {
      return LoginScreen(auth: widget.auth);
    }
    return FutureBuilder<Set<String>>(
      future: _access,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const BufferingScreen(
            title: 'Punch Force',
            message: 'Checking scanner permissions...',
          );
        }
        if (snapshot.hasError) {
          return BufferingScreen(
            title: 'Access Check Failed',
            message: 'Could not load scanner access.',
            showRetry: true,
            onRetry: () => setState(
              () => _access = widget.auth.loadOperatorProjects(),
            ),
            showSignOut: true,
            onSignOut: () => widget.auth.signOut(),
          );
        }
        final operatorProjects = snapshot.data ?? const <String>{};
        if (operatorProjects.isEmpty) {
          return BufferingScreen(
            title: 'No Scanner Access',
            message: 'This account does not have scanner access.\n'
                'Scanner accounts are created by a website project '
                'administrator.',
            showSignOut: true,
            onSignOut: () => widget.auth.signOut(),
          );
        }
        return ScannerScreen(
          auth: widget.auth,
          punch: widget.punch,
          operatorProjectIds: operatorProjects,
        );
      },
    );
  }
}
