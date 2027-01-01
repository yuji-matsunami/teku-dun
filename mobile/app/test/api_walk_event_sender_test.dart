import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:teku_dun_api_client/teku_dun_api_client.dart';

import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/data/local/event_queue_repository.dart';
import 'package:teku_dun/src/sync/api_walk_event_sender.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';
import 'package:teku_dun/src/sync/walk_event_sender.dart';

String _uuid(int n) {
  return '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
}

/// One call to the fake client.
class _Put {
  const _Put(this.name, this.sessionId, this.eventId, this.request);

  final String name;
  final String sessionId;
  final String? eventId;
  final Object request;
}

/// A client that records its calls and, if told to, throws.
class _FakeWalkClient implements WalkClient {
  final puts = <_Put>[];

  /// What every call throws. Calls complete normally while this is null.
  Object? failure;

  /// The status that calls complete with when they do not throw.
  int? status = 204;

  @override
  Future<int?> putSession({
    required String sessionId,
    required SessionRequest request,
  }) {
    return _record(_Put('putSession', sessionId, null, request));
  }

  @override
  Future<int?> putLocation({
    required String sessionId,
    required String eventId,
    required LocationRequest request,
  }) {
    return _record(_Put('putLocation', sessionId, eventId, request));
  }

  @override
  Future<int?> putSteps({
    required String sessionId,
    required String eventId,
    required StepsRequest request,
  }) {
    return _record(_Put('putSteps', sessionId, eventId, request));
  }

  Future<int?> _record(_Put put) async {
    puts.add(put);
    final failure = this.failure;
    if (failure != null) throw failure;
    return status;
  }
}

/// A request that reached the stub adapter.
class _Request {
  const _Request(this.method, this.uri, this.contentType, this.body);

  final String method;
  final Uri uri;
  final String? contentType;
  final Object? body;
}

/// An HTTP adapter that records requests and answers as told, so that the
/// generated client and Dio run for real.
class _StubAdapter implements HttpClientAdapter {
  final requests = <_Request>[];

  /// Answers a request, or throws what Dio's adapter would.
  FutureOr<ResponseBody> Function(RequestOptions options) answer = (_) {
    return ResponseBody.fromString('', 204);
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = <int>[];
    await for (final chunk
        in requestStream ?? const Stream<Uint8List>.empty()) {
      bytes.addAll(chunk);
    }
    requests.add(
      _Request(
        options.method,
        options.uri,
        options.contentType,
        bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes)),
      ),
    );
    return answer(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonAnswer(int status, Map<String, Object?> body) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );
}

final _requestOptions = RequestOptions(path: '/sessions/x');

/// What the generated client throws for a non-2xx answer.
DioException _badResponse(int status, {Object? body}) {
  return DioException.badResponse(
    statusCode: status,
    requestOptions: _requestOptions,
    response: Response<Object?>(
      requestOptions: _requestOptions,
      statusCode: status,
      data: body,
    ),
  );
}

/// What Dio throws when no answer came.
DioException _noAnswer(DioExceptionType type, {Object? error}) {
  return DioException(
    requestOptions: _requestOptions,
    type: type,
    error: error,
  );
}

Matcher _accepted() => isA<SendAccepted>();

Matcher _retryable(Object? reason) {
  return isA<SendRetryable>().having((r) => r.reason, 'reason', reason);
}

Matcher _rejected(Object? reason) {
  return isA<SendRejected>().having((r) => r.reason, 'reason', reason);
}

Matcher _deferred(Object? reason) {
  return isA<SendDeferred>().having((r) => r.reason, 'reason', reason);
}

Matcher _sessionMissing(Object? reason) {
  return isA<SendSessionMissing>().having((r) => r.reason, 'reason', reason);
}

