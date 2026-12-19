import 'package:flutter/material.dart';
import 'package:flutter_animated_login/flutter_animated_login.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'auth_service.dart';

/// Staff sign-in page built using flutter_animated_login design system.
class LoginScreen extends StatelessWidget {
  const LoginScreen({super.key, required this.auth});

  final AuthService auth;

  String _friendly(String message) {
    final m = message.toLowerCase();
    if (m.contains('invalid login') || m.contains('invalid credentials')) {
      return 'Wrong email or password. Please try again.';
    }
    return 'Sign-in failed. Please try again.';
  }

  @override
  Widget build(BuildContext context) {
    return FlutterAnimatedLogin(
      loginType: LoginType.password,
      onLogin: (data) async {
        try {
          await auth.signIn(data.name, data.secret ?? '');
          return null; // Null indicates success
        } on AuthException catch (e) {
          return _friendly(e.message);
        } catch (_) {
          return 'Sign-in failed. Check connection and retry.';
        }
      },
      loginConfig: LoginConfig(
        title: 'Punch Force',
        subtitle: 'Sign in with your staff account to continue',
        logo: Container(
          padding: const EdgeInsets.all(16),
          decoration: const BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
          ),
          child: Image.asset(
            'assets/punch-force-logo.png',
            height: 60,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Icon(
              Icons.qr_code_scanner_rounded,
              size: 64,
              color: Colors.teal.shade700,
            ),
          ),
        ),
        loginFieldInputType: LoginFieldInputType.email,
        showSignupLink: false,
        showForgotLink: false,
        textFiledConfig: const EmailPhoneTextFieldConfig(
          emailDecoration: InputDecoration(
            labelText: 'Staff Email',
            hintText: 'Enter your staff email',
            prefixIcon: Icon(Icons.email_outlined),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
          ),
        ),
        passwordConfig: const PasswordTextFieldConfig(
          showCapsLockHint: true,
        ),
        messages: const FormMessages(
          signIn: 'Sign In',
          password: 'Password',
          enterYourPassword: 'Enter your password',
          errorTitle: 'Sign-in Failed',
        ),
      ),
      config: PageConfig(
        colors: [
          Colors.teal.shade800,
          Colors.teal.shade400,
        ],
        useSafeArea: true,
      ),
      theme: AnimatedLoginTheme(
        cardRadius: BorderRadius.circular(20),
        cardColor: Colors.white,
        fieldRadius: BorderRadius.circular(16),
        primaryButtonStyle: FilledButton.styleFrom(
          backgroundColor: Colors.teal.shade700,
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          textStyle: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }
}
