import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:teku_dun_api_client/teku_dun_api_client.dart';

import '../data/local/app_database.dart';
import 'walk_event_sender.dart';

/// The walk endpoints of the generated client, kept thin so that tests can fake
/// them. Like the generated client, each one throws a [DioException] for an
/// answer that is not a 2xx. For a 2xx it completes with the status, since the
/// API answers a send only with 204, and another 2xx means that something else
/// answered.
abstract interface class WalkClient {
  Future<int?> putSession({
    required String sessionId,
    required SessionRequest request,
  });

  Future<int?> putLocation({
    required String sessionId,
    required String eventId,
    required LocationRequest request,
  });

  Future<int?> putSteps({
    required String sessionId,
    required String eventId,
    required StepsRequest request,
  });
}

class GeneratedWalkClient implements WalkClient {
  const GeneratedWalkClient(this._api);

  final WalkApi _api;

  @override
  Future<int?> putSession({
    required String sessionId,
    required SessionRequest request,
  }) async {
    final response = await _api.putSession(
      sessionId: sessionId,
      sessionRequest: request,
    );
    return response.statusCode;
  }

  @override
  Future<int?> putLocation({
    required String sessionId,
    required String eventId,
    required LocationRequest request,
  }) async {
    final response = await _api.putLocation(
      sessionId: sessionId,
      eventId: eventId,
      locationRequest: request,
    );
    return response.statusCode;
  }

  @override
  Future<int?> putSteps({
    required String sessionId,
    required String eventId,
    required StepsRequest request,
  }) async {
    final response = await _api.putSteps(
      sessionId: sessionId,
      eventId: eventId,
      stepsRequest: request,
    );
    return response.statusCode;
  }
}

/// Sends queued events to the walk API through a [WalkClient] and sorts how
/// each send went into a [SendResult].
///
/// The request is built from the event's payload, which is the JSON that
/// `EventQueueRepository` stores, and for a steps event also from its revision
/// column. How a send is sorted:
///
/// - 204, the API's answer to a send: [SendAccepted].
/// - Any other 2xx: [SendRetryable]. Something other than the API answered,
///   such as the login page of a public Wi-Fi, so the event has not arrived.
/// - 404: [SendSessionMissing].
/// - 400 with the code `future_time`: [SendDeferred]. A time in the event is
///   too far ahead of the server's clock, which passes once the server's clock
///   catches up.
/// - Any other 400, and 409: [SendRejected]. The API answers these when
///   something is wrong with this very request, so sending it again gets the
///   same answer.
/// - A payload that cannot be turned into a request: [SendRejected], without
///   calling the API.
/// - Anything else that is not a success: [SendRetryable]. That is every other
///   4xx, 5xx (503 included), a redirect that nobody followed, and a failure
///   with no answer at all, such as a connection error, a timeout or a
///   cancelled request. The API has no other 4xx, so one such as 401, 403 or
///   407 comes from something in between (a proxy, a gateway) or from a wrong
///   base URL, and says nothing about the event.
class ApiWalkEventSender implements WalkEventSender {
  const ApiWalkEventSender(this._client);

  final WalkClient _client;

  @override
  Future<SendResult> send(QueuedEvent event) async {
    final Future<int?> Function() put;
    try {
      put = _prepare(event);
    } on FormatException catch (error) {
      return SendRejected('Invalid payload: ${error.message}');
    }

    final int? status;
    try {
      status = await put();
    } on DioException catch (error) {
      return _classify(error);
    }
    // Something other than the API, such as the login page of a public Wi-Fi
    // or a wrong base URL, can answer 200. Taking that as accepted would lose
    // the event, so only the API's own answer counts.
    if (status == 204) return const SendAccepted();
    return SendRetryable('HTTP $status: not the 204 that the API answers');
  }

