import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'event_resend_service.dart';
import 'network_signal.dart';

enum _Phase { created, starting, running, disposed }

/// Decides when [EventResendService] runs a pass: on startup, when the device
/// comes back online, when the app returns to the foreground, on a timer while
/// it is there, and on request. After a pass that was cut short by a failure
/// worth retrying, it also schedules another one, a little later each time.
///
/// Nothing is started from the background: timers cannot be relied on there,
/// and sending from the background is a separate piece of work. [resendNow] is
/// the exception, since someone asked for it.
///
/// The service runs one pass at a time, so triggers that fire close together
/// do no harm; each one just asks for a pass.
class EventResendScheduler {
  /// Creates a scheduler for [_service] that listens to [_network].
  ///
  /// While the app is in the foreground a pass starts every [periodicInterval].
  /// After a pass that was cut short, or that failed with an error, the next
  /// one is scheduled [initialBackoff] later, then twice as long each time that
  /// happens again, up to [maxBackoff]. A pass that is not cut short starts
  /// over from [initialBackoff]. There is no limit on the number of retries.
  ///
  /// While a retry is scheduled, the periodic timer does not start passes,
  /// so the wait really grows to [maxBackoff] while the server stays out of
  /// reach. Coming online, returning to the foreground and [resendNow] still
  /// start a pass at once, in place of the scheduled retry.
  EventResendScheduler(
    this._service,
    this._network, {
    this._periodicInterval = const Duration(minutes: 1),
    this._initialBackoff = const Duration(seconds: 5),
    this._maxBackoff = const Duration(minutes: 5),
  }) : _backoff = _initialBackoff;

  final EventResendService _service;
  final NetworkSignal _network;
  final Duration _periodicInterval;
  final Duration _initialBackoff;
  final Duration _maxBackoff;

  _Phase _phase = _Phase.created;

  /// Whether the app is in the foreground. It is taken to be from [start] on,
  /// until [handleLifecycle] says otherwise.
  bool _foreground = false;

  /// How long to wait before the next scheduled pass, if the one now running
  /// is cut short.
  Duration _backoff;

  StreamSubscription<void>? _onlineSubscription;
  Timer? _periodicTimer;
  Timer? _backoffTimer;

  /// Starts the scheduler, treating the app as being in the foreground until
  /// [handleLifecycle] says otherwise.
  ///
  /// Rows left `sending` by an earlier run are put back to pending first (see
  /// [EventResendService.recoverInterrupted]), as that has to happen before
  /// the first send. Then it starts listening for the device coming online and,
  /// if the app is still in the foreground, starts the periodic timer and the
  /// first pass, without waiting for that pass to finish. If the app went to the
  /// background while the rows were being put back, those two wait until it
  /// comes back.
  ///
  /// Call it once. If recovering fails, the error is thrown and the scheduler
  /// does not run; it cannot be started again.
  Future<void> start() async {
    if (_phase != _Phase.created) {
      throw StateError('The scheduler can only be started once.');
    }
    _phase = _Phase.starting;
    _foreground = true;
    await _service.recoverInterrupted();
    if (_phase == _Phase.disposed) return;

    _phase = _Phase.running;
    _onlineSubscription = _network.onOnline.listen(
      (_) {
        if (_foreground) _startPass();
      },
      // The signal is only a hint, and the periodic timer and the other
      // triggers still work without it.
      onError: (Object _) {},
    );
    if (_foreground) {
      _startPeriodicTimer();
      _startPass();
    }
  }

  /// Tells the scheduler that the app moved to [state], as reported by an
  /// `AppLifecycleListener`.
  ///
  /// On [AppLifecycleState.resumed] a pass starts and the periodic timer runs
  /// again. On [AppLifecycleState.paused], [AppLifecycleState.hidden] and
  /// [AppLifecycleState.detached] the periodic timer and any scheduled retry
  /// are cancelled.
  ///
  /// Ignored before [start] is called and after [dispose]. While [start] is
  /// still putting rows back to pending, only whether the app is in the
  /// foreground is noted, and [start] acts on it when it gets that far.
  void handleLifecycle(AppLifecycleState state) {
    if (_phase != _Phase.starting && _phase != _Phase.running) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _foreground = true;
        // While starting, [start] does this once it has finished.
        if (_phase == _Phase.running) {
          _startPeriodicTimer();
          _startPass();
        }
      case AppLifecycleState.paused ||
          AppLifecycleState.hidden ||
          AppLifecycleState.detached:
        _foreground = false;
        _periodicTimer?.cancel();
        _periodicTimer = null;
        _cancelBackoff();
      case AppLifecycleState.inactive:
        // A passing state, such as a dialog or an incoming call, in which the
        // app can still be on screen.
        break;
    }
  }

  /// Runs a pass now, without waiting for a scheduled retry, and returns what
  /// came of it. Its result is treated like that of any other pass, so a retry
  /// may be scheduled after it.
  ///
  /// It runs whether or not the app is in the foreground. If the service
  /// throws, the error is rethrown here once it has been treated as a pass
  /// that was cut short.
  Future<ResendReport> resendNow() => _runPass();

  /// Stops listening and cancels the timers.
  ///
  /// A pass that is already running is not interrupted, but nothing is
  /// scheduled after it.
  Future<void> dispose() async {
    _phase = _Phase.disposed;
    _foreground = false;
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _cancelBackoff();
    final subscription = _onlineSubscription;
    _onlineSubscription = null;
    await subscription?.cancel();
  }

  void _startPeriodicTimer() {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(_periodicInterval, (_) {
      // A scheduled retry means the last pass was cut short; the backoff
      // decides when to try again.
      if (_backoffTimer == null) _startPass();
    });
  }

  /// Starts a pass for a trigger of the scheduler's own, where nobody is
  /// waiting for the result.
  void _startPass() {
    // A failure has already been dealt with by scheduling a retry.
    _runPass().ignore();
  }

  Future<ResendReport> _runPass() async {
    // This pass takes the place of a scheduled retry.
    _cancelBackoff();
    final ResendReport report;
    try {
      report = await _service.resendPending();
    } catch (_) {
      _planRetry(interrupted: true);
      rethrow;
    }
    _planRetry(interrupted: report.interrupted);
    return report;
  }

  void _planRetry({required bool interrupted}) {
    _cancelBackoff();
    if (!interrupted) {
      _backoff = _initialBackoff;
      return;
    }

    final delay = _backoff;
    final doubled = delay * 2;
    _backoff = doubled > _maxBackoff ? _maxBackoff : doubled;
    if (_phase == _Phase.running && _foreground) {
      _backoffTimer = Timer(delay, _startPass);
    }
  }

  void _cancelBackoff() {
    _backoffTimer?.cancel();
    _backoffTimer = null;
  }
}
