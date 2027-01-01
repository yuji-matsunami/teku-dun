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
/// One pass runs at a time. Triggers that fire while a pass is under way share
/// a single pass that starts once it has ended, and the backoff counts each
/// pass once, however many triggers asked for it.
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

  /// Whether a pass is under way.
  bool _passRunning = false;

  /// The pass asked for by triggers that fired while a pass was under way. It
  /// starts once that pass has ended.
  Completer<ResendReport>? _waitingPass;

  /// Whether [_waitingPass] was asked for through [resendNow].
  bool _waitingPassRequested = false;

  /// Starts the scheduler, treating the app as being in the foreground until
  /// [handleLifecycle] says otherwise.
  ///
  /// Rows left `sending` by an earlier run are put back to pending first (see
  /// [EventResendService.recoverInterrupted]), which also checks that the
  /// queue can be used. Then it starts listening for the device coming online
  /// and, if the app is still in the foreground, starts the periodic timer and
  /// the first pass, without waiting for that pass to finish. If the app went
  /// to the background while the rows were being put back, those two wait
  /// until it comes back.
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
  /// It runs whether or not the app is in the foreground. If a pass is already
  /// under way, it runs once that one has ended. If the service throws, the
  /// error is rethrown here once it has been treated as a pass that was cut
  /// short.
  Future<ResendReport> resendNow() => _requestPass(requested: true);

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
      // A scheduled retry means the last pass was cut short, and a pass under
      // way decides what comes next when it ends; either way the backoff
      // decides when to try again.
      if (_backoffTimer == null && !_passRunning) _startPass();
    });
  }

  /// Starts a pass for a trigger of the scheduler's own, where nobody is
  /// waiting for the result.
  void _startPass() {
    // A failure has already been dealt with by scheduling a retry.
    _requestPass(requested: false).ignore();
  }

  /// Runs a pass now, or once the pass under way has ended.
  ///
  /// Requests made while a pass is under way share one waiting pass. Unless
  /// one of them was [requested] through [resendNow], that pass is dropped if
  /// by then the app is no longer in the foreground or the scheduler has been
  /// disposed.
  Future<ResendReport> _requestPass({required bool requested}) {
    if (!_passRunning) return _runPass();
    _waitingPassRequested |= requested;
    return (_waitingPass ??= Completer<ResendReport>()).future;
  }

  Future<ResendReport> _runPass() async {
    _passRunning = true;
    // This pass takes the place of a scheduled retry.
    _cancelBackoff();
    final ResendReport report;
    try {
      report = await _service.resendPending();
    } catch (_) {
      _endPass(interrupted: true);
      rethrow;
    }
    _endPass(interrupted: report.interrupted);
    return report;
  }

  /// Decides what follows the pass that has just ended: the waiting pass if
  /// there is one, otherwise a retry if the pass was [interrupted].
  ///
  /// Either way the backoff moves on once per pass, so a pass that many
  /// triggers waited for counts as one failure.
  void _endPass({required bool interrupted}) {
    _passRunning = false;
    final delay = _advanceBackoff(interrupted: interrupted);

    final waiting = _waitingPass;
    final requested = _waitingPassRequested;
    _waitingPass = null;
    _waitingPassRequested = false;
    if (waiting != null) {
      // The waiting pass takes the place of a retry. Its trigger (coming
      // online, say) came after the pass that just ended had started.
      if (requested || _canStartAutomatically) {
        waiting.complete(_runPass());
      } else {
        // Only the scheduler's own triggers wait here, and none of them
        // looks at the report.
        waiting.complete(const ResendReport());
      }
      return;
    }

    if (delay != null && _canStartAutomatically) {
      _backoffTimer = Timer(delay, _startPass);
    }
  }

  /// Moves the backoff on after a pass and returns how long to wait before a
  /// retry, or null if the pass was not [interrupted] and needs none.
  Duration? _advanceBackoff({required bool interrupted}) {
    _cancelBackoff();
    if (!interrupted) {
      _backoff = _initialBackoff;
      return null;
    }

    final delay = _backoff;
    final doubled = delay * 2;
    _backoff = doubled > _maxBackoff ? _maxBackoff : doubled;
    return delay;
  }

  /// Whether a pass may start without anyone asking for it.
  bool get _canStartAutomatically => _phase == _Phase.running && _foreground;

  void _cancelBackoff() {
    _backoffTimer?.cancel();
    _backoffTimer = null;
  }
}
