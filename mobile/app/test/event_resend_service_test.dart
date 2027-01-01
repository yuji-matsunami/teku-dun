import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/data/local/event_queue_repository.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';
import 'package:teku_dun/src/sync/walk_event_sender.dart';

String _uuid(int n) {
  return '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
}

Future<QueuedEvent> _row(AppDatabase database, String id) {
  return (database.select(
    database.queuedEvents,
  )..where((t) => t.id.equals(id))).getSingle();
}

Map<String, Object?> _payload(QueuedEvent row) {
  return jsonDecode(row.payload) as Map<String, Object?>;
}

/// A sender that records what it is given and answers as told.
class _FakeSender implements WalkEventSender {
  /// The rows handed to [send], in order.
  final sent = <QueuedEvent>[];

  /// The answer for each row id; a row that is not listed is accepted.
  final results = <String, SendResult>{};

  /// Errors to throw for row ids instead of answering.
  final errors = <String, Object>{};

  /// Runs while a row is being sent, before the answer is given.
  Future<void> Function(QueuedEvent event)? whileSending;

  /// The most sends that were under way at the same time.
  int maxInFlight = 0;

  var _inFlight = 0;

  @override
  Future<SendResult> send(QueuedEvent event) async {
    sent.add(event);
    _inFlight++;
    maxInFlight = max(maxInFlight, _inFlight);
    try {
      await whileSending?.call(event);
      final error = errors[event.id];
      if (error != null) throw error;
      return results[event.id] ?? const SendAccepted();
    } finally {
      _inFlight--;
    }
  }
}

/// A queue whose first [markSent] fails after the send, like a database that
/// is locked just when the result is to be written.
class _QueueFailingMarkSentOnce extends EventQueueRepository {
  _QueueFailingMarkSentOnce(super.database);

  var _failed = false;

  @override
  Future<bool> markSent(String id, int revision) {
    if (_failed) return super.markSent(id, revision);
    _failed = true;
    throw StateError('database is locked');
  }
}

/// A queue whose first [sessionsAwaitingSend] waits for [release] and then
/// fails, like a database error in the middle of a pass.
class _QueueFailingOnce extends EventQueueRepository {
  _QueueFailingOnce(super.database);

  final entered = Completer<void>();
  final release = Completer<void>();
  var _failed = false;

  @override
  Future<List<QueuedEvent>> sessionsAwaitingSend() async {
    if (_failed) return super.sessionsAwaitingSend();
    _failed = true;
    entered.complete();
    await release.future;
    throw StateError('database is locked');
  }
}

