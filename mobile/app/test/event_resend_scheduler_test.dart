import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/data/local/event_queue_repository.dart';
import 'package:teku_dun/src/sync/event_resend_scheduler.dart';
import 'package:teku_dun/src/sync/event_resend_service.dart';
import 'package:teku_dun/src/sync/network_signal.dart';
import 'package:teku_dun/src/sync/walk_event_sender.dart';

/// A service that records its calls and answers as told.
class _FakeService implements EventResendService {
  /// The calls so far, in order: 'recover' and 'resend'.
  final calls = <String>[];

  /// While set, [recoverInterrupted] does not finish until it is completed.
  Completer<int>? recovering;

  /// Answers the [call]th call (counting from 1) to [resendPending].
  Future<ResendReport> Function(int call) onResend = _answerNothingToSend;

  static Future<ResendReport> _answerNothingToSend(int call) async {
    return const ResendReport();
  }

  int get resendCount => calls.where((call) => call == 'resend').length;

  @override
  Future<int> recoverInterrupted() {
    calls.add('recover');
    return recovering?.future ?? Future<int>.value(0);
  }

  @override
  Future<ResendReport> resendPending() {
    calls.add('resend');
    return onResend(resendCount);
  }
}

/// A sender for which every send takes 5 s and then fails in a way worth
/// retrying, like a server that cannot be reached within the timeout.
class _SlowFailingSender implements WalkEventSender {
  _SlowFailingSender(this._async);

  final FakeAsync _async;

  /// The times, in whole seconds, at which sends started.
  final starts = <int>[];

  @override
  Future<SendResult> send(QueuedEvent event) {
    starts.add(_async.elapsed.inSeconds);
    return Future.delayed(
      const Duration(seconds: 5),
      () => const SendRetryable('connection timeout'),
    );
  }
}

class _FakeNetwork implements NetworkSignal {
  final controller = StreamController<void>.broadcast();

  @override
  Stream<void> get onOnline => controller.stream;

  void goOnline() => controller.add(null);
}

