import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/config/app_config.dart';
import 'package:teku_dun/src/data/local/app_database.dart';
import 'package:teku_dun/src/providers/app_providers.dart';
import 'package:teku_dun/src/sync/network_signal.dart';
import 'package:teku_dun/src/sync/walk_event_sender.dart';

/// A signal that has nobody to listen to but the scheduler under test.
class _FakeNetwork implements NetworkSignal {
  final controller = StreamController<void>.broadcast();

  @override
  Stream<void> get onOnline => controller.stream;
}

/// A sender that accepts everything and records what it is given.
class _FakeSender implements WalkEventSender {
  final sent = <QueuedEvent>[];

  @override
  Future<SendResult> send(QueuedEvent event) async {
    sent.add(event);
    return const SendAccepted();
  }
}

/// An HTTP adapter that records requests and answers every one with 204.
class _RecordingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString('', 204);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final sessionStart = DateTime.utc(2026, 9, 29, 9, 0, 0);

  late AppDatabase database;
  late _FakeNetwork network;

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    network = _FakeNetwork();
  });

  tearDown(() async {
    await database.close();
  });

  test('送信者は、設定されたAPIのURLへ送る', () async {
    final adapter = _RecordingAdapter();
    final container = ProviderContainer.test(
      overrides: [
        appConfigProvider.overrideWithValue(
          AppConfig.fromBaseUrl('http://api.test:8080'),
        ),
        appDatabaseProvider.overrideWithValue(database),
      ],
    );
    container.read(apiClientProvider).dio.httpClientAdapter = adapter;
    final repository = container.read(eventQueueRepositoryProvider);
    final session = await repository.enqueueSession(sessionStart);
    final event = (await repository.markSending(session))!;

    final result = await container.read(walkEventSenderProvider).send(event);

    expect(result, isA<SendAccepted>());
    final request = adapter.requests.single;
    expect(request.method, 'PUT');
    expect(request.uri, Uri.parse('http://api.test:8080/sessions/$session'));
  });

  test('スケジューラーは、開始するとキューの未送信イベントを送信者に渡し、送れたものを送信済みにする', () async {
    final sender = _FakeSender();
    final container = ProviderContainer.test(
      overrides: [
        appDatabaseProvider.overrideWithValue(database),
        walkEventSenderProvider.overrideWithValue(sender),
        networkSignalProvider.overrideWithValue(network),
      ],
    );
    final repository = container.read(eventQueueRepositoryProvider);
    final session = await repository.enqueueSession(sessionStart);
    final scheduler = container.read(eventResendSchedulerProvider);

    await scheduler.start();
    // start() does not wait for the first pass, so this one runs after it.
    await scheduler.resendNow();

    expect(sender.sent.map((event) => event.id), [session]);
    expect(
      await repository.watchStatusCounts().first,
      containsPair(QueuedEventStatus.sent, 1),
    );
  });

  test('プロバイダーを破棄すると、スケジューラーは通信復帰の購読をやめる', () async {
    final container = ProviderContainer.test(
      overrides: [
        appDatabaseProvider.overrideWithValue(database),
        walkEventSenderProvider.overrideWithValue(_FakeSender()),
        networkSignalProvider.overrideWithValue(network),
      ],
    );
    final scheduler = container.read(eventResendSchedulerProvider);
    await scheduler.start();
    await scheduler.resendNow();
    expect(network.controller.hasListener, isTrue);

    container.dispose();

    expect(network.controller.hasListener, isFalse);
  });

  test('合成イベントの生成器は、appDatabaseProviderのデータベースのキューに追加する', () async {
    final container = ProviderContainer.test(
      overrides: [appDatabaseProvider.overrideWithValue(database)],
    );

    await container.read(syntheticWalkGeneratorProvider).enqueueWalk();

    expect(
      await container
          .read(eventQueueRepositoryProvider)
          .watchStatusCounts()
          .first,
      containsPair(QueuedEventStatus.pending, 10),
    );
  });
}
