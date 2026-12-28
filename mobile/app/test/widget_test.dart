import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/app.dart';
import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/gateway/health_gateway.dart';
import 'package:teku_dun/src/providers/app_providers.dart';
import 'package:teku_dun/src/sync/event_resend_scheduler.dart';

import 'support/fake_event_resend_scheduler.dart';

class _FakeHealthGateway implements HealthGateway {
  _FakeHealthGateway(this._responses);

  final List<Future<HealthCheck> Function()> _responses;
  var calls = 0;

  @override
  Future<HealthCheck> check() {
    final response = _responses[calls]();
    calls++;
    return response;
  }
}

Widget _testApp(
  HealthGateway gateway, {
  EventResendScheduler? scheduler,
  List<Override> overrides = const [],
}) {
  return ProviderScope(
    overrides: [
      healthGatewayProvider.overrideWithValue(gateway),
      eventResendSchedulerProvider.overrideWithValue(
        scheduler ?? FakeEventResendScheduler(),
      ),
      ...overrides,
    ],
    child: const TekuDunApp(),
  );
}

void main() {
  testWidgets('ヘルスチェック成功時に読み込み中から成功表示へ切り替わる', (
    tester,
  ) async {
    final response = Completer<HealthCheck>();
    final gateway = _FakeHealthGateway([() => response.future]);

    await tester.pumpWidget(_testApp(gateway));
    expect(find.text('Connecting to the API...'), findsOneWidget);

    response.complete(const HealthCheck.healthy());
    await tester.pumpAndSettle();

    expect(find.text('API is healthy'), findsOneWidget);
    expect(find.text('The health check returned OK.'), findsOneWidget);
  });

  testWidgets('ヘルスチェック失敗時に内部エラーを表示せず再試行できる', (
    tester,
  ) async {
    final gateway = _FakeHealthGateway([
      () => Future<HealthCheck>.delayed(
        Duration.zero,
        () => throw const HealthGatewayException(),
      ),
      () => Future<HealthCheck>.value(const HealthCheck.healthy()),
    ]);

    await tester.pumpWidget(_testApp(gateway));
    await tester.pumpAndSettle();

    expect(find.text('Could not connect to the API.'), findsOneWidget);
    expect(find.text('The health check failed.'), findsNothing);
    expect(find.byKey(const ValueKey('health-retry-button')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('health-retry-button')));
    await tester.pumpAndSettle();

    expect(gateway.calls, 2);
    expect(find.text('API is healthy'), findsOneWidget);
  });

  testWidgets('アプリを表示すると、未送信イベントの再送スケジューラーを開始する', (tester) async {
    final scheduler = FakeEventResendScheduler();
    final gateway = _FakeHealthGateway([
      () => Future<HealthCheck>.value(const HealthCheck.healthy()),
    ]);

    await tester.pumpWidget(_testApp(gateway, scheduler: scheduler));
    await tester.pumpAndSettle();

    expect(scheduler.startCount, 1);
  });

  testWidgets('ヘルスチェック画面のボタンでイベントキュー画面を開き、戻ると元の画面に戻る', (tester) async {
    final gateway = _FakeHealthGateway([
      () => Future<HealthCheck>.value(const HealthCheck.healthy()),
    ]);
    await tester.pumpWidget(
      _testApp(
        gateway,
        overrides: [
          queueStatusCountsProvider.overrideWith(
            (ref) => Stream.value({
              for (final status in QueuedEventStatus.values) status: 0,
            }),
          ),
          recentQueuedEventsProvider.overrideWith(
            (ref) => Stream.value(const <QueuedEvent>[]),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('open-event-queue-button')));
    await tester.pumpAndSettle();

    expect(find.text('キューの状態'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-resend-button')), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('キューの状態'), findsNothing);
    expect(find.text('API is healthy'), findsOneWidget);
  });
}
