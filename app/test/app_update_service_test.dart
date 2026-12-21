import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:punch_force/core/app_update_service.dart';

AppUpdateInfo _info({
  required UpdateAvailability availability,
  bool immediateAllowed = false,
  bool flexibleAllowed = false,
}) =>
    AppUpdateInfo(
      updateAvailability: availability,
      immediateUpdateAllowed: immediateAllowed,
      immediateAllowedPreconditions: null,
      flexibleUpdateAllowed: flexibleAllowed,
      flexibleAllowedPreconditions: null,
      availableVersionCode: 10,
      installStatus: InstallStatus.unknown,
      packageName: 'com.lerify.scanner.lerify_scanner',
      clientVersionStalenessDays: 0,
      updatePriority: 5,
    );

void main() {
  test('triggers immediate update when update is available and allowed', () async {
    var immediateCalls = 0;
    var flexibleCalls = 0;
    final service = AppUpdateService(
      isAndroid: () => true,
      checkForUpdate: () async => _info(
        availability: UpdateAvailability.updateAvailable,
        immediateAllowed: true,
        flexibleAllowed: true,
      ),
      performImmediateUpdate: () async {
        immediateCalls++;
        return AppUpdateResult.success;
      },
      startFlexibleUpdate: () async {
        flexibleCalls++;
        return AppUpdateResult.success;
      },
    );

    await service.checkAndPrompt();
    expect(immediateCalls, 1);
    expect(flexibleCalls, 0);
  });

  test('resumes developer-triggered update already in progress', () async {
    var immediateCalls = 0;
    final service = AppUpdateService(
      isAndroid: () => true,
      checkForUpdate: () async => _info(
        availability: UpdateAvailability.developerTriggeredUpdateInProgress,
      ),
      performImmediateUpdate: () async {
        immediateCalls++;
        return AppUpdateResult.success;
      },
    );

    await service.checkAndPrompt();
    expect(immediateCalls, 1);
  });

  test('falls back to flexible update and completes when immediate disallowed', () async {
    var flexibleCalls = 0;
    var completedCalls = 0;
    final service = AppUpdateService(
      isAndroid: () => true,
      checkForUpdate: () async => _info(
        availability: UpdateAvailability.updateAvailable,
        immediateAllowed: false,
        flexibleAllowed: true,
      ),
      startFlexibleUpdate: () async {
        flexibleCalls++;
        return AppUpdateResult.success;
      },
      completeFlexibleUpdate: () async {
        completedCalls++;
      },
    );

    await service.checkAndPrompt();
    expect(flexibleCalls, 1);
    expect(completedCalls, 1);
  });

  test('does nothing when no update available or on non-Android', () async {
    var checkCalls = 0;
    var immediateCalls = 0;
    final iosService = AppUpdateService(
      isAndroid: () => false,
      checkForUpdate: () async {
        checkCalls++;
        return _info(availability: UpdateAvailability.updateAvailable, immediateAllowed: true);
      },
      performImmediateUpdate: () async {
        immediateCalls++;
        return AppUpdateResult.success;
      },
    );
    await iosService.checkAndPrompt();
    expect(checkCalls, 0);
    expect(immediateCalls, 0);

    final upToDate = AppUpdateService(
      isAndroid: () => true,
      checkForUpdate: () async => _info(availability: UpdateAvailability.updateNotAvailable),
      performImmediateUpdate: () async {
        immediateCalls++;
        return AppUpdateResult.success;
      },
    );
    await upToDate.checkAndPrompt();
    expect(immediateCalls, 0);
  });

  test('swallows Play Store errors cleanly and throttles repeated checks', () async {
    var checkCalls = 0;
    var now = DateTime.utc(2026, 12, 21, 10, 0);
    final failingService = AppUpdateService(
      isAndroid: () => true,
      checkForUpdate: () async => throw Exception('not installed from Play'),
    );
    await failingService.checkAndPrompt();

    final throttled = AppUpdateService(
      isAndroid: () => true,
      now: () => now,
      checkForUpdate: () async {
        checkCalls++;
        return _info(availability: UpdateAvailability.updateNotAvailable);
      },
    );
    await throttled.checkAndPrompt();
    now = now.add(const Duration(minutes: 5));
    await throttled.checkAndPrompt();
    expect(checkCalls, 1);

    now = now.add(const Duration(minutes: 31));
    await throttled.checkAndPrompt();
    expect(checkCalls, 2);
  });
}
