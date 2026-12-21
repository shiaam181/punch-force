import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_animated_login/flutter_animated_login.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/punch_logic.dart';
import '../auth/auth_service.dart';
import 'location_service.dart';
import 'punch_service.dart';
import 'scanner_api.dart';

/// Camera scanner + attendance result with audio feedback & professional error cards.
class ScannerScreen extends StatefulWidget {
  const ScannerScreen({
    super.key,
    required this.auth,
    required this.punch,
    this.operatorProjectIds = const <String>{},
  });

  final AuthService auth;
  final PunchService punch;
  final Set<String> operatorProjectIds;

  @override
  State<ScannerScreen> createState() => _ScannerScreenState();
}

class _ScannerScreenState extends State<ScannerScreen>
    with WidgetsBindingObserver {
  final _controller = MobileScannerController(
    formats: [BarcodeFormat.qrCode],
  );
  final AudioPlayer _audioPlayer = AudioPlayer();

  bool _paused = false;
  bool _busy = false;
  String? _status;
  String? _error;
  String? _errorTitle;
  PunchResult? _result;
  LookupResult? _lookup;
  DateTime? _clockInAt;
  bool _uncertain = false;
  bool _missedPunchYesterday = false;
  bool _showOpenSettings = false;

  Timer? _clockTimer;
  Timer? _autoResetTimer;
  Timer? _gpsWarmTimer;
  DateTime _now = DateTime.now();

  String _companyName = 'Punch Force';

  void _startGpsWarmTimer() {
    _gpsWarmTimer?.cancel();
    unawaited(widget.punch.warmUpLocation());
    _gpsWarmTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) {
        unawaited(widget.punch.warmUpLocation());
      }
    });
  }

  void _stopGpsWarmTimer() {
    _gpsWarmTimer?.cancel();
    _gpsWarmTimer = null;
  }

  @override
  void initState() {
    super.initState();
    widget.punch.setActiveProjectIds(widget.operatorProjectIds);
    unawaited(widget.punch.prefetchGpsLocationTagging());
    _startGpsWarmTimer();
    WidgetsBinding.instance.addObserver(this);
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() => _now = DateTime.now());
      }
    });
  }

  @override
  void didUpdateWidget(covariant ScannerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.operatorProjectIds != widget.operatorProjectIds) {
      widget.punch.setActiveProjectIds(widget.operatorProjectIds);
      unawaited(widget.punch.prefetchGpsLocationTagging());
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _autoResetTimer?.cancel();
    _stopGpsWarmTimer();
    _audioPlayer.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _stopGpsWarmTimer();
      unawaited(_safeStopCamera());
    } else if (state == AppLifecycleState.resumed) {
      _startGpsWarmTimer();
      if (!_paused) {
        unawaited(_safeStartCamera());
      }
    }
  }

  Future<void> _safeStartCamera() async {
    try {
      await _controller.start();
    } catch (_) {
      // Camera may be unavailable (permission denied or tearing down).
    }
  }

  Future<void> _safeStopCamera() async {
    try {
      await _controller.stop();
    } catch (_) {
      // Ignore stop errors while paused/disposing.
    }
  }

  Future<void> _playBeepSound() async {
    try {
      await _audioPlayer.stop();
      await _audioPlayer.play(AssetSource('audio/beep.mp3'));
    } catch (e) {
      debugPrint('Audio play beep error: $e');
    } finally {
      HapticFeedback.heavyImpact();
    }
  }

  Future<void> _playInvalidSound() async {
    try {
      await _audioPlayer.stop();
      await _audioPlayer.play(AssetSource('audio/INVALID.mp3'));
    } catch (e) {
      debugPrint('Audio play invalid error: $e');
    } finally {
      HapticFeedback.vibrate();
    }
  }

  String _cleanErrorMessage(dynamic error) {
    if (error is LookupFailure) {
      return punchErrorMessage(error.error);
    }
    if (error is PunchFailure) {
      return punchErrorMessage(error.error, distanceM: error.distanceM);
    }
    if (error is LocationUnavailable) {
      return error.permanentlyDenied
          ? 'Location permission is permanently denied. Enable it in Settings.'
          : 'Location permission is required for attendance punches.';
    }
    if (error is ApiException) {
      final msg = error.message.toLowerCase();
      if (msg.contains('socketexception') ||
          msg.contains('failed host lookup') ||
          msg.contains('connection lost') ||
          msg.contains('network') ||
          msg.contains('no address associated')) {
        return 'No internet connection. Please check your network and retry.';
      }
      if (error.isAuth) return 'Not authorized. Please sign in again.';
      return error.message;
    }
    final str = error.toString().toLowerCase();
    if (str.contains('socketexception') ||
        str.contains('clientexception') ||
        str.contains('failed host lookup') ||
        str.contains('no address associated')) {
      return 'No internet connection. Please check your network and retry.';
    }
    if (str.contains('invalid') || str.contains('qr')) {
      return 'Invalid QR Code';
    }
    return 'Unable to process scan. Please try again.';
  }

  String _errorHeaderTitle(dynamic error) {
    if (error is LookupFailure) {
      return switch (error.error) {
        PunchError.invalidQr => 'Invalid Card',
        PunchError.inactiveEmployee => 'Inactive Employee',
        PunchError.notAuthorized => 'Session Expired',
        _ => 'Card Error',
      };
    }
    if (error is PunchFailure) {
      return switch (error.error) {
        PunchError.outsideGeofence => 'Outside Site',
        PunchError.gpsRequired => 'Location Required',
        PunchError.alreadyClockedIn => 'Already Clocked In',
        PunchError.noOpenSession => 'No Open Session',
        PunchError.inactiveEmployee => 'Inactive Employee',
        PunchError.invalidQr => 'Invalid Card',
        PunchError.notAuthorized => 'Session Expired',
        _ => 'Punch Error',
      };
    }
    if (error is LocationUnavailable) {
      return 'Location Required';
    }
    if (error is ApiException) {
      if (error.isAuth) return 'Session Expired';
      if (error.isUncertain) return 'Network Warning';
      return 'Connection Error';
    }
    final str = error.toString().toLowerCase();
    if (str.contains('socketexception') ||
        str.contains('clientexception') ||
        str.contains('failed host lookup') ||
        str.contains('connection')) {
      return 'Connection Error';
    }
    return 'Scan Error';
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_paused || _busy) return;
    final raw = capture.barcodes.firstOrNull?.rawValue;
    if (raw == null || raw.isEmpty) return;

    _autoResetTimer?.cancel();

    setState(() {
      _paused = true;
      _busy = true;
      _status = 'Checking card…';
      _error = null;
      _errorTitle = null;
      _result = null;
      _lookup = null;
      _clockInAt = null;
      _uncertain = false;
      _missedPunchYesterday = false;
      _showOpenSettings = false;
    });

    try {
      final outcome = await widget.punch.punch(
        raw,
        onStatus: (status) {
          if (mounted && _busy) {
            setState(() => _status = status);
          }
        },
      );
      final result = outcome.result;
      if (!mounted) return;

      if (outcome.lookup.siteName != null && outcome.lookup.siteName!.isNotEmpty) {
        _companyName = outcome.lookup.siteName!;
      }

      // Primary source is lookup_qr state ('missing_clock_out'), since
      // operators cannot read attendance_events via ordinary SELECT.
      final missedYesterday = isMissedClockOutState(outcome.lookup.state);
      final isOut = punchTypeForState(outcome.lookup.state) == PunchType.clockOut;

      _playBeepSound();

      setState(() {
        _lookup = outcome.lookup;
        _result = result;
        _clockInAt = outcome.clockInAt;
        _missedPunchYesterday = missedYesterday;
        _busy = false;
      });

      _autoResetTimer = Timer(
        Duration(milliseconds: (missedYesterday || isOut) ? 3200 : 2000),
        () {
          if (mounted) {
            _scanAgain();
          }
        },
      );
    } on LocationUnavailable catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _showOpenSettings = e.permanentlyDenied;
        _busy = false;
      });
      _scheduleAutoResetOnError(4500);
    } on LookupFailure catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(3500);
    } on PunchFailure catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(4000);
    } on UncertainPunch catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _uncertain = true;
        _errorTitle = 'Network Warning';
        _error = '${e.message} Nothing was shown as recorded.';
        _busy = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      if (e.isAuth) {
        final ok = await widget.auth.refreshSession();
        if (!mounted) return;
        if (!ok) {
          await widget.auth.signOut();
          return;
        }
        setState(() {
          _errorTitle = 'Session Refreshed';
          _error = 'Please scan again.';
          _busy = false;
        });
        _scheduleAutoResetOnError(2500);
        return;
      }
      setState(() {
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(3500);
    } catch (e, st) {
      debugPrint('Unhandled scan error: $e\n$st');
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _errorTitle = 'Scan Error';
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(4000);
    }
  }

  void _scheduleAutoResetOnError(int milliseconds) {
    _autoResetTimer?.cancel();
    _autoResetTimer = Timer(Duration(milliseconds: milliseconds), () {
      if (mounted && !_uncertain) {
        _scanAgain();
      }
    });
  }

  Future<void> _retryUncertain() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = 'Retrying same punch…';
      _error = null;
      _errorTitle = null;
    });
    try {
      final outcome = await widget.punch.retryPending();
      if (!mounted) return;
      if (outcome.lookup.siteName != null && outcome.lookup.siteName!.isNotEmpty) {
        _companyName = outcome.lookup.siteName!;
      }
      final missedYesterday = isMissedClockOutState(outcome.lookup.state);
      final isOut = punchTypeForState(outcome.lookup.state) == PunchType.clockOut;
      _playBeepSound();
      setState(() {
        _lookup = outcome.lookup;
        _result = outcome.result;
        _clockInAt = outcome.clockInAt;
        _missedPunchYesterday = missedYesterday;
        _uncertain = false;
        _busy = false;
      });
      _autoResetTimer = Timer(
        Duration(milliseconds: (missedYesterday || isOut) ? 4200 : 3200),
        () {
          if (mounted) _scanAgain();
        },
      );
    } on UncertainPunch catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _uncertain = true;
        _errorTitle = 'Network Warning';
        _error = e.message;
        _busy = false;
      });
    } on PunchFailure catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _uncertain = false;
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(4000);
    } on ApiException catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      if (e.isAuth) {
        final ok = await widget.auth.refreshSession();
        if (!mounted) return;
        if (!ok) {
          await widget.auth.signOut();
          return;
        }
        setState(() {
          _uncertain = true;
          _errorTitle = 'Session Refreshed';
          _error = 'Tap Retry Same Punch to finish recording.';
          _busy = false;
        });
        return;
      }
      setState(() {
        _uncertain = false;
        _errorTitle = _errorHeaderTitle(e);
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(3500);
    } catch (e) {
      if (!mounted) return;
      _playInvalidSound();
      setState(() {
        _uncertain = false;
        _errorTitle = 'Retry Failed';
        _error = _cleanErrorMessage(e);
        _busy = false;
      });
      _scheduleAutoResetOnError(3000);
    }
  }

  Future<void> _discardUncertainAndScanAgain() async {
    await widget.punch.clearPending();
    if (!mounted) return;
    _scanAgain();
  }

  void _scanAgain() {
    if (_busy) return;
    _autoResetTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _paused = false;
      _status = null;
      _error = null;
      _errorTitle = null;
      _result = null;
      _lookup = null;
      _clockInAt = null;
      _uncertain = false;
      _missedPunchYesterday = false;
      _showOpenSettings = false;
    });
    if (!_controller.value.isRunning) {
      unawaited(_safeStartCamera());
    }
  }

  Future<void> _signOut() async {
    _autoResetTimer?.cancel();
    _stopGpsWarmTimer();
    if (mounted) {
      setState(() {
        _lookup = null;
        _result = null;
        _clockInAt = null;
        _error = null;
        _errorTitle = null;
        _uncertain = false;
        _missedPunchYesterday = false;
        _showOpenSettings = false;
        _companyName = 'Punch Force';
      });
    }
    await _safeStopCamera();
    await widget.punch.clearSessionCache();
    await widget.auth.signOut();
  }

  String _formatTime(DateTime dt) => formatPunchTime(dt);

  String _formatDate(DateTime dt) {
    final local = dt.toLocal();
    const weekdays = [
      'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'
    ];
    const months = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December'
    ];
    final weekday = weekdays[local.weekday - 1];
    final day = local.day;
    final month = months[local.month - 1];
    final year = local.year;
    return '$weekday, $day $month $year';
  }

  void _showSettingsModal() {
    final user = widget.auth.currentUser;
    final email = user?.email ?? 'Operator';
    final metadata = user?.userMetadata ?? {};
    final fullName = metadata['full_name'] as String? ??
        metadata['name'] as String? ??
        (email.contains('@') ? email.split('@').first : 'Staff Operator');

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SingleChildScrollView(
        child: Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Pull Bar
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 16),

              TitleWidget(
                title: 'Settings & Account',
                subtitle: 'Operator session & app settings',
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.teal.shade50,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.person_rounded,
                    size: 48,
                    color: Colors.teal.shade700,
                  ),
                ),
              ),

              // Operator Details Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                child: Column(
                  children: [
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: CircleAvatar(
                        backgroundColor: Colors.teal.shade700,
                        child: Text(
                          fullName.isNotEmpty ? fullName[0].toUpperCase() : 'O',
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      title: Text(
                        fullName,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
                      subtitle: Text(email),
                      trailing: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.teal.shade100,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          'Operator',
                          style: TextStyle(
                            color: Colors.teal.shade900,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                    const Divider(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Current Site',
                          style: TextStyle(color: Colors.grey.shade700),
                        ),
                        Text(
                          _companyName,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'App Version',
                          style: TextStyle(color: Colors.grey.shade700),
                        ),
                        const Text(
                          'Punch Force v0.1.6+10',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 24),

              // Action Buttons
              SizedBox(
                width: double.infinity,
                height: 48,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _scanAgain();
                  },
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Reset Scanner Camera'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.teal.shade700,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
              ),

              const SizedBox(height: 12),

              SizedBox(
                width: double.infinity,
                height: 48,
                child: OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _signOut();
                  },
                  icon: const Icon(Icons.logout_rounded),
                  label: const Text('Sign Out'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.redAccent,
                    side: const BorderSide(color: Colors.redAccent),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
              ),

              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Determine Punch Action (In vs Out)
    final actionType = _lookup != null ? punchTypeForState(_lookup!.state) : null;
    final isClockIn = actionType == PunchType.clockIn;

    return Scaffold(
      backgroundColor: const Color(0xFFF3F7F5),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            children: [
              // Top Side Navigation Bar
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: Colors.teal.shade100),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.teal.withValues(alpha: 0.08),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.teal.shade50,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.location_on_rounded,
                        color: Colors.teal.shade700,
                        size: 22,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _companyName,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF073B3A),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    InkWell(
                      onTap: _showSettingsModal,
                      borderRadius: BorderRadius.circular(16),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.teal.shade50,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: Colors.teal.shade200),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.settings_outlined,
                              size: 18,
                              color: Colors.teal.shade800,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Settings',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: Colors.teal.shade900,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 16),

              // Bolder & Bigger Digital Clock Display
              Text(
                _formatTime(_now),
                style: const TextStyle(
                  fontSize: 64,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF073B3A),
                  letterSpacing: 1.5,
                  height: 1.0,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _formatDate(_now),
                style: TextStyle(
                  fontSize: 15,
                  color: Colors.grey.shade700,
                  fontWeight: FontWeight.w600,
                ),
              ),

              const SizedBox(height: 16),

              // Expanded Camera Scanner Viewport
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.black,
                      borderRadius: BorderRadius.circular(24),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.15),
                          blurRadius: 16,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Stack(
                      children: [
                        // Open Camera Feed
                        Positioned.fill(
                          child: MobileScanner(
                            controller: _controller,
                            onDetect: _onDetect,
                            errorBuilder: (context, error) => Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.videocam_off_rounded,
                                      color: Colors.grey,
                                      size: 48,
                                    ),
                                    const SizedBox(height: 12),
                                    const Text(
                                      'Camera is not available.\nPlease allow camera permission.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(color: Colors.white),
                                    ),
                                    const SizedBox(height: 16),
                                    ElevatedButton(
                                      onPressed: () => openAppSettings(),
                                      child: const Text('Open settings'),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),

                        // Top Instruction Banner
                        Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 16,
                            ),
                            color: Colors.black54,
                            child: const Row(
                              children: [
                                Icon(
                                  Icons.qr_code_scanner_rounded,
                                  color: Colors.tealAccent,
                                  size: 20,
                                ),
                                SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    'Scan Your Card — hold steady inside frame',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),

                        // Processing Overlay
                        if (_busy)
                          Container(
                            color: Colors.black54,
                            child: Center(
                              child: Container(
                                padding: const EdgeInsets.all(20),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const CircularProgressIndicator(
                                      valueColor:
                                          AlwaysStoppedAnimation<Color>(Colors.teal),
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      _status ?? 'Recording punch...',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),

                        // Centered Punch Result Card (In / Out Status)
                        if (_result != null && _lookup != null)
                          Center(
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 24),
                              clipBehavior: Clip.antiAlias,
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(20),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.25),
                                    blurRadius: 20,
                                    offset: const Offset(0, 8),
                                  ),
                                ],
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Header Banner (GREEN for IN, RED for OUT)
                                  Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 14,
                                      horizontal: 20,
                                    ),
                                    color: isClockIn
                                        ? const Color(0xFF2E7D32)
                                        : const Color(0xFFFF5252),
                                    child: Text(
                                      _lookup!.fullName,
                                      textAlign: TextAlign.left,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 22,
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                  ),

                                  // Body
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 20,
                                      horizontal: 22,
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              isClockIn
                                                  ? Icons.login_rounded
                                                  : Icons.logout_rounded,
                                              size: 48,
                                              color: isClockIn
                                                  ? const Color(0xFF2E7D32)
                                                  : const Color(0xFFFF5252),
                                            ),
                                            const SizedBox(width: 16),
                                            Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  isClockIn ? 'In' : 'Out',
                                                  style: TextStyle(
                                                    fontSize: 28,
                                                    fontWeight: FontWeight.bold,
                                                    height: 1.1,
                                                    color: isClockIn
                                                        ? const Color(0xFF2E7D32)
                                                        : const Color(0xFFFF5252),
                                                  ),
                                                ),
                                                Text(
                                                  _formatTime(_result!.occurredAt),
                                                  style: TextStyle(
                                                    fontSize: 28,
                                                    fontWeight: FontWeight.bold,
                                                    height: 1.15,
                                                    color: isClockIn
                                                        ? const Color(0xFF2E7D32)
                                                        : const Color(0xFFFF5252),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                        if (!isClockIn) ...[
                                          const SizedBox(height: 16),
                                          if (_clockInAt != null) ...[
                                            _buildTimeDetailRow(
                                              'In:',
                                              formatPunchDateTime(_clockInAt!),
                                            ),
                                            const SizedBox(height: 6),
                                          ],
                                          _buildTimeDetailRow(
                                            'Out:',
                                            formatPunchDateTime(_result!.occurredAt),
                                          ),
                                          if (_clockInAt != null) ...[
                                            const SizedBox(height: 12),
                                            Text(
                                              'Hours',
                                              style: TextStyle(
                                                fontSize: 18,
                                                fontWeight: FontWeight.w700,
                                                color: Colors.grey.shade700,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              formatWorkedHours(
                                                _clockInAt!,
                                                _result!.occurredAt,
                                              ),
                                              style: const TextStyle(
                                                fontSize: 32,
                                                fontWeight: FontWeight.w800,
                                                color: Color(0xFF1565C0),
                                                height: 1.1,
                                              ),
                                            ),
                                          ],
                                        ],
                                        if (_missedPunchYesterday) ...[
                                          const SizedBox(height: 12),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 8,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.amber.shade50,
                                              borderRadius: BorderRadius.circular(12),
                                              border: Border.all(
                                                color: Colors.amber.shade300,
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  Icons.warning_amber_rounded,
                                                  color: Colors.amber.shade900,
                                                  size: 20,
                                                ),
                                                const SizedBox(width: 8),
                                                Flexible(
                                                  child: Text(
                                                    'Missed punch-out yesterday',
                                                    style: TextStyle(
                                                      color: Colors.amber.shade900,
                                                      fontWeight: FontWeight.bold,
                                                      fontSize: 13,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                        if (_result!.duplicate) ...[
                                          const SizedBox(height: 10),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.teal.shade50,
                                              borderRadius: BorderRadius.circular(12),
                                              border: Border.all(
                                                color: Colors.teal.shade200,
                                              ),
                                            ),
                                            child: Text(
                                              'Already recorded',
                                              style: TextStyle(
                                                color: Colors.teal.shade900,
                                                fontWeight: FontWeight.w600,
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),

                        // Professional Error Popup Card (Matching Reference Screenshot 1)
                        if (_error != null && !_busy)
                          Center(
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 24),
                              clipBehavior: Clip.antiAlias,
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(20),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.3),
                                    blurRadius: 24,
                                    offset: const Offset(0, 8),
                                  ),
                                ],
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Top Red Header Banner
                                  Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 14,
                                      horizontal: 20,
                                    ),
                                    color: const Color(0xFFFF5252),
                                    child: Text(
                                      _errorTitle ?? 'Invalid Card',
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 22,
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 0.5,
                                      ),
                                    ),
                                  ),

                                  // Body: Warning Icon + Clean Friendly Error Message + Recovery Actions
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 24,
                                      horizontal: 20,
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Container(
                                              padding: const EdgeInsets.all(12),
                                              decoration: BoxDecoration(
                                                color: const Color(0xFFFF5252).withValues(alpha: 0.15),
                                                shape: BoxShape.circle,
                                              ),
                                              child: const Icon(
                                                Icons.warning_amber_rounded,
                                                color: Color(0xFFFF5252),
                                                size: 40,
                                              ),
                                            ),
                                            const SizedBox(width: 16),
                                            Flexible(
                                              child: Text(
                                                _error!,
                                                style: const TextStyle(
                                                  fontSize: 18,
                                                  fontWeight: FontWeight.bold,
                                                  color: Color(0xFF2C1014),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        if (_uncertain) ...[
                                          const SizedBox(height: 20),
                                          SizedBox(
                                            width: double.infinity,
                                            height: 44,
                                            child: FilledButton.icon(
                                              onPressed: _retryUncertain,
                                              icon: const Icon(Icons.refresh_rounded),
                                              label: const Text('Retry Same Punch'),
                                              style: FilledButton.styleFrom(
                                                backgroundColor: Colors.teal.shade700,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          TextButton(
                                            onPressed: _discardUncertainAndScanAgain,
                                            child: const Text('Cancel & Scan Again'),
                                          ),
                                        ] else if (_showOpenSettings) ...[
                                          const SizedBox(height: 16),
                                          FilledButton.icon(
                                            onPressed: () => openAppSettings(),
                                            icon: const Icon(Icons.settings_rounded),
                                            label: const Text('Open Settings'),
                                            style: FilledButton.styleFrom(
                                              backgroundColor: Colors.teal.shade700,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTimeDetailRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w500,
            color: Colors.grey.shade600,
          ),
        ),
        Text(
          value,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: Color(0xFF1F2937),
          ),
        ),
      ],
    );
  }
}
