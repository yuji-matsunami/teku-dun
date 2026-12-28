import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/app.dart';
import 'package:teku_dun/src/gateway/health_gateway.dart';
import 'package:teku_dun/src/providers/app_providers.dart';
import 'package:teku_dun/src/sync/event_resend_scheduler.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';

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

/// A scheduler that only counts how often it is started, so that the app does
/// not open the event queue or use the connectivity plugin.
class _FakeScheduler implements EventResendScheduler {
  var startCount = 0;

  @override
  Future<void> start() async => startCount++;

  @override
  void handleLifecycle(AppLifecycleState state) {}

  @override
  Future<ResendReport> resendNow() async => const ResendReport();

  @override
  Future<void> dispose() async {}
}

Widget _testApp(HealthGateway gateway, {EventResendScheduler? scheduler}) {
  return ProviderScope(
    overrides: [
      healthGatewayProvider.overrideWithValue(gateway),
      eventResendSchedulerProvider.overrideWithValue(
        scheduler ?? _FakeScheduler(),
      ),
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
    final scheduler = _FakeScheduler();
    final gateway = _FakeHealthGateway([
      () => Future<HealthCheck>.value(const HealthCheck.healthy()),
    ]);

    await tester.pumpWidget(_testApp(gateway, scheduler: scheduler));
    await tester.pumpAndSettle();

    expect(scheduler.startCount, 1);
  });
}
