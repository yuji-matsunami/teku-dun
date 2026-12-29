import 'dart:async';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/data/local/event_queue_repository.dart';
import 'package:teku_dun/src/debug/synthetic_walk_generator.dart';
import 'package:teku_dun/src/providers/app_providers.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';
import 'package:teku_dun/src/ui/event_queue_page.dart';

import 'support/fake_event_resend_scheduler.dart';

/// An id whose first group differs from one row to the next, as the page shows
/// only that group.
String _id(int n) {
  return '${n.toRadixString(16).padLeft(8, '0')}-0000-4000-8000-000000000000';
}

const _enqueueButton = ValueKey('queue-enqueue-button');
const _resendButton = ValueKey('queue-resend-button');
const _requeueButton = ValueKey('queue-requeue-button');
const _resultKey = ValueKey('queue-result');

/// The count the page shows for [status].
String _count(WidgetTester tester, QueuedEventStatus status) {
  return tester
      .widget<Text>(find.byKey(ValueKey('queue-count-${status.name}')))
      .data!;
}

String _result(WidgetTester tester) {
  return tester.widget<SelectableText>(find.byKey(_resultKey)).data!;
}

bool _isEnabled(WidgetTester tester, Key key) {
  return tester.widget<ButtonStyleButton>(find.byKey(key)).enabled;
}

