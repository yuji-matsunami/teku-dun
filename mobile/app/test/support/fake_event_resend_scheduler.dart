import 'dart:ui' show AppLifecycleState;

import 'package:teku_dun/src/sync/event_resend_scheduler.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';

/// A scheduler that only records what it is told, so that a test can show the
/// app without opening the event queue or using the connectivity plugin.
///
/// Override `eventResendSchedulerProvider` with it in any widget test that
/// pumps `TekuDunApp` or `EventResendHost`.
class FakeEventResendScheduler implements EventResendScheduler {
  /// How often [start] was called.
  var startCount = 0;

  /// The states passed to [handleLifecycle], in order.
  final states = <AppLifecycleState>[];

  /// How often [resendNow] was called.
  var resendNowCount = 0;

  /// What [start] does.
  Future<void> Function() onStart = () async {};

  /// What [resendNow] answers.
  Future<ResendReport> Function() onResendNow = () async =>
      const ResendReport();

  @override
  Future<void> start() {
    startCount++;
    return onStart();
  }

  @override
  void handleLifecycle(AppLifecycleState state) => states.add(state);

  @override
  Future<ResendReport> resendNow() {
    resendNowCount++;
    return onResendNow();
  }

  @override
  Future<void> dispose() async {}
}