void main() {
  late _FakeService service;
  late _FakeNetwork network;

  setUp(() {
    service = _FakeService();
    network = _FakeNetwork();
  });

  /// Starts [scheduler] and lets the startup work finish.
  void start(FakeAsync async, EventResendScheduler scheduler) {
    scheduler.start();
    async.flushMicrotasks();
  }

  /// A pass that is cut short.
  const interrupted = ResendReport(interrupted: true);

  group('start', () {
    test('sendingの行を戻してから、1回目の再送を始める', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();

        EventResendScheduler(service, network).start();
        async.flushMicrotasks();
        expect(service.calls, ['recover']);

        service.recovering!.complete(2);
        async.flushMicrotasks();
        expect(service.calls, ['recover', 'resend']);
      });
    });

    test('通信復帰の購読は、sendingの行を戻した後に始める', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();

        EventResendScheduler(service, network).start();
        async.flushMicrotasks();
        expect(network.controller.hasListener, isFalse);

        service.recovering!.complete(0);
        async.flushMicrotasks();
        expect(network.controller.hasListener, isTrue);
      });
    });

    test('1回目の再送が終わるのを待たずに完了する', () {
      fakeAsync((async) {
        service.onResend = (_) => Completer<ResendReport>().future;
        var completed = false;

        EventResendScheduler(
          service,
          network,
        ).start().then((_) => completed = true);
        async.flushMicrotasks();

        expect(service.resendCount, 1);
        expect(completed, isTrue);
      });
    });

    test('2回呼ぶとStateErrorになり、やり直しはしない', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        Object? error;

        scheduler.start().catchError((Object e) => error = e);
        async.flushMicrotasks();

        expect(error, isA<StateError>());
        expect(service.calls, ['recover', 'resend']);
      });
    });

    test('sendingの行を戻せなかったら、そのエラーでstartも失敗し、何も始めない', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        Object? error;
        EventResendScheduler(
          service,
          network,
        ).start().catchError((Object e) => error = e);

        service.recovering!.completeError(StateError('database is locked'));
        async.flushMicrotasks();
        network.goOnline();
        async.elapse(const Duration(minutes: 10));

        expect(error, isA<StateError>());
        expect(service.calls, ['recover']);
        expect(network.controller.hasListener, isFalse);
      });
    });

    test('sendingの行を戻している間にdisposeされたら、何も始めずに終わる', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        final scheduler = EventResendScheduler(service, network);
        scheduler.start();
        async.flushMicrotasks();

        scheduler.dispose();
        service.recovering!.complete(0);
        async.elapse(const Duration(minutes: 10));

        expect(service.calls, ['recover']);
        expect(network.controller.hasListener, isFalse);
      });
    });

    for (final state in [
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.detached,
    ]) {
      test('sendingの行を戻している間に$stateになったら、定期タイマーも1回目の再送も始めない', () {
        fakeAsync((async) {
          service.recovering = Completer<int>();
          final scheduler = EventResendScheduler(service, network);
          scheduler.start();
          async.flushMicrotasks();

          scheduler.handleLifecycle(state);
          service.recovering!.complete(0);
          async.elapse(const Duration(minutes: 10));

          expect(service.calls, ['recover']);
        });
      });
    }

    test('sendingの行を戻している間にバックグラウンドへ移っても、通信復帰の購読は始める', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        final scheduler = EventResendScheduler(service, network);
        scheduler.start();
        async.flushMicrotasks();
        scheduler.handleLifecycle(AppLifecycleState.paused);

        service.recovering!.complete(0);
        async.flushMicrotasks();
        expect(network.controller.hasListener, isTrue);

        // It is a hint only; the background does not send.
        network.goOnline();
        async.flushMicrotasks();
        expect(service.resendCount, 0);
      });
    });

    test('sendingの行を戻している間にバックグラウンドへ移っていたら、前面に戻ったときに再送を始め、定期タイマーも動かす', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        final scheduler = EventResendScheduler(service, network);
        scheduler.start();
        async.flushMicrotasks();
        scheduler.handleLifecycle(AppLifecycleState.paused);
        service.recovering!.complete(0);
        async.elapse(const Duration(minutes: 5));
        expect(service.resendCount, 0);

        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.flushMicrotasks();
        expect(service.resendCount, 1);

        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 2);
      });
    });

    test('sendingの行を戻している間にバックグラウンドへ移っても、前面に戻ってから戻し終えたら、普通に始める', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        final scheduler = EventResendScheduler(service, network);
        scheduler.start();
        async.flushMicrotasks();
        scheduler.handleLifecycle(AppLifecycleState.paused);

        // Coming back does not start anything yet; start() does that.
        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.flushMicrotasks();
        expect(service.calls, ['recover']);

        service.recovering!.complete(0);
        async.flushMicrotasks();
        expect(service.calls, ['recover', 'resend']);

        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 2);
      });
    });

    test('sendingの行を戻している間にinactiveになっても、前面のままとして始める', () {
      fakeAsync((async) {
        service.recovering = Completer<int>();
        final scheduler = EventResendScheduler(service, network);
        scheduler.start();
        async.flushMicrotasks();

        scheduler.handleLifecycle(AppLifecycleState.inactive);
        service.recovering!.complete(0);
        async.flushMicrotasks();
        expect(service.calls, ['recover', 'resend']);

        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 2);
      });
    });
  });

  group('再送のきっかけ', () {
    test('startの後、1分ごとに再送する', () {
      fakeAsync((async) {
        start(async, EventResendScheduler(service, network));
        expect(service.resendCount, 1);

        async.elapse(const Duration(seconds: 59));
        expect(service.resendCount, 1);
        async.elapse(const Duration(seconds: 1));
        expect(service.resendCount, 2);
        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 3);
      });
    });

    test('periodicIntervalを指定できる', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: const Duration(seconds: 10),
        );
        start(async, scheduler);

        async.elapse(const Duration(seconds: 9));
        expect(service.resendCount, 1);
        async.elapse(const Duration(seconds: 1));
        expect(service.resendCount, 2);
        async.elapse(const Duration(seconds: 10));
        expect(service.resendCount, 3);
      });
    });

    test('通信が復帰したら、タイマーを待たずに再送する', () {
      fakeAsync((async) {
        start(async, EventResendScheduler(service, network));

        network.goOnline();
        async.flushMicrotasks();
        expect(service.resendCount, 2);

        network.goOnline();
        async.flushMicrotasks();
        expect(service.resendCount, 3);
      });
    });

    test('通信の合図がエラーを流しても止まらず、その後の復帰でも再送する', () {
      fakeAsync((async) {
        start(async, EventResendScheduler(service, network));

        network.controller.addError(StateError('connectivity failed'));
        async.flushMicrotasks();
        expect(service.resendCount, 1);

        network.goOnline();
        async.flushMicrotasks();
        expect(service.resendCount, 2);
      });
    });

    test('resumedで再送し、定期タイマーを動かし直す', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        scheduler.handleLifecycle(AppLifecycleState.paused);
        async.elapse(const Duration(minutes: 5));
        expect(service.resendCount, 1);

        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.flushMicrotasks();
        expect(service.resendCount, 2);

        async.elapse(const Duration(seconds: 59));
        expect(service.resendCount, 2);
        async.elapse(const Duration(seconds: 1));
        expect(service.resendCount, 3);
      });
    });

    for (final state in [
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.detached,
    ]) {
      test('$stateになったら、定期タイマーを止めて再送しない', () {
        fakeAsync((async) {
          final scheduler = EventResendScheduler(service, network);
          start(async, scheduler);

          scheduler.handleLifecycle(state);
          async.elapse(const Duration(minutes: 10));

          expect(service.resendCount, 1);
        });
      });
    }

    test('inactiveでは何も変えず、定期タイマーも動き続ける', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);

        scheduler.handleLifecycle(AppLifecycleState.inactive);
        async.flushMicrotasks();
        expect(service.resendCount, 1);

        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 2);
      });
    });

    test('バックグラウンドの間は、通信が復帰しても再送しない', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        scheduler.handleLifecycle(AppLifecycleState.paused);

        network.goOnline();
        async.flushMicrotasks();
        expect(service.resendCount, 1);

        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.flushMicrotasks();
        expect(service.resendCount, 2);
      });
    });

    test('startの前のライフサイクルの通知は無視する', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);

        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.elapse(const Duration(minutes: 10));

        expect(service.calls, isEmpty);
      });
    });

    test('resendNowはバックグラウンドでも送り、サービスのレポートを返す', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        scheduler.handleLifecycle(AppLifecycleState.paused);
        service.onResend = (_) async => const ResendReport(sent: 3);
        ResendReport? report;

        scheduler.resendNow().then((value) => report = value);
        async.flushMicrotasks();

        expect(report, const ResendReport(sent: 3));
        expect(service.resendCount, 2);
      });
    });
  });

  group('バックオフ', () {
    // These tests push the periodic timer far out so that only the retries
    // that follow a cut-short pass are seen.
    const farOff = Duration(days: 1);

    /// Checks that the next pass starts exactly after each of [delays], one
    /// after the other, starting from the time of the call.
    void expectRetriesAfter(FakeAsync async, List<int> delays) {
      var count = service.resendCount;
      for (final seconds in delays) {
        async.elapse(
          Duration(seconds: seconds) - const Duration(milliseconds: 1),
        );
        expect(service.resendCount, count, reason: 'before $seconds s');
        async.elapse(const Duration(milliseconds: 1));
        expect(service.resendCount, ++count, reason: 'after $seconds s');
      }
    }

    test('打ち切られたら5秒後に再送し、続けて打ち切られるたびに倍にして、5分で止める', () {
      fakeAsync((async) {
        service.onResend = (_) async => interrupted;
        start(
          async,
          EventResendScheduler(service, network, periodicInterval: farOff),
        );

        expectRetriesAfter(async, [5, 10, 20, 40, 80, 160, 300, 300]);
      });
    });

    test('初期値と上限を指定できる', () {
      fakeAsync((async) {
        service.onResend = (_) async => interrupted;
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
          initialBackoff: const Duration(seconds: 2),
          maxBackoff: const Duration(seconds: 10),
        );
        start(async, scheduler);

        expectRetriesAfter(async, [2, 4, 8, 10, 10]);
      });
    });

    test('打ち切られずに終わったら予約せず、次に打ち切られたときは初期値からやり直す', () {
      fakeAsync((async) {
        service.onResend = (call) async =>
            call <= 3 ? interrupted : const ResendReport();
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        expectRetriesAfter(async, [5, 10, 20]);
        expect(service.resendCount, 4);

        async.elapse(const Duration(hours: 1));
        expect(service.resendCount, 4);

        service.onResend = (_) async => interrupted;
        scheduler.resendNow();
        async.flushMicrotasks();
        expect(service.resendCount, 5);
        expectRetriesAfter(async, [5, 10]);
      });
    });

    final triggers = <String, void Function(EventResendScheduler)>{
      '通信復帰の合図': (_) => network.goOnline(),
      'resendNow': (scheduler) => scheduler.resendNow(),
      'resumed': (scheduler) =>
          scheduler.handleLifecycle(AppLifecycleState.resumed),
    };
    for (final MapEntry(key: name, value: trigger) in triggers.entries) {
      test('予約中に$nameで再送したら、予約は取り消される', () {
        fakeAsync((async) {
          // The first pass is cut short and a retry is set for 5 s later; the
          // pass that the trigger starts at 2 s is not.
          service.onResend = (call) async =>
              call == 1 ? interrupted : const ResendReport();
          final scheduler = EventResendScheduler(
            service,
            network,
            periodicInterval: farOff,
          );
          start(async, scheduler);
          async.elapse(const Duration(seconds: 2));

          trigger(scheduler);
          async.flushMicrotasks();
          expect(service.resendCount, 2);

          async.elapse(const Duration(minutes: 10));
          expect(service.resendCount, 2);
        });
      });
    }

    test('別のきっかけで始めた回がまだ終わっていなくても、再送を予約した時刻には何もしない', () {
      fakeAsync((async) {
        final secondPass = Completer<ResendReport>();
        service.onResend = (call) => switch (call) {
          1 => Future.value(interrupted),
          2 => secondPass.future,
          _ => Future.value(const ResendReport()),
        };
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        async.elapse(const Duration(seconds: 2));

        // The second pass is still running when the 5 s retry would be due.
        network.goOnline();
        async.elapse(const Duration(seconds: 10));
        expect(service.resendCount, 2);

        secondPass.complete(const ResendReport());
        async.elapse(const Duration(minutes: 10));
        expect(service.resendCount, 2);
      });
    });

    test('再送を予約している間は、定期タイマーでは再送しない', () {
      fakeAsync((async) {
        service.onResend = (_) async => interrupted;
        start(async, EventResendScheduler(service, network));

        // With the default 1 minute timer, only the retries start passes.
        expectRetriesAfter(async, [5, 10, 20, 40, 80, 160, 300, 300]);
      });
    });

    test('打ち切られずに終わった後は、定期タイマーでまた再送する', () {
      fakeAsync((async) {
        service.onResend = (call) async =>
            call == 1 ? interrupted : const ResendReport();
        start(async, EventResendScheduler(service, network));

        async.elapse(const Duration(seconds: 5));
        expect(service.resendCount, 2);

        // The periodic timer has run since start, so it fires at 60 s.
        async.elapse(const Duration(seconds: 55));
        expect(service.resendCount, 3);
        async.elapse(const Duration(minutes: 1));
        expect(service.resendCount, 4);
      });
    });

    test('サービスが例外を投げても止まらず、打ち切りと同じようにバックオフして再送する', () {
      fakeAsync((async) {
        service.onResend = (call) => call == 1
            ? Future<ResendReport>.error(StateError('database is locked'))
            : Future<ResendReport>.value(const ResendReport());
        start(async, EventResendScheduler(service, network));
        expect(service.resendCount, 1);

        async.elapse(const Duration(seconds: 4, milliseconds: 999));
        expect(service.resendCount, 1);
        async.elapse(const Duration(milliseconds: 1));
        expect(service.resendCount, 2);

        // The periodic timer is still running.
        async.elapse(const Duration(seconds: 55));
        expect(service.resendCount, 3);
      });
    });

    test('resendNowはサービスの例外をそのまま投げ、次の再送は予約する', () {
      fakeAsync((async) {
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        service.onResend = (call) => call == 2
            ? Future<ResendReport>.error(StateError('database is locked'))
            : Future<ResendReport>.value(const ResendReport());
        Object? error;

        scheduler.resendNow().catchError((Object e) {
          error = e;
          return const ResendReport();
        });
        async.flushMicrotasks();

        expect(error, isA<StateError>());
        expectRetriesAfter(async, [5]);
      });
    });

    test('予約済みの再送は、バックグラウンドに入ると取り消される', () {
      fakeAsync((async) {
        service.onResend = (_) async => interrupted;
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        async.elapse(const Duration(seconds: 2));

        scheduler.handleLifecycle(AppLifecycleState.paused);
        async.elapse(const Duration(minutes: 10));

        expect(service.resendCount, 1);
      });
    });

    test('バックグラウンドで終わった回は、打ち切られていても再送を予約しない', () {
      fakeAsync((async) {
        final firstPass = Completer<ResendReport>();
        service.onResend = (call) =>
            call == 1 ? firstPass.future : Future.value(const ResendReport());
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        scheduler.handleLifecycle(AppLifecycleState.paused);

        firstPass.complete(interrupted);
        async.elapse(const Duration(minutes: 10));
        expect(service.resendCount, 1);

        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.flushMicrotasks();
        expect(service.resendCount, 2);
      });
    });
  });

  group('実行中の回があるとき', () {
    const farOff = Duration(days: 1);

    /// Makes every pass take 5 s and end cut short, and returns the times, in
    /// whole seconds, at which passes start.
    List<int> slowFailingPasses(FakeAsync async) {
      final starts = <int>[];
      service.onResend = (_) {
        starts.add(async.elapsed.inSeconds);
        return Future.delayed(const Duration(seconds: 5), () => interrupted);
      };
      return starts;
    }

    test('実行中に届いたきっかけは、終わった後の1回にまとめ、再送の予約はその回の後にする', () {
      fakeAsync((async) {
        final starts = slowFailingPasses(async);
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);

        async.elapse(const Duration(seconds: 1));
        network.goOnline();
        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.elapse(const Duration(seconds: 60));

        // 0–5 s, then the waiting pass at once at 5–10 s, then retries 10 s
        // and 20 s after the pass before them ended.
        expect(starts, [0, 5, 20, 45]);
      });
    });

    test('実行中に届いたきっかけの回は、始める前にバックグラウンドに入ったら始めない', () {
      fakeAsync((async) {
        final starts = slowFailingPasses(async);
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);

        async.elapse(const Duration(seconds: 1));
        network.goOnline();
        // The signal arrives in a microtask; let it in before the app stops.
        async.flushMicrotasks();
        scheduler.handleLifecycle(AppLifecycleState.paused);
        async.elapse(const Duration(minutes: 10));

        expect(starts, [0]);
      });
    });

    test('実行中に届いたきっかけの回は、始める前にdisposeされたら始めない', () {
      fakeAsync((async) {
        final starts = slowFailingPasses(async);
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);

        async.elapse(const Duration(seconds: 1));
        network.goOnline();
        // The signal arrives in a microtask; let it in before the app stops.
        async.flushMicrotasks();
        scheduler.dispose();
        async.elapse(const Duration(minutes: 10));

        expect(starts, [0]);
      });
    });

    group('本物のサービスとキューで', () {
      // The fake service above does not merge calls made during a pass the
      // way EventResendService does, so these run the real one on a real
      // queue; only the sending is faked.

      /// Runs [body] with a scheduler over a queue holding one session whose
      /// sends all take 5 s and fail, and returns when sends started.
      List<int> withRealService(
        void Function(FakeAsync async, EventResendScheduler scheduler) body,
      ) {
        late List<int> starts;
        fakeAsync((async) {
          final database = AppDatabase(NativeDatabase.memory());
          final queue = EventQueueRepository(database);
          queue.enqueueSession(DateTime.utc(2026, 1, 1, 10));
          async.flushMicrotasks();
          final sender = _SlowFailingSender(async);
          final scheduler = EventResendScheduler(
            EventResendService(queue, sender),
            network,
            periodicInterval: farOff,
          );
          start(async, scheduler);

          body(async, scheduler);
          starts = sender.starts;

          scheduler.dispose();
          database.close();
          async.flushMicrotasks();
        });
        return starts;
      }

      test('実行中に通信復帰とresumedが届いても、終わった後の1回にまとめ、間隔を延ばして再送する', () {
        final starts = withRealService((async, scheduler) {
          async.elapse(const Duration(seconds: 1));
          network.goOnline();
          scheduler.handleLifecycle(AppLifecycleState.resumed);
          async.elapse(const Duration(seconds: 60));
        });

        expect(starts, [0, 5, 20, 45]);
      });

      final stops = <String, void Function(EventResendScheduler)>{
        'paused': (scheduler) =>
            scheduler.handleLifecycle(AppLifecycleState.paused),
        'dispose': (scheduler) => scheduler.dispose(),
      };
      for (final MapEntry(key: name, value: stop) in stops.entries) {
        test('実行中に通信復帰が届いた直後に$nameになったら、その後は送らない', () {
          final starts = withRealService((async, scheduler) {
            async.elapse(const Duration(seconds: 1));
            network.goOnline();
            // The signal arrives in a microtask; let it in before the app stops.
            async.flushMicrotasks();
            stop(scheduler);
            async.elapse(const Duration(minutes: 10));
          });

          expect(starts, [0]);
        });
      }
    });

    test('実行中は、定期タイマーでは次の回を積まない', () {
      fakeAsync((async) {
        final firstPass = Completer<ResendReport>();
        service.onResend = (call) =>
            call == 1 ? firstPass.future : Future.value(const ResendReport());
        start(async, EventResendScheduler(service, network));

        async.elapse(const Duration(seconds: 61));
        firstPass.complete(const ResendReport());
        async.flushMicrotasks();
        expect(service.resendCount, 1);

        async.elapse(const Duration(seconds: 59));
        expect(service.resendCount, 2);
      });
    });

    test('実行中に呼んだresendNowは、バックグラウンドでも終わった後に送り、その回のレポートを返す', () {
      fakeAsync((async) {
        final firstPass = Completer<ResendReport>();
        service.onResend = (call) => call == 1
            ? firstPass.future
            : Future.value(const ResendReport(sent: 3));
        final scheduler = EventResendScheduler(
          service,
          network,
          periodicInterval: farOff,
        );
        start(async, scheduler);
        ResendReport? report;

        scheduler.resendNow().then((r) => report = r);
        scheduler.handleLifecycle(AppLifecycleState.paused);
        firstPass.complete(interrupted);
        async.flushMicrotasks();

        expect(service.resendCount, 2);
        expect(report?.sent, 3);
      });
    });
  });

  group('dispose', () {
    test('通信復帰の購読と、定期タイマー・予約済みの再送を止める', () {
      fakeAsync((async) {
        service.onResend = (_) async => interrupted;
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        expect(network.controller.hasListener, isTrue);

        scheduler.dispose();
        async.flushMicrotasks();
        expect(network.controller.hasListener, isFalse);

        network.goOnline();
        scheduler.handleLifecycle(AppLifecycleState.resumed);
        async.elapse(const Duration(minutes: 10));
        expect(service.resendCount, 1);
      });
    });

    test('disposeの後に終わった回は、打ち切られていても再送を予約しない', () {
      fakeAsync((async) {
        final firstPass = Completer<ResendReport>();
        service.onResend = (_) => firstPass.future;
        final scheduler = EventResendScheduler(service, network);
        start(async, scheduler);
        scheduler.dispose();

        firstPass.complete(interrupted);
        async.elapse(const Duration(minutes: 10));

        expect(service.resendCount, 1);
      });
    });
  });
}