void main() {
  final now = DateTime.utc(2026, 12, 29, 9, 30);

  late AppDatabase database;
  late EventQueueRepository repository;
  late FakeEventResendScheduler scheduler;

  /// What the queue's clock reads; a test moves it to queue rows at different
  /// times.
  late DateTime clock;
  var idCount = 0;

  setUp(() {
    clock = now;
    idCount = 0;
    // Drift keeps a stream alive for a moment after its last listener has gone,
    // with a timer that a widget test reports as left over.
    database = AppDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    repository = EventQueueRepository(
      database,
      now: () => clock,
      generateId: () => _id(++idCount),
    );
    scheduler = FakeEventResendScheduler();
  });

  tearDown(() async {
    await database.close();
  });

  Widget page() {
    return ProviderScope(
      overrides: [
        eventQueueRepositoryProvider.overrideWithValue(repository),
        syntheticWalkGeneratorProvider.overrideWithValue(
          SyntheticWalkGenerator(repository, now: () => clock),
        ),
        eventResendSchedulerProvider.overrideWithValue(scheduler),
      ],
      child: const MaterialApp(home: EventQueuePage()),
    );
  }

  /// Shows the page and lets the queue's first values arrive.
  Future<void> showPage(WidgetTester tester) async {
    await tester.pumpWidget(page());
    await tester.pump();
  }

  group('キューの状態', () {
    testWidgets('件数を状態ごとに表示し、キューが変わるたびに更新する', (tester) async {
      await showPage(tester);
      for (final status in QueuedEventStatus.values) {
        expect(_count(tester, status), '0');
      }

      final session = await repository.enqueueSession(now);
      final location = await repository.enqueueLocation(
        sessionId: session,
        recordedAt: now,
        latitude: 35.0,
        longitude: 139.0,
        accuracyM: 5,
      );
      await tester.pump();
      expect(_count(tester, QueuedEventStatus.pending), '2');

      final sending = (await repository.markSending(location))!;
      await repository.markRejected(location, sending.revision, 'HTTP 400');
      await tester.pump();
      expect(_count(tester, QueuedEventStatus.pending), '1');
      expect(_count(tester, QueuedEventStatus.rejected), '1');
      expect(find.text('未送信 (pending)'), findsOneWidget);
      expect(find.text('送信中 (sending)'), findsOneWidget);
      expect(find.text('送信済み (sent)'), findsOneWidget);
      expect(find.text('拒否 (rejected)'), findsOneWidget);
    });

    testWidgets('キューを読み込めないときは、エラーを表示する', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            queueStatusCountsProvider.overrideWith(
              (ref) =>
                  Stream.error(StateError('no such column: attempt_count')),
            ),
            recentQueuedEventsProvider.overrideWith(
              (ref) =>
                  Stream.error(StateError('no such column: attempt_count')),
            ),
          ],
          child: const MaterialApp(home: EventQueuePage()),
        ),
      );
      await tester.pump();

      expect(
        find.text('キューを読み込めません: Bad state: no such column: attempt_count'),
        findsOneWidget,
      );
      expect(
        find.text('イベントを読み込めません: Bad state: no such column: attempt_count'),
        findsOneWidget,
      );
    });
  });

  group('最近のイベント', () {
    testWidgets('何もなければ、ないことを表示する', (tester) async {
      await showPage(tester);

      expect(find.text('イベントはありません。'), findsOneWidget);
    });

    testWidgets('新しい順に、種類と短いIDと状態を表示する', (tester) async {
      final session = await repository.enqueueSession(now);
      clock = clock.add(const Duration(seconds: 1));
      final location = await repository.enqueueLocation(
        sessionId: session,
        recordedAt: now,
        latitude: 35.0,
        longitude: 139.0,
        accuracyM: 5,
      );
      final sending = (await repository.markSending(location))!;
      await repository.markSent(location, sending.revision);
      await showPage(tester);

      final locationRow = find.byKey(ValueKey('queue-row-$location'));
      final sessionRow = find.byKey(ValueKey('queue-row-$session'));
      expect(
        tester.getTopLeft(locationRow).dy,
        lessThan(tester.getTopLeft(sessionRow).dy),
      );
      expect(
        find.descendant(of: locationRow, matching: find.text('位置  00000002')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: locationRow, matching: find.text('送信済み')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sessionRow, matching: find.text('セッション  00000001')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sessionRow, matching: find.text('未送信')),
        findsOneWidget,
      );
    });

    testWidgets('失敗した行には、失敗の回数と理由を表示する', (tester) async {
      final session = await repository.enqueueSession(now);
      final sending = (await repository.markSending(session))!;
      await repository.markRetryable(
        session,
        sending.revision,
        'connectionError: Network is unreachable',
      );
      await showPage(tester);

      expect(
        find.descendant(
          of: find.byKey(ValueKey('queue-row-$session')),
          matching: find.text(
            '失敗 1 回: connectionError: Network is unreachable',
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets('取得・追加・送信を試みた時刻を、端末の時刻で表示する', (tester) async {
      String clockTime(DateTime time) {
        final local = time.toLocal();
        String two(int n) => n.toString().padLeft(2, '0');
        return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
      }

      final capturedAt = now.subtract(const Duration(minutes: 2, seconds: 5));
      clock = now.add(const Duration(seconds: 3));
      final session = await repository.enqueueSession(capturedAt);
      final waiting = await repository.enqueueSession(capturedAt);
      clock = now.add(const Duration(seconds: 42));
      final sending = (await repository.markSending(session))!;
      await repository.markRetryable(session, sending.revision, 'timeout');
      await showPage(tester);

      final captured = clockTime(capturedAt);
      final queued = clockTime(now.add(const Duration(seconds: 3)));
      final attempted = clockTime(now.add(const Duration(seconds: 42)));
      expect(
        find.descendant(
          of: find.byKey(ValueKey('queue-row-$session')),
          matching: find.text('取得 $captured  追加 $queued  試行 $attempted'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(ValueKey('queue-row-$waiting')),
          matching: find.text('取得 $captured  追加 $queued'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('失敗のない行には、失敗の欄を出さない', (tester) async {
      await repository.enqueueSession(now);
      await showPage(tester);

      expect(find.textContaining('失敗'), findsNothing);
    });
  });

  group('合成イベントを作成', () {
    testWidgets('セッション1件、位置6件、歩数3件を未送信として追加し、結果にセッションIDを表示する', (tester) async {
      await showPage(tester);

      await tester.tap(find.byKey(_enqueueButton));
      await tester.pump();

      expect(_count(tester, QueuedEventStatus.pending), '10');
      expect(
        _result(tester),
        'セッション 1 件、位置 6 件、歩数 3 件を未送信として追加しました。\n'
        'セッション ID: ${_id(1)}',
      );
      expect(find.byKey(ValueKey('queue-row-${_id(1)}')), findsOneWidget);
    });

    testWidgets('押すたびに別の散歩を追加する', (tester) async {
      await showPage(tester);

      await tester.tap(find.byKey(_enqueueButton));
      await tester.pump();
      await tester.tap(find.byKey(_enqueueButton));
      await tester.pump();

      expect(_count(tester, QueuedEventStatus.pending), '20');
    });
  });

  group('今すぐ再送', () {
    testWidgets('スケジューラーに再送させ、結果の件数を表示する', (tester) async {
      scheduler.onResendNow = () async {
        return const ResendReport(sent: 8, retryable: 1, rejected: 1);
      };
      await showPage(tester);

      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      expect(scheduler.resendNowCount, 1);
      expect(
        _result(tester),
        '再送しました。\n'
        '送信できた: 8 件\n'
        '一時失敗（未送信のまま）: 1 件\n'
        '拒否: 1 件',
      );
    });

    testWidgets('途中で打ち切られたときは、そのことも表示する', (tester) async {
      scheduler.onResendNow = () async {
        return const ResendReport(retryable: 1, interrupted: true);
      };
      await showPage(tester);

      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      expect(_result(tester), contains('一時失敗（未送信のまま）: 1 件'));
      expect(_result(tester), contains('途中で打ち切りました'));
    });

    testWidgets('再送が終わるまで、ボタンを押せない', (tester) async {
      final report = Completer<ResendReport>();
      scheduler.onResendNow = () => report.future;
      await showPage(tester);

      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      expect(_isEnabled(tester, _enqueueButton), isFalse);
      expect(_isEnabled(tester, _resendButton), isFalse);
      expect(_isEnabled(tester, _requeueButton), isFalse);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      report.complete(const ResendReport(sent: 1));
      await tester.pump();

      expect(_isEnabled(tester, _enqueueButton), isTrue);
      expect(_isEnabled(tester, _resendButton), isTrue);
      expect(_isEnabled(tester, _requeueButton), isTrue);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(_result(tester), contains('送信できた: 1 件'));
    });

    testWidgets('再送が失敗したら、エラーを表示して、もう一度押せるようにする', (tester) async {
      scheduler.onResendNow = () async =>
          throw StateError('database is locked');
      await showPage(tester);

      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      expect(_result(tester), '失敗しました: Bad state: database is locked');
      final context = tester.element(find.byKey(_resultKey));
      expect(
        tester.widget<SelectableText>(find.byKey(_resultKey)).style?.color,
        Theme.of(context).colorScheme.error,
      );
      expect(_isEnabled(tester, _resendButton), isTrue);
    });

    testWidgets('スケジューラーを用意できないときも、エラーを表示する', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            eventQueueRepositoryProvider.overrideWithValue(repository),
            eventResendSchedulerProvider.overrideWith(
              (ref) => throw StateError('no API base URL'),
            ),
          ],
          child: const MaterialApp(home: EventQueuePage()),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      expect(_result(tester), '失敗しました: Bad state: no API base URL');
    });

    testWidgets('再送の結果を待つ間にページを閉じても、エラーにならない', (tester) async {
      final report = Completer<ResendReport>();
      scheduler.onResendNow = () => report.future;
      await showPage(tester);
      await tester.tap(find.byKey(_resendButton));
      await tester.pump();

      await tester.pumpWidget(const SizedBox());
      report.complete(const ResendReport());
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  });

  group('rejectedを再キュー', () {
    testWidgets('rejectedの行を未送信に戻し、戻した件数を表示する', (tester) async {
      final session = await repository.enqueueSession(now);
      for (final second in [1, 2]) {
        final location = await repository.enqueueLocation(
          sessionId: session,
          recordedAt: now.add(Duration(seconds: second)),
          latitude: 35.0,
          longitude: 139.0,
          accuracyM: 5,
        );
        final sending = (await repository.markSending(location))!;
        await repository.markRejected(location, sending.revision, 'HTTP 400');
      }
      await showPage(tester);
      expect(_count(tester, QueuedEventStatus.rejected), '2');

      await tester.tap(find.byKey(_requeueButton));
      await tester.pump();

      expect(_result(tester), 'rejected の 2 件を未送信に戻しました。');
      expect(_count(tester, QueuedEventStatus.rejected), '0');
      expect(_count(tester, QueuedEventStatus.pending), '3');
    });

    testWidgets('rejectedの行がないときは、0件と表示する', (tester) async {
      await showPage(tester);

      await tester.tap(find.byKey(_requeueButton));
      await tester.pump();

      expect(_result(tester), 'rejected の 0 件を未送信に戻しました。');
    });
  });

  testWidgets('狭い画面でも、長い結果や理由がはみ出さない', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final session = await repository.enqueueSession(now);
    final sending = (await repository.markSending(session))!;
    await repository.markRetryable(
      session,
      sending.revision,
      'connectionError: DioException [connection error]: The connection '
      'errored: Connection refused (OS Error: Connection refused, errno = 111)',
    );
    scheduler.onResendNow = () async {
      return const ResendReport(
        sent: 100,
        retryable: 100,
        rejected: 100,
        interrupted: true,
      );
    };
    await showPage(tester);

    await tester.tap(find.byKey(_resendButton));
    await tester.pump();
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pump();

    expect(tester.takeException(), isNull);
  });
}