void main() {
  final sessionStart = DateTime.utc(2026, 9, 29, 9, 0, 0);

  late AppDatabase database;
  late EventQueueRepository repository;
  late _FakeSender sender;
  late EventResendService service;
  var idCount = 0;

  setUp(() {
    idCount = 0;
    database = AppDatabase(NativeDatabase.memory());
    repository = EventQueueRepository(
      database,
      now: () => DateTime.utc(2026, 9, 29, 12, 0, 0),
      generateId: () => _uuid(++idCount),
    );
    sender = _FakeSender();
    service = EventResendService(repository, sender);
  });

  tearDown(() async {
    await database.close();
  });

  Future<String> enqueueSession([DateTime? startedAt]) {
    return repository.enqueueSession(startedAt ?? sessionStart);
  }

  Future<String> enqueueLocation(String sessionId, {int second = 5}) {
    return repository.enqueueLocation(
      sessionId: sessionId,
      recordedAt: sessionStart.add(Duration(seconds: second)),
      latitude: 35.681236,
      longitude: 139.767125,
      accuracyM: 4.5,
    );
  }

  Future<String> upsertSteps(
    String sessionId, {
    String? eventId,
    int minute = 1,
    int steps = 100,
  }) {
    return repository.upsertSteps(
      sessionId: sessionId,
      eventId: eventId,
      start: sessionStart.add(Duration(minutes: minute)),
      end: sessionStart.add(Duration(minutes: minute + 1)),
      steps: steps,
    );
  }

  // The helpers below move a row through the repository the way an earlier
  // run of the service would have.
  Future<QueuedEvent> claim(String id) async {
    return (await repository.markSending(id))!;
  }

  Future<void> accept(String id) async {
    final row = await claim(id);
    await repository.markSent(row.id, row.revision);
  }

  List<String> sentIds() => sender.sent.map((e) => e.id).toList();

  final laterStart = sessionStart.add(const Duration(hours: 1));

  group('resendPending', () {
    test('送るものがなければ何も送らず、空のレポートを返す', () async {
      expect(await service.resendPending(), const ResendReport());

      await accept(await enqueueSession());
      expect(await service.resendPending(), const ResendReport());
      expect(sender.sent, isEmpty);
    });

    test('セッション行を先に、続けて位置と歩数をcapturedAtの昇順で送り、すべてsentにする', () async {
      final session = await enqueueSession();
      final steps = await upsertSteps(session, minute: 1);
      final location30 = await enqueueLocation(session, second: 30);
      final location10 = await enqueueLocation(session, second: 10);

      final report = await service.resendPending();

      final order = [session, location10, location30, steps];
      expect(sentIds(), order);
      expect(report, const ResendReport(sent: 4));
      for (final id in order) {
        final row = await _row(database, id);
        expect(row.status, QueuedEventStatus.sent);
        expect(row.attemptCount, 0);
      }
    });

    test('セッションは開始が古い順に、自分のイベントを送ってから次のセッションへ進む', () async {
      final later = await enqueueSession(laterStart);
      final earlier = await enqueueSession();
      final laterLocation = await enqueueLocation(later);
      final earlierLocation = await enqueueLocation(earlier);

      await service.resendPending();

      expect(sentIds(), [earlier, earlierLocation, later, laterLocation]);
    });

    test('送信済みのセッションは送り直さず、未送信の子だけを送る', () async {
      final session = await enqueueSession();
      await accept(session);
      final location = await enqueueLocation(session);

      final report = await service.resendPending();

      expect(sentIds(), [location]);
      expect(report, const ResendReport(sent: 1));
    });

    test('senderには、sendingにした行を更新後の最新のpayloadとrevisionで渡す', () async {
      final session = await enqueueSession();
      final id = await upsertSteps(session, steps: 10);
      await upsertSteps(session, eventId: id, steps: 25);

      await service.resendPending();

      final steps = sender.sent.last;
      expect(steps.id, id);
      expect(steps.status, QueuedEventStatus.sending);
      expect(steps.revision, 2);
      expect(_payload(steps)['steps'], 25);
    });

    test('位置がrejectedになったら、理由を記録して残りのイベントを送り続ける', () async {
      final session = await enqueueSession();
      final refused = await enqueueLocation(session, second: 5);
      final accepted = await enqueueLocation(session, second: 10);
      sender.results[refused] = const SendRejected('HTTP 400');

      final report = await service.resendPending();

      expect(sentIds(), [session, refused, accepted]);
      expect(report, const ResendReport(sent: 2, rejected: 1));
      final row = await _row(database, refused);
      expect(row.status, QueuedEventStatus.rejected);
      expect(row.attemptCount, 1);
      expect(row.lastError, 'HTTP 400');
      expect((await _row(database, accepted)).status, QueuedEventStatus.sent);
    });

    test('セッション行がrejectedになったら、その子は送らず次のセッションへ進む', () async {
      final refused = await enqueueSession();
      final heldBack = await enqueueLocation(refused);
      final next = await enqueueSession(laterStart);
      final nextLocation = await enqueueLocation(next);
      sender.results[refused] = const SendRejected('HTTP 409');

      final report = await service.resendPending();

      expect(sentIds(), [refused, next, nextLocation]);
      expect(report, const ResendReport(sent: 2, rejected: 1));
      final session = await _row(database, refused);
      expect(session.status, QueuedEventStatus.rejected);
      expect(session.lastError, 'HTTP 409');
      final child = await _row(database, heldBack);
      expect(child.status, QueuedEventStatus.pending);
      expect(child.attemptCount, 0);
    });

    test('rejectedのセッションはrequeueRejectedで戻すまで再送されず、戻すと子も続けて送られる', () async {
      final session = await enqueueSession();
      final location = await enqueueLocation(session);
      sender.results[session] = const SendRejected('HTTP 409');
      await service.resendPending();
      sender.sent.clear();

      expect(await service.resendPending(), const ResendReport());
      expect(sender.sent, isEmpty);

      sender.results.clear();
      await repository.requeueRejected(id: session);
      final report = await service.resendPending();

      expect(sentIds(), [session, location]);
      expect(report, const ResendReport(sent: 2));
    });

    test('子が404なら、その子は失敗として残し、セッションをpendingに戻して、そのセッションの残りは次の回に回す', () async {
      final session = await enqueueSession();
      final first = await enqueueLocation(session, second: 5);
      final missing = await enqueueLocation(session, second: 10);
      final after = await enqueueLocation(session, second: 15);
      final other = await enqueueSession(laterStart);
      await accept(session);
      sender.results[missing] = const SendSessionMissing('HTTP 404');

      final report = await service.resendPending();

      expect(sentIds(), [first, missing, other]);
      expect(report, const ResendReport(sent: 2, retryable: 1));
      final parent = await _row(database, session);
      expect(parent.status, QueuedEventStatus.pending);
      expect(parent.sentAt, isNull);
      final child = await _row(database, missing);
      expect(child.status, QueuedEventStatus.pending);
      expect(child.attemptCount, 1);
      expect(child.lastError, 'HTTP 404');
      expect((await _row(database, after)).status, QueuedEventStatus.pending);
    });

    test('404のあとの回では、セッション行から送り直してから残りの子を送る', () async {
      final session = await enqueueSession();
      final missing = await enqueueLocation(session, second: 10);
      final after = await enqueueLocation(session, second: 15);
      await accept(session);
      sender.results[missing] = const SendSessionMissing('HTTP 404');
      await service.resendPending();
      sender.sent.clear();
      sender.results.clear();

      final report = await service.resendPending();

      expect(sentIds(), [session, missing, after]);
      expect(report, const ResendReport(sent: 3));
      for (final id in [session, missing, after]) {
        expect((await _row(database, id)).status, QueuedEventStatus.sent);
      }
    });

    test('子が404なら、送信済みだった子も次の回でセッションの後に送り直す', () async {
      final session = await enqueueSession();
      final first = await enqueueLocation(session, second: 5);
      final second = await enqueueLocation(session, second: 10);
      await service.resendPending();
      // The server loses the session and its events, and a new event comes.
      final added = await enqueueLocation(session, second: 15);
      sender.sent.clear();
      sender.results[added] = const SendSessionMissing('HTTP 404');
      await service.resendPending();
      sender.sent.clear();
      sender.results.clear();

      final report = await service.resendPending();

      expect(sentIds(), [session, first, second, added]);
      expect(report, const ResendReport(sent: 4));
    });

    test('セッション行が後回しなら、その子は送らず、打ち切らずに次のセッションへ進む', () async {
      final ahead = await enqueueSession();
      final heldBack = await enqueueLocation(ahead);
      final next = await enqueueSession(laterStart);
      final nextLocation = await enqueueLocation(next);
      sender.results[ahead] = const SendDeferred('HTTP 400: ahead');

      final report = await service.resendPending();

      expect(sentIds(), [ahead, next, nextLocation]);
      expect(report, const ResendReport(sent: 2, retryable: 1));
      final row = await _row(database, ahead);
      expect(row.status, QueuedEventStatus.pending);
      expect(row.lastError, 'HTTP 400: ahead');
      expect(
        (await _row(database, heldBack)).status,
        QueuedEventStatus.pending,
      );
    });

    test('子が後回しなら、そのセッションの残りは次の回に回し、打ち切らずに次のセッションへ進む', () async {
      final session = await enqueueSession();
      final first = await enqueueLocation(session, second: 5);
      final ahead = await enqueueLocation(session, second: 10);
      final after = await enqueueLocation(session, second: 15);
      final next = await enqueueSession(laterStart);
      sender.results[ahead] = const SendDeferred('HTTP 400: ahead');

      final report = await service.resendPending();

      expect(sentIds(), [session, first, ahead, next]);
      expect(report, const ResendReport(sent: 3, retryable: 1));
      expect((await _row(database, ahead)).status, QueuedEventStatus.pending);
      expect((await _row(database, after)).status, QueuedEventStatus.pending);
    });

    test('セッション行が404なら、pendingのまま失敗として残し、子は送らず次のセッションへ進む', () async {
      final missing = await enqueueSession();
      final heldBack = await enqueueLocation(missing);
      final next = await enqueueSession(laterStart);
      sender.results[missing] = const SendSessionMissing('HTTP 404');

      final report = await service.resendPending();

      expect(sentIds(), [missing, next]);
      expect(report, const ResendReport(sent: 1, retryable: 1));
      final session = await _row(database, missing);
      expect(session.status, QueuedEventStatus.pending);
      expect(session.attemptCount, 1);
      expect(session.lastError, 'HTTP 404');
      expect(
        (await _row(database, heldBack)).status,
        QueuedEventStatus.pending,
      );
    });

    test('一時失敗なら、その行をpendingに戻して理由を記録し、この回の再送全体を打ち切る', () async {
      final session = await enqueueSession();
      final failing = await enqueueLocation(session, second: 5);
      final untouched = await enqueueLocation(session, second: 10);
      final next = await enqueueSession(laterStart);
      final nextLocation = await enqueueLocation(next);
      sender.results[failing] = const SendRetryable('timeout');

      final report = await service.resendPending();

      expect(sentIds(), [session, failing]);
      expect(
        report,
        const ResendReport(sent: 1, retryable: 1, interrupted: true),
      );
      final row = await _row(database, failing);
      expect(row.status, QueuedEventStatus.pending);
      expect(row.attemptCount, 1);
      expect(row.lastError, 'timeout');
      for (final id in [untouched, next, nextLocation]) {
        final row = await _row(database, id);
        expect(row.status, QueuedEventStatus.pending);
        expect(row.attemptCount, 0);
      }
    });

    test('セッション行が一時失敗なら、その子も後ろのセッションも送らずに打ち切る', () async {
      final failing = await enqueueSession();
      final heldBack = await enqueueLocation(failing);
      final next = await enqueueSession(laterStart);
      sender.results[failing] = const SendRetryable('HTTP 503');

      final report = await service.resendPending();

      expect(sentIds(), [failing]);
      expect(report, const ResendReport(retryable: 1, interrupted: true));
      expect((await _row(database, failing)).attemptCount, 1);
      expect((await _row(database, heldBack)).attemptCount, 0);
      expect((await _row(database, next)).status, QueuedEventStatus.pending);
    });

    test('打ち切られた行は次の回で順に送り直され、成功すると失敗理由が消えてsentになる', () async {
      final session = await enqueueSession();
      final failing = await enqueueLocation(session, second: 5);
      final untouched = await enqueueLocation(session, second: 10);
      final next = await enqueueSession(laterStart);
      sender.results[failing] = const SendRetryable('timeout');
      await service.resendPending();
      sender.sent.clear();
      sender.results.clear();

      final report = await service.resendPending();

      expect(sentIds(), [failing, untouched, next]);
      expect(report, const ResendReport(sent: 3));
      final row = await _row(database, failing);
      expect(row.status, QueuedEventStatus.sent);
      expect(row.attemptCount, 1);
      expect(row.lastError, isNull);
    });

    test('senderが例外を投げたら、そのエラー文字列を理由に一時失敗として扱い、この回を打ち切る', () async {
      final session = await enqueueSession();
      final failing = await enqueueLocation(session, second: 5);
      final untouched = await enqueueLocation(session, second: 10);
      sender.errors[failing] = Exception('connection reset');

      final report = await service.resendPending();

      expect(sentIds(), [session, failing]);
      expect(
        report,
        const ResendReport(sent: 1, retryable: 1, interrupted: true),
      );
      final row = await _row(database, failing);
      expect(row.status, QueuedEventStatus.pending);
      expect(row.attemptCount, 1);
      expect(row.lastError, 'Exception: connection reset');
      expect(
        (await _row(database, untouched)).status,
        QueuedEventStatus.pending,
      );
    });

    test('他で送信中にされて取れなかった行は送らずに飛ばし、残りを送る', () async {
      final session = await enqueueSession();
      final first = await enqueueLocation(session, second: 5);
      final taken = await enqueueLocation(session, second: 10);
      final last = await enqueueLocation(session, second: 15);
      // While the first is being sent, something else claims the second.
      sender.whileSending = (event) async {
        if (event.id == first) await repository.markSending(taken);
      };

      final report = await service.resendPending();

      expect(sentIds(), [session, first, last]);
      expect(report, const ResendReport(sent: 3));
      expect((await _row(database, taken)).status, QueuedEventStatus.sending);
    });

    final answers = <String, SendResult>{
      'Accepted': const SendAccepted(),
      'Retryable': const SendRetryable('timeout'),
      'Rejected': const SendRejected('HTTP 400'),
    };
    for (final MapEntry(key: name, value: answer) in answers.entries) {
      test('送信中に歩数が更新されたら、$nameの結果は新しい行に反映せず、新しいrevisionを次の回で送る', () async {
        final session = await enqueueSession();
        final id = await upsertSteps(session, steps: 10);
        sender.results[id] = answer;
        // The steps are updated after revision 1 was handed to the sender and
        // before its answer comes back.
        sender.whileSending = (event) async {
          if (event.id == id) {
            await upsertSteps(session, eventId: id, steps: 25);
          }
        };

        await service.resendPending();

        final row = await _row(database, id);
        expect(row.status, QueuedEventStatus.pending);
        expect(row.revision, 2);
        expect(row.attemptCount, 0);
        expect(row.lastError, isNull);
        expect(row.sentAt, isNull);

        sender.results.clear();
        sender.whileSending = null;
        final report = await service.resendPending();

        expect(report, const ResendReport(sent: 1));
        expect(sender.sent.last.revision, 2);
        expect(_payload(sender.sent.last)['steps'], 25);
        expect((await _row(database, id)).status, QueuedEventStatus.sent);
      });
    }
  });

  group('recoverInterrupted', () {
    test('sendingのまま残った行をpendingに戻して件数を返し、次の再送で送る', () async {
      final session = await enqueueSession();
      final location = await enqueueLocation(session);
      await claim(session);
      await claim(location);

      expect(await service.recoverInterrupted(), 2);

      expect(await service.resendPending(), const ResendReport(sent: 2));
      expect(sentIds(), [session, location]);
    });
  });

  group('結果を記録できなかった行', () {
    test('セッション行の結果を記録できずに回が失敗しても、次の回でセッションから送り直し、子も送る', () async {
      final queue = _QueueFailingMarkSentOnce(database);
      service = EventResendService(queue, sender);
      final session = await enqueueSession();
      final locations = [
        for (final second in [5, 10, 15])
          await enqueueLocation(session, second: second),
      ];

      await expectLater(service.resendPending(), throwsStateError);
      expect((await _row(database, session)).status, QueuedEventStatus.sending);

      expect(await service.resendPending(), const ResendReport(sent: 4));
      expect(sentIds(), [session, session, ...locations]);
    });

    test('行が送信中のまま残っていたら、回の始めにpendingに戻して送る', () async {
      final session = await enqueueSession();
      final location = await enqueueLocation(session);
      await claim(session);
      await claim(location);

      expect(await service.resendPending(), const ResendReport(sent: 2));
      expect(sentIds(), [session, location]);
    });
  });

  group('同時実行', () {
    test('実行中に呼ばれたら、実行中の回が終わってから1回だけ回し、追加された行も送る', () async {
      final session = await enqueueSession();
      final first = await enqueueLocation(session, second: 5);
      final sending = Completer<void>();
      final release = Completer<void>();
      sender.whileSending = (event) async {
        if (event.id != first) return;
        sending.complete();
        await release.future;
      };

      final running = service.resendPending();
      await sending.future;
      // The running pass has already read the events of the session, so it
      // does not see this one.
      final added = await enqueueLocation(session, second: 30);
      final second = service.resendPending();
      final third = service.resendPending();
      release.complete();

      expect(await running, const ResendReport(sent: 2));
      expect(await second, const ResendReport(sent: 1));
      expect(await third, const ResendReport(sent: 1));
      expect(sentIds(), [session, first, added]);
      expect(sender.maxInFlight, 1);
    });

    test('実行中の回が例外で終わっても、待っていた呼び出しは次の回を実行する', () async {
      final queue = _QueueFailingOnce(database);
      service = EventResendService(queue, sender);
      final session = await enqueueSession();

      final failing = service.resendPending();
      await queue.entered.future;
      final waiting = service.resendPending();
      queue.release.complete();

      await expectLater(failing, throwsStateError);
      expect(await waiting, const ResendReport(sent: 1));
      expect(sentIds(), [session]);
    });
  });
}
