import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/app_providers.dart';

/// Runs the event resend scheduler for as long as it is in the widget tree:
/// starts it when it is first built, and tells it when the app goes to the
/// background or comes back.
///
/// It shows [child] and nothing of its own.
class EventResendHost extends ConsumerStatefulWidget {
  const EventResendHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<EventResendHost> createState() => _EventResendHostState();
}

class _EventResendHostState extends ConsumerState<EventResendHost> {
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    unawaited(_startScheduler());
  }

  /// A scheduler that cannot start, for example because the API base URL is
  /// not configured or the queue cannot be opened, is reported and left off.
  /// Nothing else in the app depends on it, so the app carries on without it.
  Future<void> _startScheduler() async {
    try {
      final scheduler = ref.read(eventResendSchedulerProvider);
      _lifecycle = AppLifecycleListener(
        onStateChange: scheduler.handleLifecycle,
      );
      final started = scheduler.start();
      // The listener reports only changes from now on, and [start] takes the
      // app to be in the foreground. The app may already be elsewhere, for
      // example in the background since before this was built.
      final current = WidgetsBinding.instance.lifecycleState;
      if (current != null) scheduler.handleLifecycle(current);
      await started;
    } catch (error, stackTrace) {
      // A scheduler that is not running has no use for lifecycle changes.
      _disposeLifecycle();
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'teku_dun',
          context: ErrorDescription(
            'while starting the event resend scheduler',
          ),
        ),
      );
    }
  }

  /// Disposing twice is an error, and the start can fail after [dispose].
  void _disposeLifecycle() {
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  @override
  void dispose() {
    _disposeLifecycle();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
