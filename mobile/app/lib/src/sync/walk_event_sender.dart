import '../data/local/app_database.dart';

/// What came of sending one queued event.
///
/// Turning an HTTP status or an error into one of these is the
/// [WalkEventSender]'s job; the resend service looks only at the type.
sealed class SendResult {
  const SendResult();
}

/// The server accepted the event.
final class SendAccepted extends SendResult {
  const SendAccepted();
}

/// The send failed in a way that may not happen next time: a connection error,
/// a timeout, a 5xx answer (503 included) or 429.
final class SendRetryable extends SendResult {
  const SendRetryable(this.reason);

  /// Why it failed, kept on the row for display and debugging.
  final String reason;
}

/// The server refused the event in a way that sending it again cannot fix:
/// 400, 409 or another 4xx.
final class SendRejected extends SendResult {
  const SendRejected(this.reason);

  /// Why it was refused, kept on the row for display and debugging.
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
