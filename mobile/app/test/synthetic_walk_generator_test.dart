import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:teku_dun_api_client/teku_dun_api_client.dart';

import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/data/local/event_queue_repository.dart';
import 'package:teku_dun/src/debug/synthetic_walk_generator.dart';
import 'package:teku_dun/src/sync/api_walk_event_sender.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';

String _uuid(int n) {
  return '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
}

Future<List<QueuedEvent>> _rows(AppDatabase database) {
  return database.select(database.queuedEvents).get();
}

/// The rows of [kind], earliest [QueuedEvent.capturedAt] first.
List<QueuedEvent> _ofKind(List<QueuedEvent> rows, QueuedEventKind kind) {
  return rows.where((row) => row.kind == kind).toList()
    ..sort((a, b) => a.capturedAt.compareTo(b.capturedAt));
}

Map<String, Object?> _payload(QueuedEvent row) {
  return jsonDecode(row.payload) as Map<String, Object?>;
}

/// One request that reached the fake client.
class _Put {
  const _Put(this.name, this.sessionId, this.eventId, this.request);

  final String name;
  final String sessionId;
  final String? eventId;
  final Object request;
}

/// A client that accepts every request and records them in order.
class _RecordingClient implements WalkClient {
  final puts = <_Put>[];

  @override
  Future<void> putSession({
    required String sessionId,
    required SessionRequest request,
  }) async {
    puts.add(_Put('putSession', sessionId, null, request));
  }

  @override
  Future<void> putLocation({
    required String sessionId,
    required String eventId,
    required LocationRequest request,
  }) async {
    puts.add(_Put('putLocation', sessionId, eventId, request));
  }

  @override
  Future<void> putSteps({
    required String sessionId,
    required String eventId,
    required StepsRequest request,
  }) async {
    puts.add(_Put('putSteps', sessionId, eventId, request));
  }
}

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
const _nilUuid = '00000000-0000-0000-0000-000000000000';

/// Expects [puts] to pass the checks the walk API makes (see
/// `api/internal/walk/service.go`), when its clock reads [serverNow].
void _expectAcceptedByServer(List<_Put> puts, {required DateTime serverNow}) {
  // A time more than five minutes ahead of the server's clock is refused.
  final latest = serverNow.add(const Duration(minutes: 5));
  void expectNotAhead(DateTime time, String what) {
    expect(time.isAfter(latest), isFalse, reason: '$what is ahead of $latest');
  }

  // Events are refused until their session has been accepted.
  expect(puts.first.name, 'putSession');
  expect(puts.where((put) => put.name == 'putSession'), hasLength(1));
  final sessionId = puts.first.sessionId;
  final sessionStart = (puts.first.request as SessionRequest).startDatetime;
  expectNotAhead(sessionStart, 'the session start');

  final eventIds = <String>{};
  final stepsStarts = <DateTime>{};
  for (final put in puts) {
    expect(put.sessionId, sessionId);
    for (final id in [put.sessionId, ?put.eventId]) {
      expect(id, matches(_canonicalUuid));
      expect(id, isNot(_nilUuid));
    }
    final eventId = put.eventId;
    if (eventId != null) expect(eventIds.add(eventId), isTrue);

    switch (put.request) {
      case SessionRequest():
        break;
      case LocationRequest(
        :final recordedAt,
        :final latitude,
        :final longitude,
        :final accuracyM,
      ):
        expectNotAhead(recordedAt, 'a location time');
        expect(recordedAt.isBefore(sessionStart), isFalse);
        expect(latitude, inInclusiveRange(-90, 90));
        expect(longitude, inInclusiveRange(-180, 180));
        expect(accuracyM, greaterThanOrEqualTo(0));
      case StepsRequest(
        :final startDatetime,
        :final endDatetime,
        :final steps,
        :final revision,
      ):
        expectNotAhead(startDatetime, 'a steps start');
        expectNotAhead(endDatetime, 'a steps end');
        expect(startDatetime.isBefore(sessionStart), isFalse);
        final fromSession =
            startDatetime.microsecondsSinceEpoch -
            sessionStart.microsecondsSinceEpoch;
        expect(fromSession % Duration.microsecondsPerMinute, 0);
        final length = endDatetime.difference(startDatetime);
        expect(length, greaterThan(Duration.zero));
        expect(length, lessThanOrEqualTo(const Duration(minutes: 1)));
        expect(steps, greaterThanOrEqualTo(0));
        expect(revision, greaterThanOrEqualTo(1));
        expect(stepsStarts.add(startDatetime), isTrue);
      default:
        fail('unexpected request: ${put.request}');
    }
  }
}