  /// Builds the request of [event] and returns the call that sends it.
  ///
  /// Nothing is sent here, so a [FormatException] can only mean that the
  /// payload does not make a valid request.
  Future<int?> Function() _prepare(QueuedEvent event) {
    final payload = _decodePayload(event.payload);
    switch (event.kind) {
      case QueuedEventKind.session:
        final request = SessionRequest(
          (b) => b.startDatetime = _readDateTime(payload, 'start_datetime'),
        );
        return () =>
            _client.putSession(sessionId: event.sessionId, request: request);
      case QueuedEventKind.location:
        final request = LocationRequest(
          (b) => b
            ..recordedAt = _readDateTime(payload, 'recorded_at')
            ..latitude = _read<num>(payload, 'latitude').toDouble()
            ..longitude = _read<num>(payload, 'longitude').toDouble()
            ..accuracyM = _read<num>(payload, 'accuracy_m').toDouble(),
        );
        return () => _client.putLocation(
          sessionId: event.sessionId,
          eventId: event.id,
          request: request,
        );
      case QueuedEventKind.steps:
        final request = StepsRequest(
          (b) => b
            ..startDatetime = _readDateTime(payload, 'start_datetime')
            ..endDatetime = _readDateTime(payload, 'end_datetime')
            ..steps = _read<int>(payload, 'steps')
            // The payload does not hold the revision; the column is the only
            // place it is kept.
            ..revision = event.revision,
        );
        return () => _client.putSteps(
          sessionId: event.sessionId,
          eventId: event.id,
          request: request,
        );
    }
  }

  SendResult _classify(DioException error) {
    final status = error.response?.statusCode;
    if (status == null) {
      // The API did not answer, so nothing is known against the event itself.
      // That includes a bad certificate: it comes from the network in between
      // (a captive portal, say) or from a server that is being fixed, and goes
      // away without the event changing.
      return SendRetryable(_describeFailure(error));
    }

    final body = _errorResponse(error.response?.data);
    final reason = body == null
        ? 'HTTP $status'
        : 'HTTP $status: ${body.message}';
    if (status == 404) return SendSessionMissing(reason);
    if (status == 400 && body?.code == _futureTimeCode) {
      return SendDeferred(reason);
    }
    return _refusesRequest.contains(status)
        ? SendRejected(reason)
        : SendRetryable(reason);
  }

  /// The answers with which the API refuses the request itself. Any other
  /// failure may pass next time, even a 4xx such as 413 or 422: the API does
  /// not send one, so whatever did is not about the event.
  static const _refusesRequest = {400, 409};

  /// The code with which the API refuses a time too far ahead of its clock.
  static const _futureTimeCode = 'future_time';

  String _describeFailure(DioException error) {
    final cause = error.error;
    return cause == null ? error.type.name : '${error.type.name}: $cause';
  }

  /// The [ErrorResponse] in [body], if the API sent one. The body can be
  /// anything else, for example a page from a proxy.
  ErrorResponse? _errorResponse(Object? body) {
    if (body is! Map) return null;
    try {
      return standardSerializers.deserializeWith(
        ErrorResponse.serializer,
        body,
      );
    } catch (_) {
      return null;
    }
  }
}

Map<String, Object?> _decodePayload(String payload) {
  final decoded = jsonDecode(payload);
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('Not a JSON object');
  }
  return decoded;
}

/// Reads [key] of [json] as a [T].
T _read<T extends Object>(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! T) {
    throw FormatException('"$key" is missing or not a $T');
  }
  return value;
}

/// Reads [key] of [json] as a date-time that carries a UTC offset.
DateTime _readDateTime(Map<String, Object?> json, String key) {
  final dateTime = DateTime.tryParse(_read<String>(json, key));
  // Dart reads a date-time without an offset as local time, which the
  // generated client refuses to serialize. It would show up as an unknown
  // error and be retried for ever.
  if (dateTime == null || !dateTime.isUtc) {
    throw FormatException('"$key" is not a date-time with a UTC offset');
  }
  return dateTime;
}
