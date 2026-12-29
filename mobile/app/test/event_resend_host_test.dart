import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/providers/app_providers.dart';
import 'package:teku_dun/src/ui/event_resend_host.dart';

import 'support/fake_event_resend_scheduler.dart';

const _childKey = ValueKey('child');

Widget _host(FakeEventResendScheduler scheduler) {
  return ProviderScope(
    overrides: [eventResendSchedulerProvider.overrideWithValue(scheduler)],
    child: const EventResendHost(child: SizedBox(key: _childKey)),
  );
}

void main() {
  /// Moves the app through [states], the way the engine reports a change.
  void moveTo(WidgetTester tester, List<AppLifecycleState> states) {
    for (final state in states) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  testWidgets('表示されるときにスケジューラーを開始し、childをそのまま表示する', (tester) async {
    final scheduler = FakeEventResendScheduler();

    await tester.pumpWidget(_host(scheduler));

    expect(scheduler.startCount, 1);
    expect(find.byKey(_childKey), findsOneWidget);
  });

  testWidgets('作り直されても、スケジューラーを開始し直さない', (tester) async {
    final scheduler = FakeEventResendScheduler();
    await tester.pumpWidget(_host(scheduler));

    await tester.pumpWidget(_host(scheduler));
    await tester.pump();

    expect(scheduler.startCount, 1);
  });

  testWidgets('アプリの状態の変化を、起きた順にスケジューラーへ渡す', (tester) async {
    final scheduler = FakeEventResendScheduler();
    await tester.pumpWidget(_host(scheduler));

    moveTo(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);

    expect(scheduler.states, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
  });

  testWidgets('ツリーから外れた後は、アプリの状態の変化を渡さない', (tester) async {
    final scheduler = FakeEventResendScheduler();
    await tester.pumpWidget(_host(scheduler));
    await tester.pumpWidget(const SizedBox());

    moveTo(tester, [AppLifecycleState.inactive, AppLifecycleState.hidden]);

    expect(scheduler.states, isEmpty);
  });

  testWidgets('スケジューラーの開始に失敗したら、エラーを報告して、childは表示し続ける', (tester) async {
    final scheduler = FakeEventResendScheduler()
      ..onStart = () async => throw StateError('database is locked');

    await tester.pumpWidget(_host(scheduler));
    await tester.pump();

    expect(tester.takeException(), isA<StateError>());
    expect(find.byKey(_childKey), findsOneWidget);
  });

  testWidgets('スケジューラーの開始に失敗したら、アプリの状態の変化を渡さなくなる', (tester) async {
    final scheduler = FakeEventResendScheduler()
      ..onStart = () async => throw StateError('database is locked');
    await tester.pumpWidget(_host(scheduler));
    await tester.pump();
    tester.takeException();

    moveTo(tester, [AppLifecycleState.inactive, AppLifecycleState.hidden]);

    expect(scheduler.states, isEmpty);
  });

  testWidgets('ツリーから外れた後にスケジューラーの開始が失敗しても、エラーを報告するだけで済む', (tester) async {
    final starting = Completer<void>();
    final scheduler = FakeEventResendScheduler()
      ..onStart = () => starting.future;
    await tester.pumpWidget(_host(scheduler));
    await tester.pumpWidget(const SizedBox());

    starting.completeError(StateError('database is locked'));
    await tester.pump();

    // Only the failure of the start itself is reported, not a second error from
    // disposing the lifecycle listener again.
    expect(tester.takeException(), isA<StateError>());
  });

  testWidgets('スケジューラーを用意できなければ、エラーを報告して、childは表示し続ける', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          eventResendSchedulerProvider.overrideWith(
            (ref) => throw StateError('no API base URL'),
          ),
        ],
        child: const EventResendHost(child: SizedBox(key: _childKey)),
      ),
    );

    expect(tester.takeException().toString(), contains('no API base URL'));
    expect(find.byKey(_childKey), findsOneWidget);
  });
}
