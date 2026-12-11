import 'package:flutter/material.dart';
import 'package:flutter_animated_login/flutter_animated_login.dart';

/// Animated loading / buffering screen for Punch Force app.
/// Renders a gradient background with an animated centered card.
class BufferingScreen extends StatefulWidget {
  const BufferingScreen({
    super.key,
    this.title = 'Punch Force',
    this.message = 'Loading...',
    this.showRetry = false,
    this.onRetry,
    this.showSignOut = false,
    this.onSignOut,
  });

  final String title;
  final String message;
  final bool showRetry;
  final VoidCallback? onRetry;
  final bool showSignOut;
  final VoidCallback? onSignOut;

  @override
  State<BufferingScreen> createState() => _BufferingScreenState();
}

class _BufferingScreenState extends State<BufferingScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _pulseAnim;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.92, end: 1.08).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PageWidget(
      config: PageConfig(
        colors: [
          Colors.teal.shade900,
          Colors.teal.shade600,
          Colors.teal.shade400,
        ],
        useSafeArea: true,
      ),
      builder: (context, constraints) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ScaleTransition(
            scale: _pulseAnim,
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: Colors.teal.withValues(alpha: 0.3),
                    blurRadius: 24,
                    spreadRadius: 4,
                  ),
                ],
              ),
              child: Image.asset(
                'assets/punch-force-logo.png',
                height: 56,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => Icon(
                  Icons.qr_code_scanner_rounded,
                  size: 52,
                  color: Colors.teal.shade800,
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          Text(
            widget.title,
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: Colors.teal.shade900,
                ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          Text(
            widget.message,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Colors.grey.shade700,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 28),
          if (!widget.showRetry && !widget.showSignOut)
            const SizedBox(
              width: 32,
              height: 32,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                valueColor: AlwaysStoppedAnimation<Color>(Colors.teal),
              ),
            ),
          if (widget.showRetry) ...[
            FilledButton.icon(
              onPressed: widget.onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Retry'),
              style: FilledButton.styleFrom(
                backgroundColor: Colors.teal.shade700,
                minimumSize: const Size(160, 44),
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (widget.showSignOut)
            TextButton.icon(
              onPressed: widget.onSignOut,
              icon: const Icon(Icons.logout_rounded),
              label: const Text('Sign Out'),
              style: TextButton.styleFrom(
                foregroundColor: Colors.redAccent,
              ),
            ),
        ],
      ),
    );
  }
}
