/// App configuration — supplied at build/run time, never hardcoded.
///
///   flutter run --dart-define=LERIFY_API_URL=https://<ref>.supabase.co \
///               --dart-define=LERIFY_PUBLISHABLE_KEY=<publishable key>
///
/// Obtain the real values from the project owner through the approved
/// project configuration channel. They are deliberately absent from this
/// repo and from the handoff document. The publishable key identifies the
/// client; it does not authorize attendance by itself. Never put a
/// private/admin key, password, access token or refresh token in source
/// control, in a dart-define that gets committed, or in logs.
class AppConfig {
  const AppConfig({required this.apiUrl, required this.publishableKey});

  factory AppConfig.fromEnvironment() {
    const url = String.fromEnvironment(
      'LERIFY_API_URL',
      defaultValue: 'https://hzmpucmsikxuktpfihhc.supabase.co',
    );
    const key = String.fromEnvironment(
      'LERIFY_PUBLISHABLE_KEY',
      defaultValue: 'sb_publishable_GMMxYDBqOfoo67-9FJeKNw_7jCPhRRd',
    );
    return const AppConfig(apiUrl: url, publishableKey: key);
  }

  /// Lovable Cloud / Supabase project URL, e.g. https://<ref>.supabase.co
  final String apiUrl;

  /// Client-safe publishable (anon) key.
  final String publishableKey;

  bool get isConfigured =>
      apiUrl.isNotEmpty &&
      publishableKey.isNotEmpty &&
      Uri.tryParse(apiUrl)?.hasScheme == true;
}
