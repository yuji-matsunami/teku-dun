import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:teku_dun_api_client/teku_dun_api_client.dart';

import '../config/app_config.dart';
import '../data/local/app_database.dart';
import '../data/local/event_queue_repository.dart';
import '../debug/synthetic_walk_generator.dart';
import '../gateway/health_gateway.dart';
import '../sync/api_walk_event_sender.dart';
import '../sync/event_resend_scheduler.dart';
import '../sync/event_resend_service.dart';
import '../sync/network_signal.dart';
import '../sync/walk_event_sender.dart';

final appConfigProvider = Provider<AppConfig>((ref) {
  return AppConfig.fromEnvironment();
});

final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase(driftDatabase(name: 'teku_dun'));
  ref.onDispose(db.close);
  return db;
});

final eventQueueRepositoryProvider = Provider<EventQueueRepository>((ref) {
  return EventQueueRepository(ref.watch(appDatabaseProvider));
});

final syntheticWalkGeneratorProvider = Provider<SyntheticWalkGenerator>((ref) {
  return SyntheticWalkGenerator(ref.watch(eventQueueRepositoryProvider));
});

final queueStatusCountsProvider =
    StreamProvider.autoDispose<Map<QueuedEventStatus, int>>(
      (ref) => ref.watch(eventQueueRepositoryProvider).watchStatusCounts(),
      // A queue that cannot be read is shown as it is, not retried invisibly.
      retry: (_, _) => null,
    );

final recentQueuedEventsProvider =
    StreamProvider.autoDispose<List<QueuedEvent>>(
      (ref) => ref.watch(eventQueueRepositoryProvider).watchRecent(),
      // A queue that cannot be read is shown as it is, not retried invisibly.
      retry: (_, _) => null,
    );

final apiClientProvider = Provider<TekuDunApiClient>((ref) {
  final config = ref.watch(appConfigProvider);
  return TekuDunApiClient(basePathOverride: config.apiBaseUrl);
});

final healthGatewayProvider = Provider<HealthGateway>((ref) {
  final healthApi = ref.watch(apiClientProvider).getHealthApi();
  return ApiHealthGateway(GeneratedHealthClient(healthApi));
});

final healthCheckProvider = FutureProvider.autoDispose<HealthCheck>(
  (ref) => ref.watch(healthGatewayProvider).check(),
  // The screen exposes an explicit retry action; do not retry network calls
  // invisibly in the background.
  retry: (_, _) => null,
);

final walkEventSenderProvider = Provider<WalkEventSender>((ref) {
  final walkApi = ref.watch(apiClientProvider).getWalkApi();
  return ApiWalkEventSender(GeneratedWalkClient(walkApi));
});

final eventResendServiceProvider = Provider<EventResendService>((ref) {
  return EventResendService(
    ref.watch(eventQueueRepositoryProvider),
    ref.watch(walkEventSenderProvider),
  );
});

final networkSignalProvider = Provider<NetworkSignal>((ref) {
  return ConnectivityNetworkSignal(Connectivity().onConnectivityChanged);
});

final eventResendSchedulerProvider = Provider<EventResendScheduler>((ref) {
  final scheduler = EventResendScheduler(
    ref.watch(eventResendServiceProvider),
    ref.watch(networkSignalProvider),
  );
  ref.onDispose(scheduler.dispose);
  return scheduler;
});