void main() {
  // The walk ends here, so it starts at 09:27:00.
  final now = DateTime.utc(2026, 12, 29, 9, 30, 0);

  late AppDatabase database;
  late EventQueueRepository repository;
  var idCount = 0;

  setUp(() {
    idCount = 0;
    database = AppDatabase(NativeDatabase.memory());
    repository = EventQueueRepository(
      database,
      now: () => now,
      generateId: () => _uuid(++idCount),
    );
  });

  tearDown(() async {
    await database.close();
  });

  SyntheticWalkGenerator generatorAt(DateTime time) {
    return SyntheticWalkGenerator(repository, now: () => time);
  }

  group('enqueueWalk', () {
    test('セッション1件、位置6件、歩数3件を、未送信でキューに入れる', () async {
      final walk = await generatorAt(now).enqueueWalk();

      expect(walk.locationCount, 6);
      expect(walk.stepsCount, 3);
      final rows = await _rows(database);
      expect(rows, hasLength(10));
      expect(_ofKind(rows, QueuedEventKind.session), hasLength(1));
      expect(_ofKind(rows, QueuedEventKind.location), hasLength(6));
      expect(_ofKind(rows, QueuedEventKind.steps), hasLength(3));
      expect(
        rows.map((row) => row.status),
        everyElement(QueuedEventStatus.pending),
      );
    });

    test('セッションのidを返し、位置と歩数はそのセッションに属する', () async {
      final walk = await generatorAt(now).enqueueWalk();

      final rows = await _rows(database);
      expect(rows.map((row) => row.sessionId), everyElement(walk.sessionId));
      expect(_ofKind(rows, QueuedEventKind.session).single.id, walk.sessionId);
    });

    test('セッションは、終わる3分前に始まる', () async {
      await generatorAt(now).enqueueWalk();

      final session = _ofKind(await _rows(database), QueuedEventKind.session);
      expect(session.single.capturedAt, DateTime.utc(2026, 12, 29, 9, 27));
      expect(_payload(session.single), {
        'start_datetime': '2026-12-29T09:27:00.000Z',
      });
    });

    test('位置は、開始の30秒後から30秒おきに、終わりまで6件ある', () async {
      await generatorAt(now).enqueueWalk();

      final locations = _ofKind(
        await _rows(database),
        QueuedEventKind.location,
      );
      expect(locations.map((row) => row.capturedAt), [
        for (var second = 30; second <= 180; second += 30)
          DateTime.utc(2026, 12, 29, 9, 27).add(Duration(seconds: second)),
      ]);
      expect(_payload(locations.first), {
        'recorded_at': '2026-12-29T09:27:30.000Z',
        'latitude': 35.6813,
        'longitude': 139.7671,
        'accuracy_m': 5.0,
      });
    });

    test('歩数は、開始から1分ずつの3区間で、最初のrevisionは1になる', () async {
      await generatorAt(now).enqueueWalk();

      final steps = _ofKind(await _rows(database), QueuedEventKind.steps);
      expect(steps.map(_payload), [
        {
          'start_datetime': '2026-12-29T09:27:00.000Z',
          'end_datetime': '2026-12-29T09:28:00.000Z',
          'steps': 104,
        },
        {
          'start_datetime': '2026-12-29T09:28:00.000Z',
          'end_datetime': '2026-12-29T09:29:00.000Z',
          'steps': 112,
        },
        {
          'start_datetime': '2026-12-29T09:29:00.000Z',
          'end_datetime': '2026-12-29T09:30:00.000Z',
          'steps': 108,
        },
      ]);
      expect(steps.map((row) => row.revision), everyElement(1));
    });

    test('2回作ると、別々のセッションに10件ずつ入る', () async {
      final generator = generatorAt(now);

      final first = await generator.enqueueWalk();
      final second = await generator.enqueueWalk();

      expect(second.sessionId, isNot(first.sessionId));
      final rows = await _rows(database);
      expect(rows, hasLength(20));
      for (final walk in [first, second]) {
        expect(
          rows.where((row) => row.sessionId == walk.sessionId),
          hasLength(10),
        );
      }
    });

    test('時計を省くと、今終わった散歩として作る', () async {
      final before = DateTime.now();
      await SyntheticWalkGenerator(repository).enqueueWalk();
      final after = DateTime.now();

      final session = _ofKind(await _rows(database), QueuedEventKind.session);
      final end = session.single.capturedAt.add(const Duration(minutes: 3));
      // The queue drops anything below a millisecond.
      expect(
        end.isBefore(before.subtract(const Duration(milliseconds: 1))),
        isFalse,
      );
      expect(end.isAfter(after), isFalse);
    });
  });

  group('サーバーの入力規則', () {
    /// Sends the queued walk through the real [ApiWalkEventSender] and returns
    /// the requests that came out.
    Future<List<_Put>> sendQueued() async {
      final client = _RecordingClient();
      final report = await EventResendService(
        repository,
        ApiWalkEventSender(client),
      ).resendPending();
      expect(report, const ResendReport(sent: 10));
      return client.puts;
    }

    test('作った散歩は、サーバーの検証を通るリクエストになる', () async {
      await generatorAt(now).enqueueWalk();

      _expectAcceptedByServer(await sendQueued(), serverNow: now);
    });

    test('端末の時計がサーバーより4分進んでいても、サーバーの検証を通る', () async {
      await generatorAt(now).enqueueWalk();

      _expectAcceptedByServer(
        await sendQueued(),
        serverNow: now.subtract(const Duration(minutes: 4)),
      );
    });

    test('時刻にミリ秒より細かい端数があっても、歩数の区間は開始から分単位ちょうどになる', () async {
      final fractional = DateTime.utc(2026, 12, 29, 9, 30, 0, 123, 456);
      await generatorAt(fractional).enqueueWalk();

      _expectAcceptedByServer(await sendQueued(), serverNow: fractional);
    });

    test('ローカル時刻の時計でも、サーバーの検証を通る', () async {
      final local = DateTime(2026, 12, 29, 18, 30, 15);
      await generatorAt(local).enqueueWalk();

      _expectAcceptedByServer(await sendQueued(), serverNow: local.toUtc());
    });
  });
}
