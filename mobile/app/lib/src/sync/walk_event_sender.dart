import '../data/local/app_database.dart';

/// What came of sending one queued event.
///
/// Turning an HTTP status or an error into one of these is the
/// [WalkEventSender]'s job; the resend service looks only at the type.
sealed class SendResult {
  const SendResult();
}

/// The server accepted the event: the API answered 204.
final class SendAccepted extends SendResult {
  const SendAccepted();
}

/// The send failed in a way that may not happen next time, so the event is
/// worth sending again.
///
/// For example: a connection error, a timeout, a cancelled request, a
/// certificate error, a 2xx other than 204, a 5xx answer (503 included), a
/// redirect that nobody
/// followed, or a 4xx other than 400, 404 and 409, such as 401, 403, 407, 408
/// or 429. `ApiWalkEventSender` has the full classification.
final class SendRetryable extends SendResult {
  const SendRetryable(this.reason);

  /// Why it failed, kept on the row for display and debugging.
  final String reason;
}

/// The server refused the event in a way that sending it again cannot fix, or
/// the event cannot be made into a request at all.
///
/// For example: 400, 409, or a payload that cannot be decoded.
/// `ApiWalkEventSender` has the full classification.
final class SendRejected extends SendResult {
  const SendRejected(this.reason);

  /// Why it was refused, kept on the row for display and debugging.
  final String reason;
}

/// The server will take the event later but not yet: a time in it is too far
/// ahead of the server's clock, because the device's clock is fast.
///
/// Sending it again once that time is no longer that far ahead succeeds, so
/// the event is kept for a later pass. Only the events of the same session
/// wait for it; other sessions are not held back.
final class SendDeferred extends SendResult {
  const SendDeferred(this.reason);

  /// What the server said, kept on the row for display and debugging.
  final String reason;
}

/// The server has no such session (404).
///
/// For a location or steps event that means its session has to be sent
/// again. A session row is not expected to get this answer.
final class SendSessionMissing extends SendResult {
  const SendSessionMissing(this.reason);

  /// What the server said, kept on the row for display and debugging.
  final String reason;
}

/// Sends queued events to the server.
abstract interface class WalkEventSender {
  /// Sends [event] once. Its kind, session id, payload and revision are what
  /// the request is built from.
  ///
  /// How it went is returned as a [SendResult] rather than thrown. If this
  /// throws anyway, the caller treats it as a [SendRetryable] whose reason is
  /// the error's text.
  Future<SendResult> send(QueuedEvent event);
}
