import '../data/local/app_database.dart';
import '../data/local/event_queue_repository.dart';
import 'walk_event_sender.dart';

/// What one pass of [EventResendService.resendPending] did.
class ResendReport {
  const ResendReport({
    this.sent = 0,
    this.retryable = 0,
    this.rejected = 0,
    this.interrupted = false,
  });

  /// How many sends the server accepted.
  final int sent;

  /// How many sends failed in a way worth retrying. Those events are pending
  /// again. This includes events whose session the server did not know.
  final int retryable;

  /// How many sends the server refused for good. Those events are rejected.
  final int rejected;

  /// Whether the pass gave up before going through the whole queue, because a
  /// send failed in a way worth retrying. The next send would most likely fail
  /// the same way, so the caller should wait a while before another pass.
  final bool interrupted;

  @override
  bool operator ==(Object other) {
    return other is ResendReport &&
        other.sent == sent &&
        other.retryable == retryable &&
        other.rejected == rejected &&
        other.interrupted == interrupted;
  }

  @override
  int get hashCode => Object.hash(sent, retryable, rejected, interrupted);

  @override
  String toString() {
    return 'ResendReport(sent: $sent, retryable: $retryable, '
        'rejected: $rejected, interrupted: $interrupted)';
  }
}

/// Sends the events waiting in the on-device queue through a
/// [WalkEventSender] and records in the queue how each send went.
///
/// When to run a pass, and how long to wait after a failed one, is left to the
/// caller; this class only does the work of one pass at a time.
class EventResendService {
  /// Creates a service that reads and updates [_queue] and sends with
  /// [_sender].
  EventResendService(this._queue, this._sender);

  final EventQueueRepository _queue;
  final WalkEventSender _sender;

  /// The latest pass that has started. It never fails, so that a pass that
  /// ended in an error does not stop the next one.
  Future<void> _lastPass = Future<void>.value();

  /// The pass waiting for [_lastPass] to finish; null once it has started.
  Future<ResendReport>? _queued;

  /// Puts rows left `sending` by an earlier run back to pending and returns
  /// how many there were.
  ///
  /// Call this once on startup, before the first [resendPending]: no send is
  /// under way yet, so a row that is still `sending` can only be a leftover
  /// from a run that stopped in the middle of sending it. Sending is
  /// idempotent on the server, so sending such a row again is safe.
  ///
  /// [resendPending] also does this at the start of each pass, so what this
  /// adds is that it touches the queue before anything is sent: a queue that
  /// cannot be used, such as a database left with an older schema, fails here
  /// and can be reported, rather than within a pass, where it only counts as
  /// a failure worth retrying.
  Future<int> recoverInterrupted() => _queue.resetSendingToPending();

  /// Sends what is waiting in the queue, once, and returns what came of it.
  ///
  /// Sessions go oldest first. A session's own row is sent before its events,
  /// because the server does not take an event before its session, and its
  /// events go oldest first. How each [SendResult] is handled:
  ///
  /// - [SendAccepted]: the row is marked sent.
  /// - [SendRejected]: the row is marked rejected and the pass carries on. A
  ///   rejected session row holds back its events, which the server would not
  ///   take either, so the pass moves on to the next session.
  /// - [SendSessionMissing]: the row is marked for retry. For an event, the
  ///   server has lost its session, so the session is put back to pending to
  ///   be sent again first, along with the events of it that had been sent,
  ///   and the rest of that session waits for the next pass.
  /// - [SendDeferred]: the row is marked for retry, and the rest of that
  ///   session waits for a later pass, since its later events are no earlier.
  ///   The pass carries on with the next session: the device's clock being
  ///   fast for one session says nothing about the others.
  /// - [SendRetryable]: the row is marked for retry and the whole pass stops,
  ///   since a failure like this (no connection, a server that is down) most
  ///   likely hits the next send too.
  ///
  /// Only one pass runs at a time. A call made while a pass is running gets a
  /// pass of its own after it, because the running one may already have read
  /// the queue and so miss what was added since. Calls made in the meantime
  /// share that one pass.
  ///
  /// Each pass first puts rows left `sending` back to pending, as
  /// [recoverInterrupted] does: this service is the only one that sends, so
  /// such a row was left by an earlier pass that could not record its result.
  /// Sending it again is safe, since sending is idempotent on the server.
  ///
  /// An error from the queue itself ends the pass and is thrown. Errors from
  /// the sender are not: they count as [SendRetryable].
  Future<ResendReport> resendPending() {
    return _queued ??= _lastPass.then((_) => _startPass());
  }

  Future<ResendReport> _startPass() {
    // From here on, a call has to wait for the next pass instead of joining
    // this one, which is about to read the queue.
    _queued = null;
    final pass = _sendPending();
    _lastPass = pass.then<void>((_) {}, onError: (_) {});
    return pass;
  }

  Future<ResendReport> _sendPending() async {
    // Only one pass runs at a time, so a row still `sending` now was left by
    // an earlier pass that failed to record how its send went. Left as it is,
    // a session row in that state would hold back all of its events.
    await _queue.resetSendingToPending();

    final tally = _Tally();
    for (final session in await _queue.sessionsAwaitingSend()) {
      if (session.status == QueuedEventStatus.pending) {
        final result = await _send(session, tally);
        if (result is SendRetryable) return tally.report(interrupted: true);
        // Without the session on the server its events would only be
        // refused, so they stay pending until it has been accepted.
        if (result is! SendAccepted) continue;
      }

      for (final event in await _queue.pendingEvents(session.id)) {
        final result = await _send(event, tally);
        if (result is SendRetryable) return tally.report(interrupted: true);
        if (result is SendDeferred) break;
        if (result is SendSessionMissing) {
          await _queue.requeueSession(session.id);
          break;
        }
      }
    }
    return tally.report();
  }

  /// Claims [row], sends it and records how it went.
  ///
  /// Returns what the sender answered, or null if [row] could not be claimed
  /// because it is no longer pending; nothing is sent then.
  Future<SendResult?> _send(QueuedEvent row, _Tally tally) async {
    final claimed = await _queue.markSending(row.id);
    if (claimed == null) return null;

    SendResult result;
    try {
      result = await _sender.send(claimed);
    } catch (error) {
      result = SendRetryable(error.toString());
    }

    // The outcome is recorded against the revision that was sent. A false
    // return means the row was updated while it was being sent: the newer
    // revision is pending and goes out in a later pass, so it is not an error.
    switch (result) {
      case SendAccepted():
        tally.sent++;
        await _queue.markSent(claimed.id, claimed.revision);
      case SendRetryable(:final reason) ||
          SendSessionMissing(:final reason) ||
          SendDeferred(:final reason):
        tally.retryable++;
        await _queue.markRetryable(claimed.id, claimed.revision, reason);
      case SendRejected(:final reason):
        tally.rejected++;
        await _queue.markRejected(claimed.id, claimed.revision, reason);
    }
    return result;
  }
}

/// The counts of one pass, as they are so far.
class _Tally {
  var sent = 0;
  var retryable = 0;
  var rejected = 0;

  ResendReport report({bool interrupted = false}) {
    return ResendReport(
      sent: sent,
      retryable: retryable,
      rejected: rejected,
      interrupted: interrupted,
    );
  }
}