void main() {
  final sessionStart = DateTime.utc(2026, 9, 29, 9, 0, 0);
  final sessionId = _uuid(1);

  /// A row as the resend service hands it to a sender, with a payload that
  /// is whatever the test needs.
  QueuedEvent row({
    QueuedEventKind kind = QueuedEventKind.session,
    String? id,
    Object? payload,
    int revision = 1,
  }) {
    return QueuedEvent(
      id: id ?? (kind == QueuedEventKind.session ? sessionId : _uuid(2)),
      sessionId: sessionId,
      kind: kind,
      capturedAt: sessionStart,
      payload: payload is String ? payload : jsonEncode(payload),
      revision: revision,
      status: QueuedEventStatus.sending,
      createdAt: sessionStart,
      attemptCount: 0,
    );
  }

  QueuedEvent validSession() {
    return row(payload: {'start_datetime': '2026-09-29T09:00:00.000Z'});
  }

  late _FakeWalkClient client;
  late ApiWalkEventSender sender;

  setUp(() {
    client = _FakeWalkClient();
    sender = ApiWalkEventSender(client);
  });

  group('リクエストの組み立て', () {
    late AppDatabase database;
    late EventQueueRepository repository;
    var idCount = 0;

    setUp(() {
      idCount = 0;
      database = AppDatabase(NativeDatabase.memory());
      repository = EventQueueRepository(
        database,
        now: () => DateTime.utc(2026, 9, 29, 12, 0, 0),
        generateId: () => _uuid(++idCount),
      );
    });

    tearDown(() async {
      await database.close();
    });

    Future<QueuedEvent> claim(String id) async {
      return (await repository.markSending(id))!;
    }

    test('セッションは、セッションIDとstart_datetimeでputSessionに渡す', () async {
      final id = await repository.enqueueSession(sessionStart);

      final result = await sender.send(await claim(id));

      expect(result, _accepted());
      final put = client.puts.single;
      expect(put.name, 'putSession');
      expect(put.sessionId, id);
      expect(put.eventId, isNull);
      expect(
        put.request,
        SessionRequest((b) => b.startDatetime = sessionStart),
      );
    });

    test('位置は、セッションIDとイベントIDに、時刻・緯度・経度・精度を付けてputLocationに渡す', () async {
      final session = await repository.enqueueSession(sessionStart);
      final id = await repository.enqueueLocation(
        sessionId: session,
        recordedAt: DateTime.utc(2026, 9, 29, 9, 0, 5, 250),
        latitude: 35.681236,
        longitude: 139.767125,
        accuracyM: 4.5,
      );

      final result = await sender.send(await claim(id));

      expect(result, _accepted());
      final put = client.puts.single;
      expect(put.name, 'putLocation');
      expect(put.sessionId, session);
      expect(put.eventId, id);
      expect(
        put.request,
        LocationRequest(
          (b) => b
            ..recordedAt = DateTime.utc(2026, 9, 29, 9, 0, 5, 250)
            ..latitude = 35.681236
            ..longitude = 139.767125
            ..accuracyM = 4.5,
        ),
      );
    });

    test('歩数は、セッションIDとイベントIDに、区間と歩数を付けてputStepsに渡す', () async {
      final session = await repository.enqueueSession(sessionStart);
      final id = await repository.upsertSteps(
        sessionId: session,
        start: sessionStart.add(const Duration(minutes: 1)),
        end: sessionStart.add(const Duration(minutes: 2)),
        steps: 87,
      );

      final result = await sender.send(await claim(id));

      expect(result, _accepted());
      final put = client.puts.single;
      expect(put.name, 'putSteps');
      expect(put.sessionId, session);
      expect(put.eventId, id);
      expect(
        put.request,
        StepsRequest(
          (b) => b
            ..startDatetime = DateTime.utc(2026, 9, 29, 9, 1)
            ..endDatetime = DateTime.utc(2026, 9, 29, 9, 2)
            ..steps = 87
            ..revision = 1,
        ),
      );
    });

    test('歩数のrevisionは、payloadではなくrevision列の値を使う', () async {
      final session = await repository.enqueueSession(sessionStart);
      final start = sessionStart.add(const Duration(minutes: 1));
      final end = sessionStart.add(const Duration(minutes: 2));
      final id = await repository.upsertSteps(
        sessionId: session,
        start: start,
        end: end,
        steps: 10,
      );
      await repository.upsertSteps(
        sessionId: session,
        eventId: id,
        start: start,
        end: end,
        steps: 25,
      );

      await sender.send(await claim(id));

      final request = client.puts.single.request as StepsRequest;
      expect(request.revision, 2);
      expect(request.steps, 25);
    });

    test('payloadに余分な項目があっても、revisionを含めて読まない', () async {
      final session = await repository.enqueueSession(sessionStart);
      final id = await repository.upsertSteps(
        sessionId: session,
        start: sessionStart.add(const Duration(minutes: 1)),
        end: sessionStart.add(const Duration(minutes: 2)),
        steps: 10,
      );
      final claimed = await claim(id);
      final withExtras = row(
        kind: QueuedEventKind.steps,
        id: claimed.id,
        revision: 3,
        payload: {
          ...jsonDecode(claimed.payload) as Map<String, Object?>,
          'revision': 99,
          'unknown': true,
        },
      );

      final result = await sender.send(withExtras);

      expect(result, _accepted());
      expect((client.puts.single.request as StepsRequest).revision, 3);
    });
  });

  group('payloadの読み取り', () {
    test('UTCオフセットのある日時は、UTCの時刻として渡す', () async {
      await sender.send(
        row(payload: {'start_datetime': '2026-09-29T18:00:00+09:00'}),
      );

      expect(
        client.puts.single.request,
        SessionRequest((b) => b.startDatetime = sessionStart),
      );
    });

    test('緯度・経度・精度が整数で保存されていても、数値として渡す', () async {
      await sender.send(
        row(
          kind: QueuedEventKind.location,
          payload: {
            'recorded_at': '2026-09-29T09:00:05.000Z',
            'latitude': 35,
            'longitude': 139,
            'accuracy_m': 5,
          },
        ),
      );

      final request = client.puts.single.request as LocationRequest;
      expect(request.latitude, 35.0);
      expect(request.longitude, 139.0);
      expect(request.accuracyM, 5.0);
    });

    test('範囲外の値は、判断をAPIに任せてそのまま渡す', () async {
      await sender.send(
        row(
          kind: QueuedEventKind.location,
          payload: {
            'recorded_at': '2026-09-29T09:00:05.000Z',
            'latitude': 123.5,
            'longitude': -999,
            'accuracy_m': -1,
          },
        ),
      );

      final request = client.puts.single.request as LocationRequest;
      expect(request.latitude, 123.5);
      expect(request.longitude, -999.0);
      expect(request.accuracyM, -1.0);
    });

    final validPayloads = {
      QueuedEventKind.session: <String, Object?>{
        'start_datetime': '2026-09-29T09:00:00.000Z',
      },
      QueuedEventKind.location: <String, Object?>{
        'recorded_at': '2026-09-29T09:00:05.000Z',
        'latitude': 35.5,
        'longitude': 139.5,
        'accuracy_m': 4.5,
      },
      QueuedEventKind.steps: <String, Object?>{
        'start_datetime': '2026-09-29T09:01:00.000Z',
        'end_datetime': '2026-09-29T09:02:00.000Z',
        'steps': 10,
      },
    };

    /// The valid payload of [kind] with [key] set to [value], or without [key]
    /// if [value] is null.
    Map<String, Object?> payloadWith(
      QueuedEventKind kind,
      String key,
      Object? value,
    ) {
      final payload = {...validPayloads[kind]!};
      if (value == null) {
        payload.remove(key);
      } else {
        payload[key] = value;
      }
      return payload;
    }

    test('項目名と値の型がそろったpayloadなら、どの種類でも送る', () async {
      for (final MapEntry(key: kind, value: payload) in validPayloads.entries) {
        client.puts.clear();

        final result = await sender.send(row(kind: kind, payload: payload));

        expect(result, _accepted(), reason: '$kind');
        expect(client.puts, hasLength(1), reason: '$kind');
      }
    });

    test('JSONのオブジェクトでないpayloadは、APIを呼ばずにrejectedにする', () async {
      for (final (payload, message) in [
        ('not json', 'Unexpected character'),
        ('', 'Unexpected end of input'),
        ('[]', 'Not a JSON object'),
        ('"text"', 'Not a JSON object'),
        ('null', 'Not a JSON object'),
      ]) {
        final result = await sender.send(row(payload: payload));

        expect(result, _rejected('Invalid payload: $message'), reason: payload);
      }
      expect(client.puts, isEmpty);
    });

    test(
      '必須の項目がないか型の違うpayloadは、値を含めず項目名と型を理由にして、APIを呼ばずにrejectedにする',
      () async {
        // The key, the value that replaces it (null removes the key) and the
        // type named in the reason.
        final cases = [
          (QueuedEventKind.session, 'start_datetime', null, 'String'),
          (QueuedEventKind.session, 'start_datetime', 1790672400, 'String'),
          (QueuedEventKind.location, 'recorded_at', null, 'String'),
          (QueuedEventKind.location, 'latitude', null, 'num'),
          (QueuedEventKind.location, 'longitude', '139.5', 'num'),
          (QueuedEventKind.location, 'accuracy_m', true, 'num'),
          (QueuedEventKind.steps, 'end_datetime', null, 'String'),
          (QueuedEventKind.steps, 'steps', 10.5, 'int'),
          (QueuedEventKind.steps, 'steps', '10', 'int'),
        ];

        for (final (kind, key, value, type) in cases) {
          final payload = payloadWith(kind, key, value);

          final result = await sender.send(row(kind: kind, payload: payload));

          expect(
            result,
            _rejected('Invalid payload: "$key" is missing or not a $type'),
            reason: '$kind $payload',
          );
        }
        expect(client.puts, isEmpty);
      },
    );

    test('日時がRFC 3339として読めないか、UTCオフセットがないpayloadは、rejectedにする', () async {
      for (final text in [
        'yesterday',
        '',
        '2026-09-29',
        // Dart reads this as local time, which the generated client cannot
        // serialize.
        '2026-09-29T09:00:00',
      ]) {
        final result = await sender.send(
          row(payload: {'start_datetime': text}),
        );

        expect(
          result,
          _rejected(
            'Invalid payload: "start_datetime" is not a date-time with a UTC '
            'offset',
          ),
          reason: text,
        );
      }
      expect(client.puts, isEmpty);
    });
  });

  group('応答の分類', () {
    test('204の応答は受理として扱う', () async {
      final result = await sender.send(validSession());

      expect(result, _accepted());
    });

    test('204以外の2xxは、API以外が答えたものとして、一時失敗として扱う', () async {
      for (final status in [200, 201, 202, 206, 299, null]) {
        client.status = status;

        final result = await sender.send(validSession());

        expect(
          result,
          _retryable('HTTP $status: not the 204 that the API answers'),
          reason: '$status',
        );
      }
    });

    test('404は、セッションがないものとして、応答の内容を理由にして扱う', () async {
      client.failure = _badResponse(
        404,
        body: {'code': 'not_found', 'message': 'Session not found.'},
      );

      final result = await sender.send(validSession());

      expect(result, _sessionMissing('HTTP 404: Session not found.'));
    });

    test('400と409は、応答の内容を理由にして、rejectedにする', () async {
      client.failure = _badResponse(
        400,
        body: {'code': 'invalid_request', 'message': 'Request is invalid.'},
      );
      expect(
        await sender.send(validSession()),
        _rejected('HTTP 400: Request is invalid.'),
      );

      client.failure = _badResponse(
        409,
        body: {
          'code': 'conflict',
          'message': 'Request conflicts with stored data.',
        },
      );
      expect(
        await sender.send(validSession()),
        _rejected('HTTP 409: Request conflicts with stored data.'),
      );
    });

    test('コードがfuture_timeの400は、端末の時計が進んでいるものとして、後で送り直す', () async {
      client.failure = _badResponse(
        400,
        body: {
          'code': 'future_time',
          'message': 'Event time is ahead of the server clock.',
        },
      );

      final result = await sender.send(validSession());

      expect(
        result,
        _deferred('HTTP 400: Event time is ahead of the server clock.'),
      );
    });

    test('APIが返さない4xxは、プロキシなど途中の原因とみなして、一時失敗として扱う', () async {
      for (final status in [401, 403, 405, 407, 410, 413, 415, 422, 451, 499]) {
        client.failure = _badResponse(status);

        final result = await sender.send(validSession());

        expect(result, _retryable('HTTP $status'), reason: '$status');
      }
    });

    test('408と429と、503を含む5xxは、一時失敗として扱う', () async {
      for (final status in [408, 429, 500, 501, 502, 503, 504, 599]) {
        client.failure = _badResponse(status);

        final result = await sender.send(validSession());

        expect(result, _retryable('HTTP $status'), reason: '$status');
      }
    });

    test('503は、応答の内容を理由にして、一時失敗として扱う', () async {
      client.failure = _badResponse(
        503,
        body: {
          'code': 'service_unavailable',
          'message': 'Service is not ready.',
        },
      );

      final result = await sender.send(validSession());

      expect(result, _retryable('HTTP 503: Service is not ready.'));
    });

    test('誰も辿らなかったリダイレクトなど、4xxと5xxのどちらでもない失敗応答は、一時失敗として扱う', () async {
      for (final status in [301, 302, 307, 308]) {
        client.failure = _badResponse(status);

        final result = await sender.send(validSession());

        expect(result, _retryable('HTTP $status'), reason: '$status');
      }
    });

    test('応答の本文がErrorResponseでなければ、理由はステータスだけにする', () async {
      final bodies = <Object?>[
        null,
        '<html>Bad gateway</html>',
        ['message'],
        <String, Object?>{},
        {'code': 'conflict'},
        {'code': 'conflict', 'message': 42},
      ];

      for (final body in bodies) {
        client.failure = _badResponse(502, body: body);

        final result = await sender.send(validSession());

        expect(result, _retryable('HTTP 502'), reason: '$body');
      }
    });

    test('応答のない失敗は、種類を問わず一時失敗として扱い、理由に種類を含める', () async {
      final noAnswerTypes = DioExceptionType.values.where(
        (type) => type != DioExceptionType.badResponse,
      );

      for (final type in noAnswerTypes) {
        client.failure = _noAnswer(type);

        final result = await sender.send(validSession());

        expect(result, _retryable(type.name), reason: '$type');
      }
    });

    test('応答のない失敗の理由には、DioExceptionの原因も含める', () async {
      client.failure = _noAnswer(
        DioExceptionType.connectionError,
        error: const SocketException('Connection refused'),
      );

      final result = await sender.send(validSession());

      expect(
        result,
        _retryable('connectionError: SocketException: Connection refused'),
      );
    });

    test('DioException以外の例外は、握りつぶさずそのまま投げる', () async {
      client.failure = StateError('bug');

      await expectLater(
        sender.send(validSession()),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('生成クライアントを通した送信', () {
    late _StubAdapter adapter;
    late ApiWalkEventSender realSender;
    late AppDatabase database;
    late EventQueueRepository repository;
    var idCount = 0;

    setUp(() {
      adapter = _StubAdapter();
      final dio = Dio(BaseOptions(baseUrl: 'http://api.test'))
        ..httpClientAdapter = adapter;
      realSender = ApiWalkEventSender(
        GeneratedWalkClient(TekuDunApiClient(dio: dio).getWalkApi()),
      );
      idCount = 0;
      database = AppDatabase(NativeDatabase.memory());
      repository = EventQueueRepository(
        database,
        now: () => DateTime.utc(2026, 9, 29, 12, 0, 0),
        generateId: () => _uuid(++idCount),
      );
    });

    tearDown(() async {
      await database.close();
    });

    Future<QueuedEvent> claim(String id) async {
      return (await repository.markSending(id))!;
    }

    Future<String> enqueueSession() => repository.enqueueSession(sessionStart);

    Future<String> enqueueLocation(String session) {
      return repository.enqueueLocation(
        sessionId: session,
        recordedAt: DateTime.utc(2026, 9, 29, 9, 0, 5),
        latitude: 35.5,
        longitude: 139.5,
        accuracyM: 4.5,
      );
    }

    test('セッションは、PUT /sessions/{session_id}にJSONで送る', () async {
      final session = await enqueueSession();

      final result = await realSender.send(await claim(session));

      expect(result, _accepted());
      final request = adapter.requests.single;
      expect(request.method, 'PUT');
      expect(request.uri, Uri.parse('http://api.test/sessions/$session'));
      expect(request.contentType, 'application/json');
      expect(request.body, {'start_datetime': '2026-09-29T09:00:00.000Z'});
    });

    test(
      '位置は、PUT /sessions/{session_id}/locations/{event_id}にJSONで送る',
      () async {
        final session = await enqueueSession();
        final location = await enqueueLocation(session);

        final result = await realSender.send(await claim(location));

        expect(result, _accepted());
        final request = adapter.requests.single;
        expect(request.method, 'PUT');
        expect(
          request.uri,
          Uri.parse('http://api.test/sessions/$session/locations/$location'),
        );
        expect(request.body, {
          'recorded_at': '2026-09-29T09:00:05.000Z',
          'latitude': 35.5,
          'longitude': 139.5,
          'accuracy_m': 4.5,
        });
      },
    );

    test(
      '歩数は、PUT /sessions/{session_id}/steps/{event_id}に、revision列の値を付けてJSONで送る',
      () async {
        final session = await enqueueSession();
        final start = sessionStart.add(const Duration(minutes: 1));
        final end = sessionStart.add(const Duration(minutes: 2));
        final steps = await repository.upsertSteps(
          sessionId: session,
          start: start,
          end: end,
          steps: 10,
        );
        await repository.upsertSteps(
          sessionId: session,
          eventId: steps,
          start: start,
          end: end,
          steps: 25,
        );

        final result = await realSender.send(await claim(steps));

        expect(result, _accepted());
        final request = adapter.requests.single;
        expect(request.method, 'PUT');
        expect(
          request.uri,
          Uri.parse('http://api.test/sessions/$session/steps/$steps'),
        );
        expect(request.body, {
          'start_datetime': '2026-09-29T09:01:00.000Z',
          'end_datetime': '2026-09-29T09:02:00.000Z',
          'steps': 25,
          'revision': 2,
        });
      },
    );

    test('409とErrorResponseは、本文のmessageを理由にして、rejectedにする', () async {
      final session = await enqueueSession();
      adapter.answer = (_) {
        return _jsonAnswer(409, {
          'code': 'conflict',
          'message': 'Request conflicts with stored data.',
        });
      };

      final result = await realSender.send(await claim(session));

      expect(
        result,
        _rejected('HTTP 409: Request conflicts with stored data.'),
      );
    });

    test('404とErrorResponseは、セッションがないものとして扱う', () async {
      final session = await enqueueSession();
      final location = await enqueueLocation(session);
      adapter.answer = (_) {
        return _jsonAnswer(404, {
          'code': 'not_found',
          'message': 'Session not found.',
        });
      };

      final result = await realSender.send(await claim(location));

      expect(result, _sessionMissing('HTTP 404: Session not found.'));
    });

    test('503とErrorResponseは、一時失敗として扱う', () async {
      final session = await enqueueSession();
      adapter.answer = (_) {
        return _jsonAnswer(503, {
          'code': 'service_unavailable',
          'message': 'Service is not ready.',
        });
      };

      final result = await realSender.send(await claim(session));

      expect(result, _retryable('HTTP 503: Service is not ready.'));
    });

    test('プロキシなどが返したJSONでない本文は、ステータスだけを理由にする', () async {
      final session = await enqueueSession();
      adapter.answer = (_) {
        return ResponseBody.fromString(
          '<html>Bad gateway</html>',
          502,
          headers: {
            Headers.contentTypeHeader: ['text/html'],
          },
        );
      };

      final result = await realSender.send(await claim(session));

      expect(result, _retryable('HTTP 502'));
    });

    test('接続の失敗と時間切れは、一時失敗として扱う', () async {
      final session = await enqueueSession();
      final event = await claim(session);

      adapter.answer = (options) {
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'Connection refused',
          error: const SocketException('Connection refused'),
        );
      };
      expect(
        await realSender.send(event),
        _retryable('connectionError: SocketException: Connection refused'),
      );

      adapter.answer = (options) {
        throw DioException.connectionTimeout(
          timeout: const Duration(seconds: 5),
          requestOptions: options,
        );
      };
      expect(await realSender.send(event), _retryable('connectionTimeout'));
    });

    test('TLSのハンドシェイクの失敗など、Dioが分類できなかった例外は、unknownの一時失敗として扱う', () async {
      final session = await enqueueSession();
      adapter.answer = (_) => throw const HandshakeException('bad handshake');

      final result = await realSender.send(await claim(session));

      expect(result, isA<SendRetryable>());
      expect((result as SendRetryable).reason, startsWith('unknown: '));
    });

    test('プロキシなどが403を返している間は、どのセッションもrejectedにせず、復旧後にすべて送る', () async {
      final service = EventResendService(repository, realSender);
      for (var i = 0; i < 3; i++) {
        await enqueueLocation(await enqueueSession());
      }
      Future<Map<QueuedEventStatus, int>> counts() async {
        final rows = await database.select(database.queuedEvents).get();
        return {
          for (final status in QueuedEventStatus.values)
            status: rows.where((r) => r.status == status).length,
        };
      }

      adapter.answer = (_) => ResponseBody.fromString('Forbidden', 403);
      final blocked = await service.resendPending();

      expect(blocked.interrupted, isTrue);
      expect(adapter.requests, hasLength(1));
      expect(await counts(), {
        QueuedEventStatus.pending: 6,
        QueuedEventStatus.sending: 0,
        QueuedEventStatus.sent: 0,
        QueuedEventStatus.rejected: 0,
      });

      adapter.answer = (_) => ResponseBody.fromString('', 204);
      final recovered = await service.resendPending();

      expect(recovered, const ResendReport(sent: 6));
      expect((await counts())[QueuedEventStatus.sent], 6);
    });

    test('API以外が200でHTMLを返している間は、どのイベントも送信済みにせず、復旧後にすべて送る', () async {
      final service = EventResendService(repository, realSender);
      for (var i = 0; i < 3; i++) {
        await enqueueLocation(await enqueueSession());
      }
      Future<List<QueuedEventStatus>> statuses() async {
        final rows = await database.select(database.queuedEvents).get();
        return [for (final row in rows) row.status];
      }

      adapter.answer = (_) => ResponseBody.fromString(
        '<html>Sign in to the Wi-Fi</html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
      final captured = await service.resendPending();

      expect(captured.interrupted, isTrue);
      expect(await statuses(), everyElement(QueuedEventStatus.pending));

      adapter.answer = (_) => ResponseBody.fromString('', 204);
      final recovered = await service.resendPending();

      expect(recovered, const ResendReport(sent: 6));
      expect(await statuses(), everyElement(QueuedEventStatus.sent));
    });

    test('端末の時計が進んでいたセッションは後に回し、ほかのセッションを送り、時計が追い付いたら送る', () async {
      final service = EventResendService(repository, realSender);
      final ahead = await enqueueSession();
      final aheadLocation = await enqueueLocation(ahead);
      final other = await repository.enqueueSession(
        sessionStart.add(const Duration(hours: 1)),
      );
      var serverBehind = true;
      adapter.answer = (options) {
        if (serverBehind && options.path.contains(ahead)) {
          return _jsonAnswer(400, {
            'code': 'future_time',
            'message': 'Event time is ahead of the server clock.',
          });
        }
        return ResponseBody.fromString('', 204);
      };

      Future<QueuedEventStatus> statusOf(String id) async {
        final row = await (database.select(
          database.queuedEvents,
        )..where((t) => t.id.equals(id))).getSingle();
        return row.status;
      }

      final first = await service.resendPending();

      // The session that is ahead does not stop the pass or the other one.
      expect(first.interrupted, isFalse);
      expect(await statusOf(other), QueuedEventStatus.sent);
      expect(await statusOf(ahead), QueuedEventStatus.pending);
      expect(await statusOf(aheadLocation), QueuedEventStatus.pending);

      serverBehind = false;
      final second = await service.resendPending();

      expect(second, const ResendReport(sent: 2));
    });
  });
}
